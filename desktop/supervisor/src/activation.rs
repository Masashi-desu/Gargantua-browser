//! The OS can launch a second copy when a link is clicked. This is a separate,
//! one-purpose channel, never a way to send arbitrary commands to Core.
use crate::process::Event;
use gargantua_bridge::transport::{read_frame, write_frame};
use gargantua_contracts::MAX_URL;
use gargantua_domain::web_url;
use interprocess::local_socket::{GenericNamespaced, ListenerOptions, Stream, prelude::*};
use serde::{Deserialize, Serialize};
use std::{
    fs,
    io::{self, Read, Write},
    path::{Path, PathBuf},
    sync::mpsc::{SyncSender, sync_channel},
    thread,
    time::{Duration, Instant},
};
use uuid::Uuid;

const TIMEOUT: Duration = Duration::from_secs(4);
const TICKET: &str = "Activation-v1.json";

#[derive(Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
struct Endpoint {
    instance: Uuid,
    token: Uuid,
    pid: u32,
}
impl Endpoint {
    fn name(&self) -> String {
        format!("gargantua-{}.sock", self.instance)
    }
}
#[derive(Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
struct Activation {
    token: Uuid,
    request: Open,
}

#[derive(Serialize, Deserialize, Default)]
#[serde(deny_unknown_fields)]
pub struct Open {
    pub profile: Option<Uuid>,
    pub url: Option<String>,
}
pub struct Registration(PathBuf);
impl Drop for Registration {
    fn drop(&mut self) {
        // Released while this process still holds the data directory lease.
        let _ = fs::remove_file(&self.0);
    }
}

// Named pipes do not support socket read timeouts on Windows. Apply one
// deadline to the whole frame on both platforms, including short reads.
struct Timed {
    stream: Stream,
    until: Instant,
}
impl Timed {
    fn new(stream: Stream) -> io::Result<Self> {
        stream.set_nonblocking(true)?;
        Ok(Self {
            stream,
            until: Instant::now() + TIMEOUT,
        })
    }
    fn poll(&mut self, mut f: impl FnMut(&mut Stream) -> io::Result<usize>) -> io::Result<usize> {
        while Instant::now() < self.until {
            match f(&mut self.stream) {
                Err(e) if e.kind() == io::ErrorKind::WouldBlock => (),
                // PIPE_NOWAIT can report ERROR_NO_DATA before the peer replies.
                // Rust maps it to BrokenPipe, which interprocess turns into
                // Ok(0) on read. Only the frame deadline distinguishes a
                // stalled/disconnected pipe from one still waiting for data.
                #[cfg(windows)]
                Ok(0) => (),
                #[cfg(windows)]
                Err(e) if e.raw_os_error() == Some(232) => (),
                other => return other,
            }
            thread::sleep(Duration::from_millis(5));
        }
        Err(io::ErrorKind::TimedOut.into())
    }
}
impl Read for Timed {
    fn read(&mut self, buf: &mut [u8]) -> io::Result<usize> {
        if buf.is_empty() {
            return Ok(0);
        }
        self.poll(|s| s.read(buf))
    }
}
impl Write for Timed {
    fn write(&mut self, buf: &[u8]) -> io::Result<usize> {
        if buf.is_empty() {
            return Ok(0);
        }
        self.poll(|s| s.write(buf))
    }
    // Direct writes. Flushing a Windows named pipe waits for the peer.
    fn flush(&mut self) -> io::Result<()> {
        Ok(())
    }
}
fn receive(stream: Stream, token: Uuid, events: &SyncSender<Event>) -> io::Result<()> {
    let mut socket = Timed::new(stream)?;
    let frame = read_frame(&mut socket, 2 * MAX_URL + 256)?.ok_or(io::ErrorKind::UnexpectedEof)?;
    let request: Activation = serde_json::from_slice(&frame)?;
    if request.token != token
        || request
            .request
            .url
            .as_deref()
            .is_some_and(|url| web_url(url).is_err())
    {
        return Err(io::ErrorKind::PermissionDenied.into());
    }
    let (send, ack) = sync_channel(1);
    events
        .try_send(Event::Activate(request.request, send))
        .map_err(|_| io::ErrorKind::WouldBlock)?;
    let accepted = ack.recv_timeout(TIMEOUT).unwrap_or(false);
    socket.write_all(&[u8::from(accepted)])
}

pub fn listen(home: &Path, events: SyncSender<Event>) -> io::Result<Registration> {
    let endpoint = Endpoint {
        instance: Uuid::new_v4(),
        token: Uuid::new_v4(),
        pid: std::process::id(),
    };
    let name = endpoint.name();
    let listener = ListenerOptions::new()
        .name(name.as_str().to_ns_name::<GenericNamespaced>()?)
        .create_sync()?;
    let path = home.join(TICKET);
    if path.is_symlink() {
        return Err(io::ErrorKind::PermissionDenied.into());
    }
    // Publish only once the endpoint exists. No URL is ever written here.
    let mut tmp = tempfile::NamedTempFile::new_in(home)?;
    serde_json::to_writer(&mut tmp, &endpoint)?;
    tmp.persist(&path)?;
    let registration = Registration(path);
    thread::Builder::new()
        .name("external-url".into())
        .spawn(move || {
            for incoming in listener.incoming() {
                match incoming {
                    Ok(stream) => {
                        let _ = receive(stream, endpoint.token, &events);
                    }
                    Err(e) if e.kind() == io::ErrorKind::Interrupted => continue,
                    Err(_) => break,
                }
            }
        })?;
    Ok(registration)
}

fn connect(path: &Path) -> io::Result<(Timed, Uuid)> {
    if path.is_symlink() {
        return Err(io::ErrorKind::PermissionDenied.into());
    }
    let endpoint: Endpoint = serde_json::from_reader(fs::File::open(path)?.take(1024))?;
    let name = endpoint.name();
    let stream = Stream::connect(name.as_str().to_ns_name::<GenericNamespaced>()?)?;
    let peer = stream
        .peer_creds()?
        .pid()
        .and_then(|id| u32::try_from(id).ok());
    if peer != Some(endpoint.pid) {
        return Err(io::ErrorKind::PermissionDenied.into());
    }
    Ok((Timed::new(stream)?, endpoint.token))
}

pub fn forward(home: &Path, request: Open) -> io::Result<()> {
    let path = home.join(TICKET);
    // The owner may still be launching. Retry only before sending any data.
    let deadline = Instant::now() + TIMEOUT;
    let (mut socket, token) = loop {
        match connect(&path) {
            Ok(connected) => break connected,
            Err(e) if Instant::now() >= deadline || e.kind() == io::ErrorKind::PermissionDenied => {
                return Err(e);
            }
            Err(_) => thread::sleep(Duration::from_millis(30)),
        }
    };
    write_frame(
        &mut socket,
        &serde_json::to_vec(&Activation { token, request })?,
    )?;
    let mut ack = [0u8];
    socket.read_exact(&mut ack)?;
    if ack == [1] {
        Ok(())
    } else {
        Err(io::Error::other("The browser rejected the request."))
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn waits_for_delayed_request_and_acknowledgement() -> io::Result<()> {
        let name = format!("gargantua-test-{}.sock", Uuid::new_v4());
        let name = name.as_str().to_ns_name::<GenericNamespaced>()?;
        let listener = ListenerOptions::new().name(name.clone()).create_sync()?;
        let token = Uuid::new_v4();
        let (events, rx) = sync_channel(1);
        let server = thread::spawn(move || receive(listener.accept()?, token, &events));
        let mut client = Timed::new(Stream::connect(name)?)?;
        let url = "https://example.org/activation";
        let payload = serde_json::to_vec(&Activation {
            token,
            request: Open {
                profile: None,
                url: Some(url.into()),
            },
        })?;
        thread::sleep(Duration::from_millis(50));
        write_frame(&mut client, &payload)?;
        let Event::Activate(open, reply) = rx.recv_timeout(TIMEOUT).unwrap() else {
            panic!("Expected a single activation request");
        };
        assert_eq!(open.url.as_deref(), Some(url));
        let responder = thread::spawn(move || {
            thread::sleep(Duration::from_millis(50));
            reply.send(true).unwrap();
        });
        let mut ack = [0];
        client.read_exact(&mut ack)?;
        assert_eq!(ack, [1]);
        responder.join().unwrap();
        server.join().unwrap()
    }
}
