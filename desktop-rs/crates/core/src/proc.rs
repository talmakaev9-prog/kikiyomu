//! The one way to start another program. On Windows a program started from a window application opens a console
//! window for a moment unless it is told not to; every child process (ffmpeg, nvidia-smi, the folder opener) goes through here.
use std::ffi::OsStr;
use std::process::Command;

pub fn command(program: impl AsRef<OsStr>) -> Command {
    let mut c = Command::new(program);
    #[cfg(windows)]
    std::os::windows::process::CommandExt::creation_flags(&mut c, 0x0800_0000); // CREATE_NO_WINDOW
    c
}
