//! The Windows console's output code page. A console shows the bytes it is
//! given in that code page, often 437 or 1252 rather than UTF-8, so text
//! such as "m³" or "Factory Cart™" would print garbled. fac switches the
//! console to UTF-8 for its run and puts the old code page back after, also
//! when the run is stopped with Ctrl+C or the window closes. Output to a file
//! or a pipe is UTF-8 either way. Elsewhere this does nothing.

const builtin = @import("builtin");
const std = @import("std");

const utf8: c_uint = 65001;

/// The code page to put back; 0 when nothing was changed.
var original: std.atomic.Value(c_uint) = .init(0);

/// Sets the console to UTF-8, when there is one and it is not already.
pub fn useUtf8() void {
    if (builtin.os.tag != .windows) return;
    const current = kernel32.GetConsoleOutputCP();
    // 0: the process has no console.
    if (current == 0 or current == utf8) return;
    original.store(current, .release);
    // Put the code page back if Ctrl+C, Ctrl+Break, or closing the window
    // ends the run before `restore`. Without the handler it is only not put
    // back early, so a failure here changes nothing else.
    _ = kernel32.SetConsoleCtrlHandler(&onControl, 1);
    if (kernel32.SetConsoleOutputCP(utf8) == 0) original.store(0, .release);
}

/// Puts back the code page `useUtf8` changed, once.
pub fn restore() void {
    if (builtin.os.tag != .windows) return;
    const code_page = original.swap(0, .acq_rel);
    if (code_page != 0) _ = kernel32.SetConsoleOutputCP(code_page); // Nothing to do if it fails: fac is exiting.
}

fn onControl(_: c_ulong) callconv(.winapi) c_int {
    restore();
    return 0; // Not handled: the default handler ends the process as usual.
}

const kernel32 = struct {
    extern "kernel32" fn GetConsoleOutputCP() callconv(.winapi) c_uint;
    extern "kernel32" fn SetConsoleOutputCP(code_page: c_uint) callconv(.winapi) c_int;
    extern "kernel32" fn SetConsoleCtrlHandler(handler: ?*const fn (c_ulong) callconv(.winapi) c_int, add: c_int) callconv(.winapi) c_int;
};
