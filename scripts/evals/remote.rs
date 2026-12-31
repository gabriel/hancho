// Standalone so the Mac sharing weights needs only rustc and Tailscale.
#[cfg(not(target_os = "macos"))]
compile_error!("eval-remote requires macOS (Darwin open flags)");

use std::env;
use std::fs::{self, File};
use std::io::{self, BufRead, BufReader, Read, Write};
use std::net::{Ipv4Addr, SocketAddr, TcpListener, TcpStream};
use std::os::unix::fs::OpenOptionsExt;
use std::path::Path;
use std::process::Command;
use std::time::Duration;

const PORT: u16 = 47423;
const TIMEOUT: Duration = Duration::from_secs(90);
const MAX_LIST: u64 = 8 * 1024 * 1024;

fn tailscale_ip(peer: Option<&str>) -> io::Result<Ipv4Addr> {
    let output = Command::new("tailscale")
        .args(["ip", "-4", "--"])
        .args(peer)
        .output()
        .map_err(|e| io::Error::other(format!("Cannot run the Tailscale CLI: {e}")))?;
    if !output.status.success() {
        return Err(io::Error::other(
            String::from_utf8_lossy(&output.stderr).trim().to_owned(),
        ));
    }
    let address = String::from_utf8_lossy(&output.stdout);
    match address.trim().parse::<Ipv4Addr>() {
        Ok(ip) if matches!(ip.octets(), [100, 64..=127, _, _]) => Ok(ip),
        _ => Err(io::Error::other("Expected one Tailscale IPv4 address")),
    }
}

fn gguf(name: &str) -> bool {
    !name.starts_with('.')
        && name.ends_with(".gguf")
        && name
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || b"._-".contains(&b))
}

// One request per connection. The directory is an exact share identifier,
// never a path to open. An empty filename requests the directory listing.
fn line(reader: &mut impl BufRead) -> io::Result<String> {
    let mut value = String::new();
    reader.take(4096).read_line(&mut value)?;
    if value.pop() != Some('\n') {
        return Err(io::Error::other("Incomplete or oversized header"));
    }
    Ok(value)
}

fn send(stream: &mut TcpStream, root: &str) -> io::Result<()> {
    let mut request = BufReader::new(&*stream);
    let share = line(&mut request)?;
    let name = line(&mut request)?;
    if share != format!("hancho/1 {root}") {
        return writeln!(stream, "ERR Check the shared directory and Hancho version");
    }
    if name.is_empty() {
        let mut list = String::new();
        for entry in fs::read_dir(".")? {
            let entry = entry?;
            let name = entry.file_name();
            if let Some(name) = name.to_str().filter(|s| gguf(s))
                && entry.file_type()?.is_file()
            {
                list.push_str(name);
                list.push('\n');
                if list.len() as u64 > MAX_LIST {
                    return writeln!(stream, "ERR Too many model files");
                }
            }
        }
        writeln!(stream, "OK {}", list.len())?;
        return stream.write_all(list.as_bytes());
    }
    if !gguf(&name) {
        return writeln!(stream, "ERR Invalid GGUF filename");
    }
    // Darwin flags to reject symlink swaps and avoid blocking on FIFOs.
    const O_NOFOLLOW: i32 = 0x100;
    const O_NONBLOCK: i32 = 0x4;
    let Ok(file) = File::options()
        .read(true)
        .custom_flags(O_NOFOLLOW | O_NONBLOCK)
        .open(name)
    else {
        return writeln!(stream, "ERR Cannot open the requested GGUF");
    };
    let info = file.metadata()?;
    if !info.is_file() {
        return writeln!(stream, "ERR Expected a regular file");
    }
    writeln!(stream, "OK {}", info.len())?;
    io::copy(&mut file.take(info.len()), stream)?;
    Ok(())
}

fn handle(mut stream: TcpStream, root: &str, allowed: Ipv4Addr) -> io::Result<()> {
    if stream.peer_addr()?.ip() != allowed {
        return Ok(());
    }
    stream.set_read_timeout(Some(Duration::from_secs(15)))?;
    stream.set_write_timeout(Some(TIMEOUT))?;
    send(&mut stream, root)
}

fn serve(root: &str, peer: &str) -> io::Result<()> {
    let local = tailscale_ip(None)?;
    let allowed = tailscale_ip(Some(peer))?;
    // Anchor all subsequent opens here, even if the volume is renamed.
    env::set_current_dir(root)
        .map_err(|error| io::Error::other(format!("Cannot share {root}: {error}")))?;
    let listener = TcpListener::bind((local, PORT))
        .map_err(|error| io::Error::other(format!("Cannot listen on {local}:{PORT}: {error}")))?;
    eprintln!(
        "Sharing {root} read-only on {local}:{PORT} with {peer} ({allowed}). Ctrl-C to stop."
    );
    loop {
        let (stream, _) = listener.accept()?;
        if let Err(error) = handle(stream, root, allowed) {
            eprintln!("Transfer to {peer} failed: {error}");
        }
    }
}

fn receive(
    addr: SocketAddr,
    root: &str,
    name: &str,
    expected: Option<u64>,
    output: &mut impl Write,
) -> io::Result<()> {
    let mut stream = TcpStream::connect_timeout(&addr, Duration::from_secs(15))?;
    stream.set_write_timeout(Some(TIMEOUT))?;
    stream.set_read_timeout(Some(TIMEOUT))?;
    writeln!(stream, "hancho/1 {root}\n{name}")?;
    read_response(BufReader::new(stream), name, expected, output)
}

fn read_response(
    mut response: impl BufRead,
    name: &str,
    expected: Option<u64>,
    output: &mut impl Write,
) -> io::Result<()> {
    let header = line(&mut response)?;
    let Some(size) = header
        .strip_prefix("OK ")
        .and_then(|s| s.parse::<u64>().ok())
    else {
        return Err(io::Error::other(header));
    };
    if expected.map_or(size > MAX_LIST, |pin| size != pin) {
        return Err(io::Error::other(format!(
            "Unexpected size for {name}: {size} bytes"
        )));
    }
    if io::copy(&mut response.take(size), output)? != size {
        return Err(io::Error::other("Incomplete model transfer"));
    }
    Ok(())
}

fn run() -> io::Result<()> {
    let args: Vec<_> = env::args().skip(1).collect();
    let [action, directory, rest @ ..] = args.as_slice() else {
        return Err(io::Error::other("Expected action and model directory"));
    };
    let root = directory.trim_end_matches('/');
    if !Path::new(root).is_absolute() || root.contains(['\r', '\n']) {
        return Err(io::Error::other("Expected an absolute model directory"));
    }
    match (action.as_str(), rest) {
        ("serve", [flag, peer]) if flag == "--allow" => serve(root, peer),
        ("list", [host]) => receive(
            (tailscale_ip(Some(host))?, PORT).into(),
            root,
            "",
            None,
            &mut io::stdout(),
        ),
        ("get", [host, name, size]) if gguf(name) => {
            let size = size
                .parse()
                .map_err(|_| io::Error::other("Invalid GGUF size"))?;
            receive(
                (tailscale_ip(Some(host))?, PORT).into(),
                root,
                name,
                Some(size),
                &mut File::create_new(name)?,
            )
        }
        _ => Err(io::Error::other(
            "Invalid arguments. To share, use mise eval-serve /absolute/folder --allow <peer>",
        )),
    }
}

fn main() {
    if let Err(error) = run() {
        eprintln!("{error}");
        std::process::exit(1);
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::thread;

    const ROOT: &str = "/Remote Models";

    fn request(
        allowed: Ipv4Addr,
        root: &str,
        name: &str,
        expected: Option<u64>,
    ) -> io::Result<Vec<u8>> {
        let listener = TcpListener::bind((Ipv4Addr::LOCALHOST, 0))?;
        let addr = listener.local_addr()?;
        let server = thread::spawn(move || handle(listener.accept()?.0, ROOT, allowed));
        let mut data = Vec::new();
        let result = receive(addr, root, name, expected, &mut data);
        server.join().unwrap()?;
        result?;
        Ok(data)
    }

    #[test]
    fn reject_incomplete_and_oversized_transfers() {
        let mut data = Vec::new();
        let partial = b"OK 8\ntwo".as_slice();
        assert!(read_response(partial, "two.gguf", Some(8), &mut data).is_err());
        assert_eq!(data, b"two");
        data.clear();
        let oversized = b"OK 9\ntwo.gguf!".as_slice();
        assert!(read_response(oversized, "two.gguf", Some(8), &mut data).is_err());
        let list = format!("OK {}\nignored", MAX_LIST + 1);
        assert!(read_response(list.as_bytes(), "", None, &mut data).is_err());
        assert!(data.is_empty());
    }

    #[test]
    fn share_only_regular_ggufs_with_the_selected_peer() {
        // The script test runs this binary in a private fixture directory.
        let peer = Ipv4Addr::LOCALHOST;
        assert_eq!(request(peer, ROOT, "", None).unwrap(), b"two.gguf\n");
        assert_eq!(
            request(peer, ROOT, "two.gguf", Some(8)).unwrap(),
            b"two.gguf"
        );
        assert!(request(peer, ROOT, "two.gguf", Some(7)).is_err());
        assert!(request(peer, "/Other", "", None).is_err());
        assert!(request(Ipv4Addr::UNSPECIFIED, ROOT, "", None).is_err());
        for bad in ["link.gguf", "../private.gguf", "folder.gguf", "notes.txt"] {
            assert!(request(peer, ROOT, bad, Some(8)).is_err());
        }
    }
}
