//! Laughter and shouts: the networks are trained on speech and take much of them for noise. A frame that is as loud as the
//! talker, has a pitch and harmonics (keys, clicks, thumps and hiss do not) and is still cut by the networks gets the dry
//! sound back, less the steady noise. In speech the networks cut nothing, so nothing changes there.
use crate::dsp::Biquad;
use crate::nets::{BINS, DELAY, N};
use crate::HOP;
use rustfft::num_complex::Complex32 as C;

const PITCH: f32 = 0.7; // autocorrelation peak of a voiced sound
const CUT: f32 = 21.0; // dB taken by the networks: a lost laugh loses 20..80, breathy speech and laughs they handle well 8..15
const NEAR: f32 = 16.0; // dB below the talker's level still counts as the talker
const HOLD: u32 = 25; // frames: the breaths between "ha" and "ha"
const LAUGHING: u32 = 250; // frames after a sure laugh in which a short breathy "ha" is enough
const DEC: usize = 8;
const WIN: usize = 240; // 40 ms at 6 kHz
const LAGS: std::ops::Range<usize> = 7..76; // 860..79 Hz
const STEP: usize = HOP / DEC;
const PAST: usize = WIN + 75 + 3 * STEP; // the frame coming out is 4 behind; its pitch is taken up to 2 frames ahead of it

pub struct Rescue {
    band: [Biquad; 2],
    slow: [f32; PAST],
    dry: [[C; BINS]; DELAY],
    pos: usize,
    noise: [f32; BINS],
    seen: u32,
    floor: f32,  // dB, room
    talker: f32, // dB, speech
    hold: u32,
    run: u32,
    laughing: u32,
    mix: f32,
}

fn power(z: &[C]) -> f32 {
    10.0 * (z.iter().map(|c| c.norm_sqr()).sum::<f32>() * 2.0 / (N * N) as f32 + 1e-12).log10()
}

impl Rescue {
    pub fn new() -> Rescue {
        Rescue {
            band: [Biquad::highpass(150.0), Biquad::lowpass(1800.0)],
            slow: [0.0; PAST],
            dry: [[C::default(); BINS]; DELAY],
            pos: 0,
            noise: [0.0; BINS],
            seen: 0,
            floor: -60.0,
            talker: -33.0,
            hold: 0,
            run: 0,
            laughing: 0,
            mix: 0.0,
        }
    }

    /// Forget the sound, keep the levels of the room and the talker.
    pub fn reset(&mut self) {
        self.band = [Biquad::highpass(150.0), Biquad::lowpass(1800.0)];
        self.slow = [0.0; PAST];
        self.dry = [[C::default(); BINS]; DELAY];
        self.pos = 0;
        self.hold = 0;
        self.run = 0;
        self.laughing = 0;
        self.mix = 0.0;
    }

    /// The newest input samples.
    pub fn listen(&mut self, x: &[f32; HOP]) {
        self.slow.copy_within(STEP.., 0);
        for (i, v) in x.iter().enumerate() {
            let y = self.band.iter_mut().fold(*v as f64, |s, b| b.run(s));
            if i % DEC == 0 {
                self.slow[PAST - STEP + i / DEC] = y as f32;
            }
        }
    }

    fn pitch(&self) -> f32 {
        let s = &self.slow[..WIN + 75];
        let a = &s[75..];
        let dot = |p: &[f32], q: &[f32]| p.iter().zip(q).map(|(p, q)| p * q).sum::<f32>();
        let ea = dot(a, a) + 1e-12;
        LAGS.map(|lag| {
            let b = &s[75 - lag..75 - lag + WIN];
            dot(a, b) / (ea * (dot(b, b) + 1e-12)).sqrt()
        })
        .fold(0.0, f32::max)
    }

    /// `new` = spectrum of the newest frame, `y` = what the networks made of the frame DELAY earlier.
    pub fn run(&mut self, new: &[C; BINS], y: &mut [C; N], amount: f32) {
        let x = std::mem::replace(&mut self.dry[self.pos], *new);
        self.pos = (self.pos + 1) % DELAY;
        let lx = power(&x[4..=100]); // 200..5000 Hz
        if amount <= 0.0 || lx < -100.0 {
            self.mix = 0.0;
            return;
        }
        let cut = lx - power(&y[4..=100]);
        if self.seen < 20 {
            self.seen += 1; // the first frames are taken for the room, unless they are louder than any room
            let k = if lx < -45.0 { 1.0 / self.seen as f32 } else { 0.0 };
            for (n, c) in self.noise.iter_mut().zip(x.iter()) {
                *n += (c.norm_sqr() - *n) * k;
            }
        } else if lx < self.talker - 15.0 {
            for (n, c) in self.noise.iter_mut().zip(x.iter()) {
                let p = c.norm_sqr();
                *n = if p < *n { *n * 0.9 + p * 0.1 } else { *n * 1.005 + 1e-9 };
            }
        }
        self.floor = lx.min(self.floor + 0.02);
        if lx > self.floor + 15.0 && cut < 3.0 {
            self.talker = (self.talker + 0.02 * (lx - self.talker)).clamp(-60.0, -6.0);
        }
        let low = power(&x[1..=3]);
        let thump = low > lx + 10.0; // a knock on the desk is nearly all below 150 Hz
        // A sure laugh opens the way for the next ones: in a fit of laughter most "ha" are 50 ms of breath with little pitch.
        let sure = self.laughing == 0;
        let (cut_min, pitch_min, near, above, frames) = if sure { (CUT, PITCH, NEAR, 20.0, 2) } else { (15.0, 0.35, NEAR, 14.0, 1) };
        self.laughing = self.laughing.saturating_sub(1);
        let loud = cut > cut_min && lx > (self.floor + above).max(self.talker - near) && low < lx + 3.0 && power(&x[9..=100]) > lx - 20.0;
        let pitch = if loud && !thump { self.pitch() } else { 0.0 };
        if thump {
            self.hold = 0;
            self.run = 0;
        } else if pitch > pitch_min {
            self.run += 1; // breath looks voiced for a frame, a laugh for longer
            if self.run >= frames || self.hold > 0 {
                self.hold = HOLD;
                if pitch > PITCH || (self.run >= 2 && pitch > 0.55) {
                    self.laughing = LAUGHING;
                }
            }
        } else {
            self.run = 0;
            self.hold = self.hold.saturating_sub(1);
        }
        let on = self.hold > 0 && cut > 12.0 && lx > (self.floor + above - 5.0).max(self.talker - near - 8.0);
        let full = if pitch > 0.45 { 1.0 } else { 0.4 }; // the breaths between stay, but quieter
        self.mix += if on { (full - self.mix) / if full > self.mix { 2.0 } else { 4.0 } } else { -self.mix / 8.0 };
        if self.mix < 0.01 {
            return;
        }
        for k in 3..BINS {
            let p = x[k].norm_sqr();
            let d = x[k] * (1.0 - 2.0 * self.noise[k] / (p + 1e-12)).max(0.0);
            if d.norm_sqr() > y[k].norm_sqr() {
                y[k] = y[k] + (d - y[k]) * (self.mix * amount);
            }
        }
    }
}
