//! Console formatting for the ARMv7 PL011 backend.

/// Write formatted text to the PL011 serial console.
#[macro_export]
macro_rules! print {
    ($($arg:tt)*) => {{
        $crate::os::armv7::serial::write_fmt(core::format_args!($($arg)*));
    }};
}

/// Write formatted text followed by a newline.
#[macro_export]
macro_rules! println {
    () => ($crate::print!("\n"));
    ($fmt:expr_2021) => ($crate::print!(concat!($fmt, "\n")));
    ($fmt:expr_2021, $($arg:tt)*) => ($crate::print!(concat!($fmt, "\n"), $($arg)*));
}
