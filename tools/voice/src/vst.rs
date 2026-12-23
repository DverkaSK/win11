//! The VST2 ABI by hand (64-bit layout), and the few Windows calls needed.
use crate::{Voice, PARAMS};
use std::ffi::c_void;
use std::panic::{catch_unwind, AssertUnwindSafe};
use std::path::PathBuf;

type Dispatcher = extern "C" fn(*mut AEffect, i32, i32, isize, *mut c_void, f32) -> isize;
type Process = extern "C" fn(*mut AEffect, *const *const f32, *mut *mut f32, i32);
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
    process_double_replacing: *const c_void,
    future: [u8; 56],
}

extern "system" {
    fn GetModuleHandleExW(flags: u32, addr: *const u16, module: *mut *mut c_void) -> i32;
    fn GetModuleFileNameW(module: *mut c_void, buf: *mut u16, len: u32) -> u32;
    fn LoadLibraryW(name: *const u16) -> *mut c_void;
    fn GetProcAddress(module: *mut c_void, name: *const u8) -> *mut c_void;
    fn GetCurrentThread() -> *mut c_void;
    fn SetThreadPriority(thread: *mut c_void, priority: i32) -> i32;
}

fn wide(s: &str) -> Vec<u16> {
    s.encode_utf16().chain([0]).collect()
}

/// Folder this DLL is in.
pub fn module_dir() -> Option<PathBuf> {
    use std::os::windows::ffi::OsStringExt;
    unsafe {
        let mut m = std::ptr::null_mut();
        // FROM_ADDRESS | UNCHANGED_REFCOUNT
        if GetModuleHandleExW(4 | 2, module_dir as *const () as *const u16, &mut m) == 0 {
            return None;
        }
        let mut b = [0u16; 1024];
        let n = GetModuleFileNameW(m, b.as_mut_ptr(), 1024) as usize;
        PathBuf::from(std::ffi::OsString::from_wide(&b[..n])).parent().map(|p| p.to_path_buf())
    }
}

/// Never unload this DLL from the process.
pub fn keep_loaded() {
    unsafe {
        let mut m = std::ptr::null_mut();
        GetModuleHandleExW(4 | 1, module_dir as *const () as *const u16, &mut m); // FROM_ADDRESS | PIN
    }
}

/// The scheduling class Windows gives to audio threads (MMCSS "Pro Audio"), and no slow denormal numbers.
pub fn realtime_thread() {
    unsafe {
        SetThreadPriority(GetCurrentThread(), 15); // time critical, until MMCSS takes over
        let avrt = LoadLibraryW(wide("avrt.dll").as_ptr());
        let f = if avrt.is_null() { std::ptr::null_mut() } else { GetProcAddress(avrt, b"AvSetMmThreadCharacteristicsW\0".as_ptr()) };
        let mut task = 0u32;
        if !f.is_null() {
            let f: extern "system" fn(*const u16, *mut u32) -> *mut c_void = std::mem::transmute(f);
            f(wide("Pro Audio").as_ptr(), &mut task);
        }
        let mut csr = 0u32;
        std::arch::asm!("stmxcsr [{}]", in(reg) &mut csr);
        csr |= 0x8040; // flush to zero, denormals are zero
        std::arch::asm!("ldmxcsr [{}]", in(reg) &csr);
    }
}

fn state<'a>(e: *mut AEffect) -> Option<&'a mut Voice> {
    unsafe { ((*e).object as *mut Voice).as_mut() }
}

unsafe fn put_str(ptr: *mut c_void, s: &str) {
    if !ptr.is_null() {
        std::ptr::copy_nonoverlapping(s.as_ptr(), ptr as *mut u8, s.len());
        *(ptr as *mut u8).add(s.len()) = 0;
    }
}

extern "C" fn dispatcher(e: *mut AEffect, op: i32, index: i32, value: isize, ptr: *mut c_void, opt: f32) -> isize {
    if e.is_null() {
        return 0;
    }
    catch_unwind(AssertUnwindSafe(|| unsafe {
        match op {
            1 => {
                // effClose
                if !(*e).object.is_null() {
                    drop(Box::from_raw((*e).object as *mut Voice));
                }
                drop(Box::from_raw(e));
                1
            }
            6 | 7 => {
                // effGetParamLabel, effGetParamDisplay
                let v = state(e).and_then(|s| s.params.get(index as usize).copied()).unwrap_or(0.0);
                put_str(ptr, &if op == 7 { format!("{v:.2}") } else { String::new() });
                0
            }
            8 => {
                // effGetParamName
                put_str(ptr, PARAMS.get(index as usize).map_or("", |p| p.0));
                0
            }
            10 => {
                if let Some(s) = state(e) {
                    s.rate = opt;
                }
                0
            }
            12 => {
                // effMainsChanged
                if let Some(s) = state(e) {
                    if value != 0 {
                        s.start()
                    } else {
                        s.stop()
                    }
                }
                0
            }
            35 => 1, // effGetPlugCategory: effect
            45 | 48 => {
                put_str(ptr, "Voice");
                1
            }
            47 => {
                put_str(ptr, "win11");
                1
            }
            49 => 1000, // effGetVendorVersion
            58 => 2400, // effGetVstVersion
            _ => 0,
        }
    }))
    .unwrap_or(0)
}

extern "C" fn set_parameter(e: *mut AEffect, i: i32, v: f32) {
    if let Some(p) = state(e).and_then(|s| s.params.get_mut(i as usize)) {
        if v.is_finite() {
            *p = v;
        }
    }
}

extern "C" fn get_parameter(e: *mut AEffect, i: i32) -> f32 {
    state(e).and_then(|s| s.params.get(i as usize).copied()).unwrap_or(0.0)
}

fn run(e: *mut AEffect, inp: *const *const f32, out: *mut *mut f32, frames: i32, add: bool) {
    let (Some(s), true) = (state(e), frames > 0) else { return };
    let _ = catch_unwind(AssertUnwindSafe(|| unsafe {
        let n = frames as usize;
        let (l, r) = (std::slice::from_raw_parts(*inp, n), std::slice::from_raw_parts(*inp.add(1), n));
        // both channels carry the same capsule; a channel the host left empty must not halve the level
        let one = r.iter().all(|v| *v == 0.0);
        let mut m: Vec<f32> = if one { l.to_vec() } else { l.iter().zip(r).map(|(a, b)| 0.5 * (a + b)).collect() };
        let ok = s.process(&mut m);
        for c in 0..2 {
            let src = if ok { &m[..] } else if c == 0 { l } else { r };
            let src: Vec<f32> = src.to_vec(); // in and out may be the same buffer
            let o = std::slice::from_raw_parts_mut(*out.add(c), n);
            for i in 0..n {
                o[i] = if add { o[i] + src[i] } else { src[i] };
            }
        }
    }));
}

extern "C" fn process_replacing(e: *mut AEffect, inp: *const *const f32, out: *mut *mut f32, frames: i32) {
    run(e, inp, out, frames, false)
}

extern "C" fn process_accumulating(e: *mut AEffect, inp: *const *const f32, out: *mut *mut f32, frames: i32) {
    run(e, inp, out, frames, true)
}

#[no_mangle]
pub extern "C" fn VSTPluginMain(_host: HostCallback) -> *mut AEffect {
    let object = Box::into_raw(Box::new(Voice::new())) as *mut c_void;
    Box::into_raw(Box::new(AEffect {
        magic: 0x5673_7450, // 'VstP'
        dispatcher,
        process: process_accumulating,
        set_parameter,
        get_parameter,
        num_programs: 0,
        num_params: PARAMS.len() as i32,
        num_inputs: 2,
        num_outputs: 2,
        flags: 1 << 4, // effFlagsCanReplacing
        reserved1: 0,
        reserved2: 0,
        initial_delay: 2952,
        real_qualities: 0,
        off_qualities: 0,
        io_ratio: 1.0,
        object,
        user: std::ptr::null_mut(),
        unique_id: 0x566F_6963, // 'Voic'
        version: 1000,
        process_replacing,
        process_double_replacing: std::ptr::null(),
        future: [0; 56],
    }))
}
