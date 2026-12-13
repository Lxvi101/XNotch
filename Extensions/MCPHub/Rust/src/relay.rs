use std::{
    io::{Read, Result, Write},
    path::Path,
};
// Avoid starting a Tokio runtime, allocating a thread or parsing JSON in the relay.
pub fn shim(root: &Path) -> Result<()> {
    let mut socket = std::os::unix::net::UnixStream::connect(root.join("hub.sock"))?;
    let cwd = std::env::current_dir().ok();
    let bytes = cwd
        .as_deref()
        .and_then(Path::to_str)
        .unwrap_or("")
        .as_bytes();
    socket.write_all(&[0])?;
    socket.write_all(&(bytes.len() as u32).to_be_bytes())?;
    socket.write_all(bytes)?;
    use std::os::fd::AsRawFd;
    let mut fds = [0, socket.as_raw_fd()].map(|fd| libc::pollfd {
        fd,
        events: libc::POLLIN,
        revents: 0,
    });
    let mut buf = [0; 16384];
    let mut stdin = std::io::stdin().lock();
    let mut stdout = std::io::stdout().lock();
    loop {
        if unsafe { libc::poll(fds.as_mut_ptr(), 2, -1) } < 0 {
            let e = std::io::Error::last_os_error();
            if e.kind() == std::io::ErrorKind::Interrupted {
                continue;
            }
            return Err(e);
        }
        if fds[0].revents != 0 {
            let n = stdin.read(&mut buf)?;
            if n == 0 {
                break;
            }
            socket.write_all(&buf[..n])?;
        }
        if fds[1].revents != 0 {
            let n = socket.read(&mut buf)?;
            if n == 0 {
                break;
            }
            stdout.write_all(&buf[..n])?;
            stdout.flush()?;
        }
    }
    Ok(())
}
