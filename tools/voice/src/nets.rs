//! The two denoisers, frame by frame: 960-point FFT, 480 hop, Vorbis window.
use crate::rescue::Rescue;
use crate::{vst, HOP};
use ort::session::Session;
use ort::value::TensorRef;
use rustfft::{num_complex::Complex32 as C, Fft, FftPlanner};
use std::path::Path;
use std::sync::mpsc::{sync_channel, Receiver, SyncSender};
use std::sync::{Arc, Mutex, OnceLock};

pub const N: usize = 960;
pub const BINS: usize = N / 2 + 1;
pub const DELAY: usize = 4; // frames DPDFNet2 is behind OpenNC
const ND: usize = 160; // OpenNC: bins with deep filtering
const NE: usize = 32;
const ERB: [usize; NE] = [2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 2, 5, 5, 7, 7, 8, 10, 12, 13, 15, 18, 20, 24, 28, 31, 37, 42, 50, 56, 67];
const ALPHA: f64 = 0.99;

/// Loaded models with their learned noise statistics, reused by the next stream (loading takes a while).
static POOL: Mutex<Vec<Box<Nets>>> = Mutex::new(Vec::new());
static RUNTIME: OnceLock<Option<ort::environment::Environment>> = OnceLock::new();

struct Dpdf {
    s: Session,
    state: Vec<f32>,
    init: Vec<f32>,
    norms: usize,
}

struct OpenNc {
    s: Session,
    st: [Vec<f32>; 6],
    erb: [f64; NE],
    unit: [f64; ND],
    hist: [[C; ND]; 5],
}
const ST: [&[usize]; 6] = [&[1, 1, 2, NE], &[1, 2, 2, ND], &[1, 64, 4, ND], &[1, 1, 512], &[2, 1, 512], &[2, 1, 512]];

type Spec = [C; BINS];

/// OpenNC in its own thread: the two networks work on a frame at the same time.
struct Helper {
    ask: SyncSender<Option<Box<Spec>>>, // None = forget the sound
    answer: Receiver<Option<Box<Spec>>>,
}

impl Helper {
    fn new(mut n: OpenNc) -> Option<Helper> {
        let (ask, rx) = sync_channel::<Option<Box<Spec>>>(1);
        let (tx, answer) = sync_channel(1);
        std::thread::Builder::new()
            .name("voice-opennc".into())
            .spawn(move || {
                vst::realtime_thread();
                while let Ok(m) = rx.recv() {
                    match m {
                        Some(mut x) => {
                            let y = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| n.run(&x))).ok().flatten();
                            let y = y.map(|y| {
                                *x = y;
                                x
                            });
                            if tx.send(y).is_err() {
                                break;
                            }
                        }
                        None => n.reset(),
                    }
                }
            })
            .ok()?;
        Some(Helper { ask, answer })
    }
}

pub struct Nets {
    a: Dpdf,
    b: Helper,
    win: [f32; N],
    fwd: Arc<dyn Fft<f32>>,
    inv: Arc<dyn Fft<f32>>,
    frame: [f32; N],
    ola: [f32; N],
    late: [[C; BINS]; DELAY], // OpenNC spectra waiting for DPDFNet2
    pos: usize,
    rescue: Rescue,
}

fn session(env: &ort::environment::Environment, p: &Path) -> Option<Session> {
    Session::builder(env).ok()?.with_intra_threads(1).ok()?.with_inter_threads(1).ok()?.with_intra_op_spinning(false).ok()?.commit_from_file(p).ok()
}

impl Nets {
    pub fn take() -> Option<Box<Nets>> {
        if let Some(mut n) = POOL.lock().ok()?.pop() {
            n.reset();
            return Some(n);
        }
        let dir = vst::module_dir()?.join("voice");
        let env = RUNTIME
            .get_or_init(|| {
                vst::keep_loaded(); // the models outlive the streams, so the DLL must too
                std::panic::catch_unwind(|| ort::init_from(dir.join("onnxruntime.dll")).ok()?.with_telemetry(false).build().ok()).ok().flatten()
            })
            .as_ref()?;
        std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| Nets::load(env, &dir))).ok().flatten()
    }

    pub fn give_back(self: Box<Self>) {
        if let Ok(mut p) = POOL.lock() {
            if p.len() < 3 {
                p.push(self);
            }
        }
    }

    fn load(env: &ort::environment::Environment, dir: &Path) -> Option<Box<Nets>> {
        let a = {
            let s = session(env, &dir.join("dpdfnet2.onnx"))?;
            let m = s.metadata().ok()?;
            let list = |k: &str| -> Option<Vec<f32>> { m.custom(k)?.split(',').map(|v| v.trim().parse().ok()).collect() };
            let mut init = list("erb_norm_init")?;
            init.extend(list("spec_norm_init")?);
            let norms = init.len();
            init.resize(m.custom("state_size")?.parse().ok()?, 0.0);
            drop(m);
            Dpdf { s, state: init.clone(), init, norms }
        };
        let b = OpenNc {
            s: session(env, &dir.join("opennc.onnx"))?,
            st: ST.map(|d| vec![0.0; d.iter().product()]),
            erb: std::array::from_fn(|i| -60.0 - 30.0 * i as f64 / (NE - 1) as f64),
            unit: std::array::from_fn(|i| 1e-3 + (1e-4 - 1e-3) * i as f64 / (ND - 1) as f64),
            hist: [[C::default(); ND]; 5],
        };
        let mut p = FftPlanner::new();
        let pi = std::f64::consts::PI;
        let mut n = Box::new(Nets {
            a,
            b: Helper::new(b)?,
            win: std::array::from_fn(|i| {
                let s = (0.5 * pi * (i as f64 + 0.5) / (N / 2) as f64).sin();
                (0.5 * pi * s * s).sin() as f32
            }),
            fwd: p.plan_fft_forward(N),
            inv: p.plan_fft_inverse(N),
            frame: [0.0; N],
            ola: [0.0; N],
            late: [[C::default(); BINS]; DELAY],
            pos: 0,
            rescue: Rescue::new(),
        });
        let mut warm = [0f32; HOP]; // the first runs allocate: do it before the sound starts
        if !n.process(&mut warm, 0.5, 0.0) {
            return None;
        }
        let init = n.a.init.clone();
        n.a.state.copy_from_slice(&init);
        n.reset();
        Some(n)
    }

    /// Forget the sound, keep the noise statistics.
    fn reset(&mut self) {
        let k = self.a.norms;
        self.a.state[k..].copy_from_slice(&self.a.init[k..]);
        let _ = self.b.ask.send(None);
        self.frame = [0.0; N];
        self.ola = [0.0; N];
        self.late = [[C::default(); BINS]; DELAY];
        self.pos = 0;
        self.rescue.reset();
    }

    pub fn process(&mut self, x: &mut [f32; HOP], blend: f32, laugh: f32) -> bool {
        self.rescue.listen(x);
        self.frame.copy_within(HOP.., 0);
        self.frame[HOP..].copy_from_slice(x);
        let mut buf = [C::default(); N];
        for i in 0..N {
            buf[i].re = self.frame[i] * self.win[i];
        }
        self.fwd.process(&mut buf);
        let mut spec = [C::default(); BINS];
        spec.copy_from_slice(&buf[..BINS]);

        let both = blend < 1.0; // Blend 1 = DPDFNet2 alone, half the CPU load
        if both && self.b.ask.send(Some(Box::new(spec))).is_err() {
            return false;
        }
        let a = self.a.run(&spec);
        let b = if both { self.b.answer.recv().ok().flatten() } else { Some(Box::new(spec)) }; // always take the answer, or the next frame would get it
        let (Some(a), Some(b)) = (a, b) else { return false };
        let old = std::mem::replace(&mut self.late[self.pos], *b);
        self.pos = (self.pos + 1) % DELAY;

        for k in 0..BINS {
            buf[k] = a[k] * blend + old[k] * (1.0 - blend);
        }
        self.rescue.run(&spec, &mut buf, laugh);
        buf[0].im = 0.0;
        buf[N / 2].im = 0.0;
        for k in 1..N / 2 {
            buf[N - k] = buf[k].conj();
        }
        self.inv.process(&mut buf);
        for i in 0..N {
            self.ola[i] += buf[i].re * self.win[i] / N as f32;
        }
        x.copy_from_slice(&self.ola[..HOP]);
        self.ola.copy_within(HOP.., 0);
        self.ola[HOP..].fill(0.0);
        x.iter().all(|v| v.is_finite())
    }
}

impl Dpdf {
    fn run(&mut self, x: &[C; BINS]) -> Option<[C; BINS]> {
        let mut spec = [0f32; BINS * 2];
        for k in 0..BINS {
            spec[2 * k] = x[k].re;
            spec[2 * k + 1] = x[k].im;
        }
        let mut y = [C::default(); BINS];
        let out = self
            .s
            .run(ort::inputs!["spec" => TensorRef::from_array_view(([1usize, 1, BINS, 2], &spec[..])).ok()?,
                "state_in" => TensorRef::from_array_view(([self.state.len()], &self.state[..])).ok()?])
            .ok()?;
        let e = out["spec_e"].try_extract_tensor::<f32>().ok()?.1;
        for k in 0..BINS {
            y[k] = C::new(e[2 * k], e[2 * k + 1]);
        }
        let s = out["state_out"].try_extract_tensor::<f32>().ok()?.1.to_vec();
        drop(out);
        self.state.copy_from_slice(&s);
        Some(y)
    }
}

impl OpenNc {
    fn reset(&mut self) {
        for s in self.st.iter_mut() {
            s.fill(0.0);
        }
        self.hist = [[C::default(); ND]; 5];
    }

    fn run(&mut self, x: &[C; BINS]) -> Option<[C; BINS]> {
        let mut y = *x;
        let mut fe = [0f32; NE];
        let mut k = 0;
        for i in 0..NE {
            let p: f64 = y[k..k + ERB[i]].iter().map(|c| c.norm_sqr() as f64 / (N * N) as f64).sum::<f64>() / ERB[i] as f64;
            k += ERB[i];
            let e = 10.0 * (p + 1e-10).log10();
            self.erb[i] = e * (1.0 - ALPHA) + self.erb[i] * ALPHA;
            fe[i] = ((e - self.erb[i]) / 40.0) as f32;
        }
        let mut fs = [0f32; 2 * ND];
        for i in 0..ND {
            let c = y[i] / N as f32;
            self.unit[i] = c.norm() as f64 * (1.0 - ALPHA) + self.unit[i] * ALPHA;
            let g = (1.0 / self.unit[i].sqrt()) as f32;
            fs[i] = c.re * g;
            fs[ND + i] = c.im * g;
        }
        let t = |i: usize| TensorRef::from_array_view((ST[i], &self.st[i][..]));
        let out = self
            .s
            .run(ort::inputs![TensorRef::from_array_view(([1usize, 1, 1, NE], &fe[..])).ok()?,
                TensorRef::from_array_view(([1usize, 2, 1, ND], &fs[..])).ok()?,
                t(0).ok()?, t(1).ok()?, t(2).ok()?, t(3).ok()?, t(4).ok()?, t(5).ok()?])
            .ok()?;
        let gain = out[0].try_extract_tensor::<f32>().ok()?.1;
        for k in 0..BINS {
            y[k] *= gain[k];
        }
        self.hist.rotate_left(1);
        self.hist[4].copy_from_slice(&y[..ND]);
        let c = out[1].try_extract_tensor::<f32>().ok()?.1;
        for i in 0..ND {
            y[i] = (0..5).map(|o| C::new(c[(o * ND + i) * 2], c[(o * ND + i) * 2 + 1]) * self.hist[o][i]).sum();
        }
        let mut new: [Vec<f32>; 6] = Default::default();
        for i in 0..6 {
            new[i] = out[3 + i].try_extract_tensor::<f32>().ok()?.1.to_vec();
        }
        drop(out);
        self.st = new;
        Some(y)
    }
}
