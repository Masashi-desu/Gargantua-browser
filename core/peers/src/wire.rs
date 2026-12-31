//! One request per authenticated channel. Both static keys are established
//! out of band. No application data in the replayable first handshake flight.
use super::*;
use snow::{Builder, TransportState};
use std::io::{self, Read, Write};
use std::net::{SocketAddr, TcpStream};

const CHUNK: usize = 48 * 1024;
const MAX_RESPONSE: usize = 2 * 1024 * 1024;
const INVALID: io::ErrorKind = io::ErrorKind::InvalidData;

fn builder() -> io::Result<Builder<'static>> {
    let suite = "Noise_IK_25519_ChaChaPoly_BLAKE2s"
        .parse()
        .map_err(|_| INVALID)?;
    Builder::new(suite)
        .prologue(b"gargantua/files/1")
        .map_err(|_| INVALID.into())
}

pub(super) fn identity() -> io::Result<Identity> {
    let mut key = builder()?.generate_keypair().map_err(|_| INVALID)?;
    let private = key.private.as_slice().try_into().map_err(|_| INVALID)?;
    key.private.zeroize();
    Ok(Identity {
        private,
        public: key.public.as_slice().try_into().map_err(|_| INVALID)?,
    })
}

struct Channel {
    io: TcpStream,
    cipher: TransportState,
    deadline: Instant,
}

fn frame(io: &mut TcpStream, data: &[u8]) -> io::Result<()> {
    let length = u16::try_from(data.len()).map_err(|_| INVALID)?;
    io.write_all(&length.to_be_bytes())?;
    io.write_all(data)
}

fn packet(io: &mut TcpStream, max: usize) -> io::Result<Vec<u8>> {
    let mut head = [0; 2];
    io.read_exact(&mut head)?;
    let len = usize::from(u16::from_be_bytes(head));
    if len < 16 || len > max {
        return Err(INVALID.into());
    }
    let mut body = vec![0; len];
    io.read_exact(&mut body)?;
    Ok(body)
}

impl Channel {
    fn connect(mut io: TcpStream, local: &[u8; 32], peer: Option<&PublicKey>) -> io::Result<Self> {
        // Some platforms inherit nonblocking mode from the accept socket.
        io.set_nonblocking(false)?;
        io.set_nodelay(true)?;
        io.set_read_timeout(Some(Duration::from_secs(3)))?;
        io.set_write_timeout(Some(Duration::from_secs(3)))?;
        let builder = builder()?.local_private_key(local).map_err(|_| INVALID)?;
        let mut noise = if let Some(key) = peer {
            builder
                .remote_public_key(key)
                .and_then(Builder::build_initiator)
        } else {
            builder.build_responder()
        }
        .map_err(|_| INVALID)?;
        let mut buffer = [0; 256];
        for outbound in [peer.is_some(), peer.is_none()] {
            if outbound {
                let size = noise.write_message(&[], &mut buffer).map_err(|_| INVALID)?;
                frame(&mut io, &buffer[..size])?;
            } else if noise
                .read_message(&packet(&mut io, 256)?, &mut buffer)
                .map_err(|_| INVALID)?
                != 0
            {
                return Err(INVALID.into());
            }
        }
        let cipher = noise.into_transport_mode().map_err(|_| INVALID)?;
        io.set_read_timeout(Some(Duration::from_secs(8)))?;
        Ok(Self {
            io,
            cipher,
            deadline: Instant::now() + Duration::from_secs(18),
        })
    }

    fn send(&mut self, data: &[u8], valid: impl Fn() -> bool) -> io::Result<()> {
        if data.len() > MAX_RESPONSE {
            return Err(INVALID.into());
        }
        let mut out = vec![0; CHUNK + 16];
        // The total length and every chunk are authenticated records.
        let length = (data.len() as u32).to_be_bytes();
        for bytes in std::iter::once(length.as_slice()).chain(data.chunks(CHUNK)) {
            if !valid() || Instant::now() > self.deadline {
                return Err(io::ErrorKind::Interrupted.into());
            }
            let n = self
                .cipher
                .write_message(bytes, &mut out)
                .map_err(|_| INVALID)?;
            frame(&mut self.io, &out[..n])?;
        }
        Ok(())
    }

    fn receive(&mut self, max: usize, valid: impl Fn() -> bool) -> io::Result<Vec<u8>> {
        let mut length = [0u8; 4];
        if self
            .cipher
            .read_message(&packet(&mut self.io, 20)?, &mut length)
            .map_err(|_| INVALID)?
            != 4
        {
            return Err(INVALID.into());
        }
        let n = u32::from_be_bytes(length) as usize;
        if n == 0 || n > max {
            return Err(INVALID.into());
        }
        let mut out = vec![0; n];
        for bytes in out.chunks_mut(CHUNK) {
            if !valid() || Instant::now() > self.deadline {
                return Err(io::ErrorKind::Interrupted.into());
            }
            let msg = packet(&mut self.io, bytes.len() + 16)?;
            if self.cipher.read_message(&msg, bytes).map_err(|_| INVALID)? != bytes.len() {
                return Err(INVALID.into());
            }
        }
        Ok(out)
    }
}

#[cfg(not(any(target_os = "android", target_os = "ios")))]
pub(super) fn serve(
    io: TcpStream,
    key: &PublicKey,
    live: impl Fn() -> bool,
    respond: impl FnOnce(PublicKey, Query) -> Page,
) -> io::Result<()> {
    let mut channel = Channel::connect(io, key, None)?;
    let peer = channel
        .cipher
        .get_remote_static()
        .ok_or(INVALID)?
        .try_into()
        .map_err(|_| INVALID)?;
    let request = channel.receive(MAX_RESPONSE, &live)?;
    let query: Query = serde_json::from_slice(&request)?;
    let result = if query.valid() && live() {
        respond(peer, query)
    } else {
        Page::Denied
    };
    channel.send(&serde_json::to_vec(&result)?, live)
}

pub(super) fn fetch(
    key: &PublicKey,
    peer: &PublicKey,
    routes: &[Route],
    query: &Query,
    abort: &AtomicBool,
) -> Result<Received> {
    fetch_via(
        key,
        peer,
        routes
            .iter()
            .map(|r| (r.network, SocketAddr::new(r.address, PORT))),
        query,
        abort,
    )
}

fn fetch_via(
    key: &PublicKey,
    peer: &PublicKey,
    routes: impl IntoIterator<Item = (Network, SocketAddr)>,
    query: &Query,
    abort: &AtomicBool,
) -> Result<Received> {
    let started = Instant::now();
    let live = || !abort.load(Ordering::Acquire) && started.elapsed() < Duration::from_secs(28);
    let data = serde_json::to_vec(query)?;
    for (network, addr) in routes {
        if !live() {
            return Err(Fault::expired());
        }
        let mut sent = false;
        let mut request = || -> io::Result<Page> {
            let socket = TcpStream::connect_timeout(&addr, Duration::from_millis(950))?;
            let mut channel = Channel::connect(socket, key, Some(peer))?;
            channel.send(&data, live)?;
            sent = true;
            Ok(serde_json::from_slice(
                &channel.receive(MAX_RESPONSE, live)?,
            )?)
        };
        if let Ok(page) = request() {
            page.validate(query)?;
            return Ok(Received {
                endpoint: addr.ip(),
                network,
                page,
            });
        }
        // Never replay a mutation if a reply went missing after dispatch.
        if sent
            && (query.write.is_some()
                || query
                    .harness
                    .as_ref()
                    .is_some_and(harness::Request::changes_state))
        {
            return Err(Fault::new(
                "PeerUnconfirmed",
                "Check the target before retrying.",
            ));
        }
    }
    Err(Fault::new(
        "PeerOffline",
        "No authenticated LAN or VPN connection.",
    ))
}

#[cfg(all(test, not(any(target_os = "ios", target_os = "android"))))]
mod tests {
    use super::*;
    use std::net::TcpListener;

    #[test]
    fn lost_write_acknowledgement_never_retries_another_route() {
        let pc = Identity::new().unwrap();
        let phone = Identity::new().unwrap();
        let listener = TcpListener::bind("127.0.0.1:0").unwrap();
        let address = listener.local_addr().unwrap();
        let public = pc.public;
        let accept = std::thread::spawn(move || {
            let (io, _) = listener.accept().unwrap();
            let committed = std::cell::Cell::new(false);
            let response = serve(
                io,
                &pc.private,
                || !committed.get(),
                |_, q| {
                    assert!(matches!(q.write, Some(WriteRequest::CreateFolder)));
                    committed.set(true);
                    Page::Written { offset: 0 }
                },
            );
            assert!(committed.get() && response.is_err());
        });
        let routes = std::iter::once((Network::Lan, address))
            .chain(std::iter::from_fn(|| panic!("write was replayed")));
        let query = Query {
            share: Some(Uuid::new_v4()),
            parts: vec!["new".into()],
            write: Some(WriteRequest::CreateFolder),
            ..Query::default()
        };
        let result = fetch_via(
            &phone.private,
            &public,
            routes,
            &query,
            &AtomicBool::new(false),
        );
        assert_eq!(result.err().unwrap().kind, "PeerUnconfirmed");
        accept.join().unwrap();
    }

    #[test]
    fn authenticated_transfer_with_fallback_and_wrong_keys() {
        let pc = Identity::new().unwrap();
        let phone = Identity::new().unwrap();
        let another = Identity::new().unwrap();
        let socket = TcpListener::bind("127.0.0.1:0").unwrap();
        let address = socket.local_addr().unwrap();
        let offline = TcpListener::bind("127.0.0.1:0")
            .unwrap()
            .local_addr()
            .unwrap();
        let host_key = pc.public;
        let only = phone.public;
        let accept = std::thread::spawn(move || {
            for index in 0..4 {
                let (io, _) = socket.accept().unwrap();
                let response = serve(
                    io,
                    &pc.private,
                    || true,
                    |peer, _| {
                        if peer != only {
                            return Page::Denied;
                        }
                        Page::File {
                            data: {
                                use base64::Engine;
                                base64::engine::general_purpose::STANDARD.encode(vec![42u8; BLOCK])
                            },
                            size: BLOCK as u64,
                            version: "1".into(),
                        }
                    },
                );
                assert_eq!(response.is_ok(), index != 2);
            }
        });
        let query = Query {
            share: Some(Uuid::new_v4()),
            parts: vec!["file.txt".into()],
            ..Query::default()
        };
        let call = |client: &Identity, key: &PublicKey, q: &Query| {
            fetch_via(
                &client.private,
                key,
                [(Network::Lan, offline), (Network::Vpn, address)],
                q,
                &AtomicBool::new(false),
            )
        };
        let received = call(&phone, &host_key, &query).unwrap();
        assert_eq!(received.network, Network::Vpn);
        assert!(matches!(received.page,Page::File { size,.. } if size == BLOCK as u64));
        assert_eq!(
            call(&another, &host_key, &query).err().unwrap().kind,
            "Denied"
        );
        assert_eq!(
            call(&phone, &another.public, &query).err().unwrap().kind,
            "PeerOffline"
        );
        let traversal = Query {
            parts: vec!["..".into()],
            ..query
        };
        assert_eq!(
            call(&phone, &host_key, &traversal).err().unwrap().kind,
            "Denied"
        );
        accept.join().unwrap();
    }
}
