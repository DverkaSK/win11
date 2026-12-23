//! Laughter and shouts: the networks are trained on speech and take much of them for noise. A frame that is as loud as the
//! talker, has a pitch and harmonics (keys, clicks, thumps and hiss do not) and is still cut by the networks gets the dry
//! sound back, less the steady noise. In speech the networks cut nothing, so nothing changes there.
use crate::dsp::Biquad;
use crate::nets::{BINS, DELAY, N};
use crate::HOP;
use rustfft::num_complex::Complex32 as C;

const PITCH: f32 = 0.75; // autocorrelation peak of a voiced sound
const CUT: f32 = 5.0; // dB taken by the networks
const NEAR: f32 = 12.0; // dB below the talker's level still counts as the talker
const GONE: f32 = 8.0; // dB below the talker's level: the voice is all but lost. Without this, breath on the capsule (which the
                        // networks are right to take away) brought the dry sound back into plain speech
const HOLD: u32 = 25; // frames: the breaths between "ha" and "ha"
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
        let ly = power(&y[4..=100]);
        let cut = lx - ly;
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
        let thump = power(&x[1..=3]) > lx + 10.0; // a knock on the desk is nearly all below 150 Hz
        if thump {
            self.hold = 0;
        } else if cut > CUT && ly < self.talker - GONE && lx > (self.floor + 20.0).max(self.talker - NEAR) && power(&x[9..=100]) > lx - 7.0 && self.pitch() > PITCH {
            self.run += 1; // breath looks voiced for a frame or two, a laugh for longer
            if self.run >= 2 || self.hold > 0 {
                self.hold = HOLD;
            }
        } else {
            self.run = 0;
            self.hold = self.hold.saturating_sub(1);
        }
        let on = self.hold > 0 && cut > 3.0 && lx > (self.floor + 14.0).max(self.talker - NEAR - 8.0);
        self.mix += if on { (1.0 - self.mix) / 2.0 } else { -self.mix / 8.0 };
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
