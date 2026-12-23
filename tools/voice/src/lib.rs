//! Voice: a VST2 effect that makes a finished voice out of a raw microphone (written for a Fifine AM8 in Equalizer APO).
//!
//! 48 kHz mono mix -> two streaming neural denoisers on the same frames, blended (their mistakes differ, so the average
//! has fewer artifacts than either) -> laughter and shouts they cut are given back -> low cut, less mud, more air -> slow auto level -> fast rider -> soft compressor -> limiter.
//! Models: DPDFNet2 48 kHz (Ceva, Apache-2.0) and OpenNC v1 (Apache-2.0), run by ONNX Runtime (MIT) on the CPU.
//! Files next to the DLL, in the folder "voice": onnxruntime.dll, dpdfnet2.onnx, opennc.onnx. Without them, or at another
//! sample rate, the sound passes through unchanged.
//!
//! The networks run in a worker thread one 10 ms frame behind the audio callback, so a busy PC (games) has a whole frame
//! to absorb a spike. Latency: 2400 (DPDFNet) + 480 (worker) + 72 (limiter) samples = 61.5 ms.
//! What was learned (noise statistics, the talker's level) is kept for the next stream of the same process.
//!
//! Parameters are plain values, not 0..1: Equalizer APO passes them by name as written in the config.

mod dsp;
mod nets;
mod rescue;
mod vst;

use dsp::Post;
use nets::Nets;
use std::collections::VecDeque;
use std::panic::{catch_unwind, AssertUnwindSafe};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Condvar, Mutex};
use std::thread::JoinHandle;
use std::time::Duration;

pub const HOP: usize = 480;

/// name, default
pub const PARAMS: [(&str, f32); 10] = [
    ("Blend", 0.65),     // share of DPDFNet2 in the mix, the rest is OpenNC
    ("LowCut", 65.0),    // Hz
    ("Mud", -2.0),       // dB at 350 Hz
    ("Air", 3.0),        // dB above 9 kHz
    ("Target", -12.0),   // dBFS, active speech before the rider and the compressor
    ("MaxGain", 32.0),   // dB, the most the auto level adds
    ("Threshold", -14.0), // dBFS, compressor
    ("Ratio", 2.0),
    ("Ceiling", -1.5), // dBFS, limiter
    ("Laugh", 1.0),    // 1 = give back laughter and shouts the networks take for noise, 0 = leave it to them
];
pub type Params = [f32; PARAMS.len()];

#[derive(Default)]
struct Queues {
    input: VecDeque<f32>,
    output: VecDeque<f32>,
    done: u64, // frames finished, to tell a slow worker from a dead one
}

struct Shared {
    q: Mutex<Queues>,
    wake: Condvar,  // input is there
    ready: Condvar, // output is there
    stop: AtomicBool,
}

pub struct Voice {
    pub rate: f32,
    pub params: Params,
    shared: Option<Arc<Shared>>,
    worker: Option<JoinHandle<()>>,
    late: usize, // samples of silence given out instead of a late frame, dropped again when it comes
}

impl Voice {
    pub fn new() -> Voice {
        let mut params = [0.0; PARAMS.len()];
        for (p, d) in params.iter_mut().zip(PARAMS.iter()) {
            *p = d.1;
        }
        Voice { rate: 48000.0, params, shared: None, worker: None, late: 0 }
    }

    pub fn start(&mut self) {
        self.stop();
        if self.rate != 48000.0 {
            return;
        }
        let Some(mut nets) = Nets::take() else { return };
        let mut post = Post::new(&self.params);
        let blend = self.params[0].clamp(0.0, 1.0);
        let laugh = self.params[9].clamp(0.0, 1.0);
        let sh = Arc::new(Shared { q: Mutex::default(), wake: Condvar::new(), ready: Condvar::new(), stop: AtomicBool::new(false) });
        sh.q.lock().unwrap().output.extend(std::iter::repeat(0.0).take(HOP));
        let s = sh.clone();
        let (up, is_up) = std::sync::mpsc::channel();
        self.worker = std::thread::Builder::new()
            .name("voice".into())
            .spawn(move || {
                vst::realtime_thread();
                let _ = up.send(());
                let mut frame = [0f32; HOP];
                loop {
                    {
                        let mut q = s.q.lock().unwrap();
                        while q.input.len() < HOP && !s.stop.load(Ordering::Relaxed) {
                            q = s.wake.wait(q).unwrap();
                        }
                        if s.stop.load(Ordering::Relaxed) {
                            break;
                        }
                        for v in frame.iter_mut() {
                            *v = q.input.pop_front().unwrap_or(0.0);
                        }
                    }
                    let ok = catch_unwind(AssertUnwindSafe(|| {
                        if nets.process(&mut frame, blend, laugh) {
                            post.process(&mut frame);
                            true
                        } else {
                            false
                        }
                    }));
                    if !matches!(ok, Ok(true)) {
                        break; // the callback notices and lets the sound through
                    }
                    let mut q = s.q.lock().unwrap();
                    q.output.extend(frame.iter());
                    q.done += 1;
                    s.ready.notify_one();
                }
                post.remember();
                nets.give_back();
            })
            .ok();
        if self.worker.is_some() {
            // on a loaded PC a new thread waits its turn until it has its priority: do that before the sound starts
            let _ = is_up.recv_timeout(Duration::from_secs(2));
            self.shared = Some(sh);
        }
        self.late = 0;
    }

    pub fn stop(&mut self) {
        if let Some(s) = self.shared.take() {
            {
                let _q = s.q.lock(); // so that the flag is not set between the worker's check and its wait
                s.stop.store(true, Ordering::Relaxed);
            }
            s.wake.notify_all();
        }
        if let Some(w) = self.worker.take() {
            let _ = w.join();
        }
    }

    /// Mono in place. False = not running, the caller passes the input through.
    pub fn process(&mut self, x: &mut [f32]) -> bool {
        let Some(s) = self.shared.as_ref() else { return false };
        let Ok(mut q) = s.q.lock() else { return false };
        q.input.extend(x.iter().map(|v| if v.is_finite() { v.clamp(-1.0, 1.0) } else { 0.0 }));
        s.wake.notify_one();
        while q.output.len() < x.len() + self.late {
            let before = q.done;
            let (g, t) = match s.ready.wait_timeout(q, Duration::from_millis(500)) {
                Ok(r) => r,
                Err(_) => return false,
            };
            q = g;
            if t.timed_out() && q.done == before {
                if self.worker.as_ref().map_or(true, |w| w.is_finished()) {
                    drop(q);
                    self.shared = None;
                    return false;
                }
                break;
            }
        }
        let skip = self.late.min(q.output.len());
        q.output.drain(..skip);
        self.late -= skip;
        for v in x.iter_mut() {
            *v = match q.output.pop_front() {
                Some(o) => o,
                None => {
                    self.late += 1;
                    0.0
                }
            };
        }
        true
    }
}

impl Drop for Voice {
    fn drop(&mut self) {
        self.stop();
    }
}
