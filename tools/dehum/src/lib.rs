//! Dehum: a VST2 effect that finds stationary tones (PC fans, mains hum, coil whine) and puts narrow notches on them.
//!
//! The spectrum is learned only from quiet blocks (within 6 dB of the running noise floor), i.e. from the room
//! without the voice, so voice harmonics are never notched. Peaks that stand out of their +-20 Hz neighbourhood
//! become notches; their frequencies are re-measured every ~85 ms, so a fan that speeds up is followed, and the
//! notch depth fades in and out so nothing clicks. Zero latency (IIR), no parameters, any channel count up to 8.
//! What was learned is kept for the next stream of the same process, so a new recording starts already de-hummed.
//!
//! No dependencies: the VST2 ABI is declared by hand (64-bit layout) and the FFT is a plain radix-2 one.

use std::ffi::c_void;
use std::os::raw::c_char;
use std::sync::Mutex;

/// What the last instance learned (sample rate, spectrum, floor). The audio engine keeps the plugin's process alive
/// between recordings, so a new stream (a new voice message) starts with the hum already notched.
static LEARNED: Mutex<Option<(f64, Vec<f64>, f64)>> = Mutex::new(None);

// ---------------------------------------------------------------- settings
const N: usize = 16384; // analysis FFT (2.9 Hz bins at 48 kHz)
const HOP: usize = 4096; // analysis step, samples
const BW: f64 = 5.0; // notch bandwidth, Hz
const PROM: f64 = 10.0; // min prominence over the +-20 Hz median, dB
const MAX_TONES: usize = 10;
const DEPTH: f64 = 40.0; // notch depth, dB
const MEM: f64 = 3.0; // seconds of quiet blocks the spectrum remembers
const LO: f64 = 40.0;
const HI: f64 = 1500.0;
const MAX_CH: usize = 8;

// ---------------------------------------------------------------- VST2 ABI
type Dispatcher = extern "C" fn(*mut AEffect, i32, i32, isize, *mut c_void, f32) -> isize;
type Process = extern "C" fn(*mut AEffect, *const *const f32, *mut *mut f32, i32);
type ProcessF64 = extern "C" fn(*mut AEffect, *const *const f64, *mut *mut f64, i32);
type SetParam = extern "C" fn(*mut AEffect, i32, f32);
type GetParam = extern "C" fn(*mut AEffect, i32) -> f32;
type HostCallback = extern "C" fn(*mut AEffect, i32, i32, isize, *mut c_void, f32) -> isize;

#[repr(C)]
pub struct AEffect {
    magic: i32,
    dispatcher: Dispatcher,
    process: Process,
    set_parameter: SetParam,
    get_parameter: GetParam,
    num_programs: i32,
    num_params: i32,
    num_inputs: i32,
    num_outputs: i32,
    flags: i32,
    reserved1: isize,
    reserved2: isize,
    initial_delay: i32,
    real_qualities: i32,
    off_qualities: i32,
    io_ratio: f32,
    object: *mut c_void,
    user: *mut c_void,
    unique_id: i32,
    version: i32,
    process_replacing: Process,
    process_double_replacing: ProcessF64,
    future: [u8; 56],
}

const MAGIC: i32 = 0x5673_7450; // 'VstP'
const FLAG_CAN_REPLACING: i32 = 1 << 4;
const FLAG_NO_SOUND_IN_STOP: i32 = 1 << 9;

// ---------------------------------------------------------------- DSP
#[derive(Clone, Copy)]
struct Biquad {
    b0: f64,
    b1: f64,
    b2: f64,
    a1: f64,
    a2: f64,
}

impl Biquad {
    /// RBJ peaking EQ with a negative gain: a notch of finite, smoothly adjustable depth.
    fn notch(f0: f64, bw: f64, depth_db: f64, sr: f64) -> Biquad {
        let a = 10f64.powf(-depth_db / 40.0);
        let w0 = 2.0 * std::f64::consts::PI * f0 / sr;
        let q = f0 / bw;
        let al = w0.sin() / (2.0 * q);
        let a0 = 1.0 + al / a;
        Biquad {
            b0: (1.0 + al * a) / a0,
            b1: -2.0 * w0.cos() / a0,
            b2: (1.0 - al * a) / a0,
            a1: -2.0 * w0.cos() / a0,
            a2: (1.0 - al / a) / a0,
        }
    }
}

struct Tone {
    freq: f64,
    depth: f64,
    coef: Biquad,
    z: [[f64; 2]; MAX_CH], // transposed direct form II state per channel
}

struct Dehum {
    sr: f64,
    ring: Vec<f64>, // mono mix, last N samples
    pos: usize,
    filled: usize,
    since: usize,
    psd: Vec<f64>,
    have_psd: bool,
    floor: f64,
    tones: Vec<Tone>,
    win: Vec<f64>,
    re: Vec<f64>,
    im: Vec<f64>,
}

impl Dehum {
    fn new() -> Dehum {
        let win = (0..N).map(|i| 0.5 - 0.5 * (2.0 * std::f64::consts::PI * i as f64 / N as f64).cos()).collect();
        Dehum {
            sr: 48000.0,
            ring: vec![0.0; N],
            pos: 0,
            filled: 0,
            since: 0,
            psd: vec![0.0; N / 2 + 1],
            have_psd: false,
            floor: -1.0,
            tones: Vec::new(),
            win,
            re: vec![0.0; N],
            im: vec![0.0; N],
        }
    }

    fn reset(&mut self) {
        let sr = self.sr;
        *self = Dehum::new();
        self.sr = sr;
        if let Ok(g) = LEARNED.lock() {
            if let Some((lsr, psd, floor)) = g.as_ref() {
                if *lsr == sr && psd.len() == self.psd.len() {
                    self.psd.copy_from_slice(psd);
                    self.have_psd = true;
                    self.floor = *floor;
                }
            }
        }
        if self.have_psd {
            self.detect();
            for t in self.tones.iter_mut() {   // known tones start at full depth
                t.depth = DEPTH;
                t.coef = Biquad::notch(t.freq, BW, DEPTH, sr);
            }
        }
    }

    fn fft(&mut self) {
        let (re, im) = (&mut self.re, &mut self.im);
        let mut j = 0usize;
        for i in 1..N {
            let mut bit = N >> 1;
            while j & bit != 0 {
                j ^= bit;
                bit >>= 1;
            }
            j |= bit;
            if i < j {
                re.swap(i, j);
                im.swap(i, j);
            }
        }
        let mut len = 2;
        while len <= N {
            let ang = -2.0 * std::f64::consts::PI / len as f64;
            let (wr, wi) = (ang.cos(), ang.sin());
            let mut i = 0;
            while i < N {
                let (mut cr, mut ci) = (1.0f64, 0.0f64);
                for k in 0..len / 2 {
                    let (ur, ui) = (re[i + k], im[i + k]);
                    let (xr, xi) = (re[i + k + len / 2], im[i + k + len / 2]);
                    let (vr, vi) = (xr * cr - xi * ci, xr * ci + xi * cr);
                    re[i + k] = ur + vr;
                    im[i + k] = ui + vi;
                    re[i + k + len / 2] = ur - vr;
                    im[i + k + len / 2] = ui - vi;
                    let t = cr * wr - ci * wi;
                    ci = cr * wi + ci * wr;
                    cr = t;
                }
                i += len;
            }
            len <<= 1;
        }
    }

    fn analyse(&mut self) {
        // energy of the newest hop against the running floor: learn only from quiet blocks
        let mut e = 1e-20;
        for i in 0..HOP {
            let v = self.ring[(self.pos + N - HOP + i) % N];
            e += v * v;
        }
        e /= HOP as f64;
        self.floor = if self.floor < 0.0 { e } else { (self.floor * 1.002).min(e) };
        if e < self.floor * 4.0 {
            for i in 0..N {
                self.re[i] = self.ring[(self.pos + i) % N] * self.win[i];
                self.im[i] = 0.0;
            }
            self.fft();
            let alpha = (-(HOP as f64) / self.sr / MEM).exp();
            for k in 0..=N / 2 {
                let p = self.re[k] * self.re[k] + self.im[k] * self.im[k];
                self.psd[k] = if self.have_psd { alpha * self.psd[k] + (1.0 - alpha) * p } else { p };
            }
            self.have_psd = true;
            if let Ok(mut g) = LEARNED.try_lock() {   // never block the audio thread
                match g.as_mut() {
                    Some((lsr, psd, floor)) if psd.len() == self.psd.len() => {
                        *lsr = self.sr;
                        psd.copy_from_slice(&self.psd);
                        *floor = self.floor;
                    }
                    _ => *g = Some((self.sr, self.psd.clone(), self.floor)),
                }
            }
        }
        if self.have_psd {
            self.detect();
        }
    }

    fn detect(&mut self) {

        // peaks that stand out of the +-20 Hz median
        let res = self.sr / N as f64;
        let kk = (20.0 / res).round() as usize;
        let lo = ((LO / res) as usize).max(kk + 4);
        let hi = ((HI / res) as usize).min(N / 2 - kk - 4);
        if lo >= hi {
            return;
        }
        let d: Vec<f64> = (lo - kk - 4..=hi + kk + 4).map(|k| 10.0 * (self.psd[k] + 1e-30).log10()).collect();
        let at = |k: usize| d[k + kk + 4 - lo]; // d index of bin k
        let mut cand: Vec<(f64, f64)> = Vec::new(); // (prominence, freq)
        let mut buf = vec![0.0; 2 * kk + 1];
        for k in lo..=hi {
            let v = at(k);
            if (k - 3..=k + 3).any(|j| at(j) > v) {
                continue;
            }
            for (n, j) in (k - kk..=k + kk).enumerate() {
                buf[n] = at(j);
            }
            buf.sort_by(|a, b| a.partial_cmp(b).unwrap_or(std::cmp::Ordering::Equal));
            let p = v - buf[kk];
            if p > PROM {
                let (y0, y1, y2) = (at(k - 1), v, at(k + 1));
                let den = y0 - 2.0 * y1 + y2;
                let dl = if den.abs() > 1e-12 { 0.5 * (y0 - y2) / den } else { 0.0 };
                cand.push((p, (k as f64 + dl.clamp(-0.5, 0.5)) * res));
            }
        }
        cand.sort_by(|a, b| b.0.partial_cmp(&a.0).unwrap_or(std::cmp::Ordering::Equal));
        let mut found: Vec<f64> = Vec::new();
        for &(_, f) in &cand {
            if found.iter().all(|&o| (o - f).abs() > BW) {
                found.push(f);
                if found.len() == MAX_TONES {
                    break;
                }
            }
        }

        // follow drift: a found peak near an existing notch moves it, a new one fades in, a lost one fades out
        let mut next: Vec<Tone> = Vec::new();
        let mut used = vec![false; self.tones.len()];
        for &f in &found {
            let mut best: Option<usize> = None;
            for (i, t) in self.tones.iter().enumerate() {
                if !used[i] && (t.freq - f).abs() < 3.0 && best.map_or(true, |b| (t.freq - f).abs() < (self.tones[b].freq - f).abs()) {
                    best = Some(i);
                }
            }
            let (depth, z) = match best {
                Some(i) => {
                    used[i] = true;
                    ((self.tones[i].depth + DEPTH / 4.0).min(DEPTH), self.tones[i].z)
                }
                None => (DEPTH / 4.0, [[0.0; 2]; MAX_CH]),
            };
            next.push(Tone { freq: f, depth, coef: Biquad::notch(f, BW, depth, self.sr), z });
        }
        for (i, t) in self.tones.iter().enumerate() {
            if !used[i] && t.depth > DEPTH / 8.0 + 1.0 {
                let depth = t.depth - DEPTH / 8.0;
                next.push(Tone { freq: t.freq, depth, coef: Biquad::notch(t.freq, BW, depth, self.sr), z: t.z });
            }
        }
        self.tones = next;
    }

    fn run(&mut self, chans: usize, frames: usize, get: impl Fn(usize, usize) -> f64, mut put: impl FnMut(usize, usize, f64)) {
        let chans = chans.min(MAX_CH);
        for n in 0..frames {
            let mut mono = 0.0;
            for c in 0..chans {
                mono += get(c, n);
            }
            self.ring[self.pos] = mono / chans.max(1) as f64;
            self.pos = (self.pos + 1) % N;
            self.filled = (self.filled + 1).min(N);
            self.since += 1;
            if self.since >= HOP && self.filled == N {
                self.since = 0;
                self.analyse();
            }
            for c in 0..chans {
                let mut v = get(c, n);
                for t in self.tones.iter_mut() {
                    let q = &t.coef;
                    let z = &mut t.z[c];
                    let o = q.b0 * v + z[0];
                    z[0] = q.b1 * v - q.a1 * o + z[1];
                    z[1] = q.b2 * v - q.a2 * o;
                    v = o;
                }
                if !v.is_finite() {
                    v = 0.0;
                }
                put(c, n, v);
            }
        }
    }
}

// ---------------------------------------------------------------- glue
fn state(e: *mut AEffect) -> Option<&'static mut Dehum> {
    unsafe {
        if e.is_null() || (*e).object.is_null() {
            None
        } else {
            Some(&mut *((*e).object as *mut Dehum))
        }
    }
}

fn put_str(ptr: *mut c_void, s: &str, max: usize) {
    if ptr.is_null() {
        return;
    }
    let b = s.as_bytes();
    let n = b.len().min(max - 1);
    unsafe {
        std::ptr::copy_nonoverlapping(b.as_ptr(), ptr as *mut u8, n);
        *(ptr as *mut c_char).add(n) = 0;
    }
}

extern "C" fn dispatcher(e: *mut AEffect, op: i32, _index: i32, _value: isize, ptr: *mut c_void, opt: f32) -> isize {
    match op {
        1 => unsafe {
            // effClose
            if !e.is_null() {
                if !(*e).object.is_null() {
                    drop(Box::from_raw((*e).object as *mut Dehum));
                }
                drop(Box::from_raw(e));
            }
            1
        },
        10 => {
            // effSetSampleRate
            if let Some(s) = state(e) {
                if opt > 0.0 {
                    s.sr = opt as f64;
                    s.reset();
                }
            }
            0
        }
        12 => {
            // effMainsChanged
            if let Some(s) = state(e) {
                s.reset();
            }
            0
        }
        35 => 1,   // effGetPlugCategory: effect
        45 => {
            put_str(ptr, "Dehum", 32);
            1
        }
        47 => {
            put_str(ptr, "win11", 64);
            1
        }
        48 => {
            put_str(ptr, "Dehum", 64);
            1
        }
        49 => 1000, // effGetVendorVersion
        58 => 2400, // effGetVstVersion
        _ => 0,
    }
}

extern "C" fn set_parameter(_: *mut AEffect, _: i32, _: f32) {}
extern "C" fn get_parameter(_: *mut AEffect, _: i32) -> f32 {
    0.0
}

extern "C" fn process_replacing(e: *mut AEffect, inp: *const *const f32, out: *mut *mut f32, frames: i32) {
    let (Some(s), true) = (state(e), frames > 0) else { return };
    let ch = unsafe { (*e).num_inputs as usize };
    let frames = frames as usize;
    unsafe {
        s.run(ch, frames, |c, n| *(*inp.add(c)).add(n) as f64, |c, n, v| *(*out.add(c)).add(n) = v as f32);
    }
}

extern "C" fn process_accumulating(e: *mut AEffect, inp: *const *const f32, out: *mut *mut f32, frames: i32) {
    let (Some(s), true) = (state(e), frames > 0) else { return };
    let ch = unsafe { (*e).num_inputs as usize };
    let frames = frames as usize;
    unsafe {
        s.run(ch, frames, |c, n| *(*inp.add(c)).add(n) as f64, |c, n, v| *(*out.add(c)).add(n) += v as f32);
    }
}

extern "C" fn process_double(e: *mut AEffect, inp: *const *const f64, out: *mut *mut f64, frames: i32) {
    let (Some(s), true) = (state(e), frames > 0) else { return };
    let ch = unsafe { (*e).num_inputs as usize };
    let frames = frames as usize;
    unsafe {
        s.run(ch, frames, |c, n| *(*inp.add(c)).add(n), |c, n, v| *(*out.add(c)).add(n) = v);
    }
}

#[no_mangle]
pub extern "C" fn VSTPluginMain(_host: HostCallback) -> *mut AEffect {
    let obj = Box::into_raw(Box::new(Dehum::new())) as *mut c_void;
    Box::into_raw(Box::new(AEffect {
        magic: MAGIC,
        dispatcher,
        process: process_accumulating,
        set_parameter,
        get_parameter,
        num_programs: 0,
        num_params: 0,
        num_inputs: 2,
        num_outputs: 2,
        flags: FLAG_CAN_REPLACING | FLAG_NO_SOUND_IN_STOP | (1 << 12), // + effFlagsCanDoubleReplacing
        reserved1: 0,
        reserved2: 0,
        initial_delay: 0,
        real_qualities: 0,
        off_qualities: 0,
        io_ratio: 1.0,
        object: obj,
        user: std::ptr::null_mut(),
        unique_id: 0x4468_6D31, // 'Dhm1'
        version: 1000,
        process_replacing,
        process_double_replacing: process_double,
        future: [0; 56],
    }))
}
