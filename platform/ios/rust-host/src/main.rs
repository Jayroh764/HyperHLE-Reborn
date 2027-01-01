//! Pure-Rust entry point for the arm64 iOS/iPadOS app.
//!
//! The patched SDL2 UIKit backend creates the application and calls
//! [`run_emulator`] once the app has finished launching. HyperHLE then opens
//! its built-in Rust app picker. No app path is passed, so every cold start
//! lands on the launcher instead of resuming a game.

#![cfg(target_os = "ios")]

use std::ffi::{c_char, c_int};
use std::panic::{catch_unwind, AssertUnwindSafe};

type SdlMainFunc = unsafe extern "C" fn(c_int, *mut *mut c_char) -> c_int;

extern "C" {
    /// SDL2's iOS entry point. It runs `UIApplicationMain`, then calls
    /// `main_function` on the main thread with the app's arguments.
    fn SDL_UIKitRunApp(
        argc: c_int,
        argv: *mut *mut c_char,
        main_function: Option<SdlMainFunc>,
    ) -> c_int;
}

/// `HyperHLE` is the only argument. With no app path, the core opens its
/// built-in launcher. A guest session returns to that launcher when it ends.
const PROGRAM_NAME: &[u8] = b"HyperHLE\0";

unsafe extern "C" fn run_emulator(_argc: c_int, _argv: *mut *mut c_char) -> c_int {
    // Keep the working directory at the .app folder, as the Swift host did,
    // for any core path that resolves relative resources.
    if let Ok(executable) = std::env::current_exe() {
        if let Some(app_dir) = executable.parent() {
            let _ = std::env::set_current_dir(app_dir);
        }
    }

    // A panic must never unwind across SDL's C frame. The core installs its
    // own panic hook, so the cause is already in the log when this catches it.
    let outcome = catch_unwind(AssertUnwindSafe(|| {
        touchHLE::main([String::from("HyperHLE")].into_iter())
    }));

    let status = match outcome {
        Ok(Ok(Some(termination))) => {
            eprintln!("HyperHLE: guest session ended: {termination:?}");
            0
        }
        Ok(Ok(None)) => 0,
        Ok(Err(error)) => {
            eprintln!("HyperHLE failed: {error}");
            1
        }
        Err(_) => {
            eprintln!("HyperHLE panicked; see the log above for the cause");
            2
        }
    };

    // With the `rust-host` feature, the core reopens the app picker after a
    // guest session ends. Reaching here means the picker itself could not run,
    // so exit instead of leaving a frozen window behind. Pressing the app icon
    // again starts a fresh launcher process.
    std::process::exit(status);
}

fn main() {
    let mut argv = [PROGRAM_NAME.as_ptr() as *mut c_char, std::ptr::null_mut()];
    // SDL_UIKitRunApp does not return until the process exits, so the literal
    // and this stack array stay alive for every use.
    unsafe {
        SDL_UIKitRunApp(1, argv.as_mut_ptr(), Some(run_emulator));
    }
}
