//! After the denoisers: tone, slow auto level, fast rider, compressor, limiter. One 10 ms frame at a time.
use crate::{Params, HOP};
use std::sync::Mutex;

const SR: f64 = 48000.0;
const LOOK: usize = 72; // limiter look-ahead, 1.5 ms
const QUIET: f64 = -56.0; // dBFS before the auto level: anything below is not speech
/// The talker's level (dBFS, before the auto level) from the last stream.
static LEVEL: Mutex<Option<f64>> = Mutex::new(None);

fn db(p: f64) -> f64 {
    10.0 * (p + 1e-20).log10()
}
fn amp(d: f64) -> f64 {
    10f64.powf(d / 20.0)
}

/// Gain change in dB of a compressor for a level `over` dB above its threshold.
fn knee(over: f64, width: f64, slope: f64) -> f64 {
    if over <= -width / 2.0 {
        0.0
    } else if over >= width / 2.0 {
        slope * over
    } else {
        slope * (over + width / 2.0).powi(2) / (2.0 * width)
    }
}

pub struct Biquad([f64; 5], [f64; 2]);

impl Biquad {
    /// RBJ cookbook
    fn new(b: [f64; 3], a: [f64; 3]) -> Biquad {
        Biquad([b[0] / a[0], b[1] / a[0], b[2] / a[0], a[1] / a[0], a[2] / a[0]], [0.0; 2])
    }
    pub fn highpass(f: f64) -> Biquad {
        let (s, c) = (2.0 * std::f64::consts::PI * f / SR).sin_cos();
        let al = s / 2.0 / std::f64::consts::FRAC_1_SQRT_2;
        Biquad::new([(1.0 + c) / 2.0, -(1.0 + c), (1.0 + c) / 2.0], [1.0 + al, -2.0 * c, 1.0 - al])
    }
    pub fn lowpass(f: f64) -> Biquad {
        let (s, c) = (2.0 * std::f64::consts::PI * f / SR).sin_cos();
        let al = s / 2.0 / std::f64::consts::FRAC_1_SQRT_2;
        Biquad::new([(1.0 - c) / 2.0, 1.0 - c, (1.0 - c) / 2.0], [1.0 + al, -2.0 * c, 1.0 - al])
    }
    fn peak(f: f64, g: f64, q: f64) -> Biquad {
        let (s, c) = (2.0 * std::f64::consts::PI * f / SR).sin_cos();
        let (a, al) = (10f64.powf(g / 40.0), s / 2.0 / q);
        Biquad::new([1.0 + al * a, -2.0 * c, 1.0 - al * a], [1.0 + al / a, -2.0 * c, 1.0 - al / a])
    }
    fn highshelf(f: f64, g: f64) -> Biquad {
        let (s, c) = (2.0 * std::f64::consts::PI * f / SR).sin_cos();
        let a = 10f64.powf(g / 40.0);
        let r = 2.0 * a.sqrt() * s / 2.0 / std::f64::consts::FRAC_1_SQRT_2;
        Biquad::new(
            [a * ((a + 1.0) + (a - 1.0) * c + r), -2.0 * a * ((a - 1.0) + (a + 1.0) * c), a * ((a + 1.0) + (a - 1.0) * c - r)],
            [(a + 1.0) - (a - 1.0) * c + r, 2.0 * ((a - 1.0) - (a + 1.0) * c), (a + 1.0) - (a - 1.0) * c - r],
        )
    }
    pub fn run(&mut self, x: f64) -> f64 {
        let ([b0, b1, b2, a1, a2], z) = (self.0, &mut self.1);
        let y = b0 * x + z[0];
        z[0] = b1 * x - a1 * y + z[1];
        z[1] = b2 * x - a2 * y;
        y
    }
}

pub struct Post {
    tone: [Biquad; 3],
    target: f64,
    max: f64,
    level: f64, // running level of active speech, dBFS
    heard: f64, // seconds of speech it is based on
    top: f64,   // recent loudest frame, dBFS
    gain: f64,  // auto level now, dB
    thr: f64,
    slope: f64,
    env: f64,
    ride: f64, // short-term power for the rider
    ceil: f64,
    delay: [f64; LOOK],
    need: [f64; LOOK], // gains the limiter needs for the samples in the delay line
    held: [f64; LOOK], // minimum of those, averaged for a smooth ramp
    lim: f64,          // limiter gain, back up over 80 ms: a faster return would bend the wave itself and crackle
    i: usize,
}

impl Post {
    pub fn new(p: &Params) -> Post {
        let known = LEVEL.lock().ok().and_then(|l| *l);
        let level = known.unwrap_or(-35.0);
        let (target, max) = (p[4] as f64, p[5] as f64);
        Post {
            tone: [Biquad::highpass(p[1].clamp(20.0, 300.0) as f64), Biquad::peak(350.0, p[2] as f64, 0.9), Biquad::highshelf(9000.0, p[3] as f64)],
            target,
            max,
            level,
            heard: if known.is_some() { 3.0 } else { 0.3 },
            top: level,
            gain: (target - level).clamp(-20.0, max),
            thr: p[6] as f64,
            slope: 1.0 / (p[7] as f64).max(1.0) - 1.0,
            env: 0.0,
            ride: 0.0,
            ceil: amp(p[8] as f64),
            delay: [0.0; LOOK],
            need: [1.0; LOOK],
            held: [1.0; LOOK],
            lim: 1.0,
            i: 0,
        }
    }

    /// Keep the talker's level for the next stream.
    pub fn remember(&self) {
        if self.heard > 2.0 {
            if let Ok(mut l) = LEVEL.lock() {
                *l = Some(self.level);
            }
        }
    }

    pub fn process(&mut self, x: &mut [f32; HOP]) {
        let mut y = [0f64; HOP];
        let mut p = 0.0;
        for (o, v) in y.iter_mut().zip(x.iter()) {
            *o = self.tone.iter_mut().fold(*v as f64, |s, b| b.run(s));
            p += *o * *o;
        }
        // auto level: only speech moves it, it holds in the pauses, so the room never swells up
        let dt = HOP as f64 / SR;
        let l = db(p / HOP as f64);
        self.top = (self.top - 4.0 * dt).max(l.min(self.level + 12.0));
        let from = self.gain;
        if l > QUIET && l > self.top - 25.0 {
            self.heard = (self.heard + dt).min(4.0);
            let k = dt / self.heard;
            // a laugh or a shout counts for 3 dB at most, or the speech after it would stay quiet for a while
            let l = l.min(self.level + 3.0);
            self.level = db(10f64.powf(self.level / 10.0) * (1.0 - k) + 10f64.powf(l / 10.0) * k);
            let want = (self.target - self.level).clamp(-20.0, self.max);
            self.gain += (want - self.gain).clamp(-10.0 * dt, 4.0 * dt);
        }
        // rider: takes sudden loudness (closer to the mic, laughter) down at once, before the slow level has moved
        let (up, down) = ((-1.0 / (0.005 * SR)).exp(), (-1.0 / (0.35 * SR)).exp());
        let back = (-1.0 / (0.08 * SR)).exp();
        let (att, rel) = ((-1.0 / (0.008 * SR)).exp(), (-1.0 / (0.16 * SR)).exp());
        const KNEE: f64 = 8.0;
        for n in 0..HOP {
            let g = from + (self.gain - from) * n as f64 / HOP as f64;
            let v = y[n] * amp(g);
            let e = v * v;
            let k = if e > self.ride { up } else { down };
            self.ride = k * self.ride + (1.0 - k) * e;
            let v = v * amp(knee(db(self.ride) - self.target - 2.0, 6.0, 1.0 / 6.0 - 1.0));
            // compressor with a soft knee
            let e = v * v;
            let k = if e > self.env { att } else { rel };
            self.env = k * self.env + (1.0 - k) * e;
            let over = db(self.env) - self.thr;
            let v = v * amp(knee(over, KNEE, self.slope));
            // limiter: the gain is down before the peak arrives
            self.need[self.i] = (self.ceil / v.abs().max(1e-9)).min(1.0);
            self.lim = self.need.iter().fold(1.0 - (1.0 - self.lim) * back, |m: f64, g| m.min(*g));
            self.held[self.i] = self.lim;
            let g = self.held.iter().sum::<f64>() / LOOK as f64;
            let o = std::mem::replace(&mut self.delay[self.i], v);
            self.i = (self.i + 1) % LOOK;
            x[n] = (o * g).clamp(-self.ceil, self.ceil) as f32;
        }
    }
}
