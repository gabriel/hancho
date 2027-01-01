// Only the authorized Tailscale connection sees the one-use credential.
// The temporary LAN listener accepts no commands, paths or filenames.
use super::TIMEOUT;
use if_addrs::{IfAddr, Ifv4Addr};
use rustls::{
    ClientConfig, ClientConnection, RootCertStore, ServerConfig, ServerConnection, StreamOwned,
};
use std::io::{self, Read, Write};
use std::net::{Ipv4Addr, SocketAddrV4, TcpListener, TcpStream};
use std::time::Duration;

const SETUP: Duration = Duration::from_secs(3);
const DNS: &str = "eval.hancho.invalid";

fn interfaces() -> Vec<Ifv4Addr> {
    if_addrs::get_if_addrs()
        .unwrap_or_default()
        .into_iter()
        .filter_map(|iface| {
            let IfAddr::V4(v) = iface.addr else {
                return None;
            };
            let eligible = if cfg!(test) {
                v.ip == Ipv4Addr::LOCALHOST
            } else {
                iface.name.starts_with("en") && v.ip.is_private()
            };
            eligible.then_some(v)
        })
        .collect()
}

pub fn addresses() -> String {
    interfaces()
        .iter()
        .map(|v| v.ip.to_string())
        .collect::<Vec<_>>()
        .join(" ")
}

fn local_for(peer: Ipv4Addr) -> Option<Ipv4Addr> {
    interfaces()
        .into_iter()
        .find(|v| v.ip & v.netmask == peer & v.netmask)
        .map(|v| v.ip)
}

fn setup(socket: &TcpStream) -> io::Result<()> {
    socket.set_read_timeout(Some(SETUP))?;
    socket.set_write_timeout(Some(SETUP))
}

type Sender = StreamOwned<ServerConnection, TcpStream>;
type Receiver = StreamOwned<ClientConnection, TcpStream>;

pub fn offer(control: &mut TcpStream, peers: &str) -> io::Result<Option<Sender>> {
    let Some(ip) = peers
        .split_whitespace()
        .filter_map(|s| s.parse().ok())
        .find_map(local_for)
    else {
        return Ok(None);
    };
    let Ok(listener) = TcpListener::bind((ip, 0)) else {
        return Ok(None);
    };
    listener.set_nonblocking(true)?;
    let identity =
        rcgen::generate_simple_self_signed(vec![DNS.into()]).map_err(io::Error::other)?;
    let cert = identity.cert.der();
    let config =
        ServerConfig::builder_with_provider(rustls::crypto::aws_lc_rs::default_provider().into())
            .with_protocol_versions(&[&rustls::version::TLS13])
            .map_err(io::Error::other)?
            .with_no_client_auth()
            .with_single_cert(
                vec![cert.clone()],
                rustls::pki_types::PrivatePkcs8KeyDer::from(identity.signing_key.serialize_der())
                    .into(),
            )
            .map_err(io::Error::other)?;
    let mut secret = [0; 32];
    getrandom::fill(&mut secret).map_err(|_| io::Error::other("Cannot generate LAN credential"))?;
    writeln!(control, "LAN {} {}", listener.local_addr()?, cert.len())?;
    control.write_all(cert)?;
    control.write_all(&secret)?;

    // Wait for the TCP connect result before accept so blocked LANs fall back promptly.
    let mut ready = [0];
    control.read_exact(&mut ready)?;
    if ready != [1] {
        return Ok(None);
    }
    let Ok((socket, _)) = listener.accept() else {
        return Ok(None);
    };
    drop(listener);
    socket.set_nonblocking(false)?;
    setup(&socket)?;
    let mut tls = StreamOwned::new(
        ServerConnection::new(config.into()).map_err(io::Error::other)?,
        socket,
    );
    let mut proof = [0; 32];
    if tls.read_exact(&mut proof).is_err() || proof != secret {
        return Ok(None);
    }
    tls.sock.set_write_timeout(Some(TIMEOUT))?;
    Ok(Some(tls))
}

pub fn connect(
    control: &mut io::BufReader<TcpStream>,
    offer: &str,
) -> io::Result<Option<Receiver>> {
    let invalid = || io::Error::other("Invalid LAN offer");
    let (addr, len) = offer.split_once(' ').ok_or_else(invalid)?;
    let addr: SocketAddrV4 = addr.parse().map_err(|_| invalid())?;
    let len = len
        .parse::<usize>()
        .ok()
        .filter(|n| *n <= 4096)
        .ok_or_else(invalid)?;
    let mut cert = vec![0; len];
    let mut secret = [0; 32];
    control.read_exact(&mut cert)?;
    control.read_exact(&mut secret)?;
    let socket =
        local_for(*addr.ip()).and_then(|_| TcpStream::connect_timeout(&addr.into(), SETUP).ok());
    control.get_mut().write_all(&[u8::from(socket.is_some())])?;
    let Some(socket) = socket else {
        return Ok(None);
    };
    authenticate(socket, cert, &secret)
}

fn authenticate(
    socket: TcpStream,
    cert: Vec<u8>,
    secret: &[u8; 32],
) -> io::Result<Option<Receiver>> {
    setup(&socket)?;
    let mut roots = RootCertStore::empty();
    roots.add(cert.into()).map_err(io::Error::other)?;
    let config =
        ClientConfig::builder_with_provider(rustls::crypto::aws_lc_rs::default_provider().into())
            .with_protocol_versions(&[&rustls::version::TLS13])
            .map_err(io::Error::other)?
            .with_root_certificates(roots)
            .with_no_client_auth();
    let client =
        ClientConnection::new(config.into(), DNS.try_into().unwrap()).map_err(io::Error::other)?;
    let mut tls = StreamOwned::new(client, socket);
    if tls.write_all(secret).and_then(|()| tls.flush()).is_err() {
        return Ok(None);
    }
    tls.sock.set_read_timeout(Some(TIMEOUT))?;
    Ok(Some(tls))
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::io::BufReader;

    #[test]
    fn reject_wrong_credential_and_declined_offer() -> io::Result<()> {
        for ready in [0, 1] {
            let listener = TcpListener::bind((Ipv4Addr::LOCALHOST, 0))?;
            let mut control = BufReader::new(TcpStream::connect(listener.local_addr()?)?);
            let server = std::thread::spawn(move || {
                let mut stream = listener.accept()?.0;
                assert!(offer(&mut stream, "127.0.0.1")?.is_none());
                stream.write_all(b"fallback")
            });
            let header = crate::line(&mut control)?;
            let (addr, len) = header
                .strip_prefix("LAN ")
                .unwrap()
                .split_once(' ')
                .unwrap();
            let mut cert = vec![0; len.parse().unwrap()];
            control.read_exact(&mut cert)?;
            let mut secret = [0; 32];
            control.read_exact(&mut secret)?;
            if ready == 1 {
                let socket = TcpStream::connect(addr)?;
                control.get_mut().write_all(&[1])?;
                secret[0] ^= 1;
                let _ = authenticate(socket, cert, &secret)?;
            } else {
                control.get_mut().write_all(&[0])?;
            }
            let mut result = String::new();
            control.read_to_string(&mut result)?;
            server.join().unwrap()?;
            assert_eq!(result, "fallback");
        }
        Ok(())
    }
}
