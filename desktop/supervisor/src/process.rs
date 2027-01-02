use crate::{
    core::cef_version,
    storage::{StaticView, Storage},
};
use gargantua_bridge::transport::{read_frame, write_frame};
use gargantua_contracts::*;
use gargantua_runtime::now_ms;
use serde_json::{Value, json};
use std::{
    io,
    path::{Path, PathBuf},
    process::{Child, Command, ExitStatus, Stdio},
    sync::mpsc::{SyncSender, sync_channel},
    thread,
    time::{Duration, Instant},
};
use uuid::Uuid;

pub enum Event {
    Activate(crate::activation::Open, SyncSender<bool>),
    Request(Uuid, Uuid, Request),
    Disconnected(Uuid, Uuid),
    ProfileSelected(Option<Uuid>),
    DeletionConsent {
        owner: Uuid,
        instance: Uuid,
        target: Uuid,
        name: String,
        confirmed: bool,
    },
}

pub struct Host {
    process: Child,
    pub instance: Uuid,
    pub owner: Uuid,
    pub private: bool,
    pub ready: bool,
    pub delete_for: Option<Uuid>,
    pub closing: bool,
    pub restart_allowed: bool,
    expires: Option<Instant>,
    output: SyncSender<Vec<u8>>,
    home: PathBuf,
    storage: Storage,
}

impl Host {
    pub fn spawn(
        executable: &Path,
        home: &Path,
        profile: &Profile,
        events: SyncSender<Event>,
        restart_allowed: bool,
    ) -> io::Result<Self> {
        let owner = profile.id;
        let instance = Uuid::new_v4();
        let storage = Storage::open(home, owner, profile.is_ephemeral)?;
        let mut child = Command::new(executable)
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .stderr(Stdio::inherit())
            .env_remove("GARGANTUA_HOME")
            .spawn()?;
        let mut input = child.stdout.take().unwrap();
        let mut out = child.stdin.take().unwrap();
        let (output, rx) = sync_channel::<Vec<u8>>(16);
        let reader = events.clone();
        thread::spawn(move || {
            while let Ok(Some(frame)) = read_frame(&mut input, 256 * 1024) {
                let Ok(request) = serde_json::from_slice::<Request>(&frame) else {
                    break;
                };
                if reader
                    .send(Event::Request(owner, instance, request))
                    .is_err()
                {
                    return;
                }
            }
            let _ = reader.send(Event::Disconnected(owner, instance));
        });
        thread::spawn(move || {
            while let Ok(body) = rx.recv() {
                if write_frame(&mut out, &body).is_err() {
                    let _ = events.send(Event::Disconnected(owner, instance));
                    break;
                }
            }
        });
        Ok(Self {
            process: child,
            instance,
            owner,
            private: profile.is_ephemeral,
            ready: false,
            delete_for: None,
            closing: false,
            restart_allowed,
            home: home.to_owned(),
            storage,
            output,
            expires: Some(Instant::now() + Duration::from_secs(30)),
        })
    }
    pub fn hello(&mut self, request: &Request) -> Result<Value> {
        request.validate(now_ms())?;
        let params = &request.params;
        let nonce = serde_json::from_value::<Uuid>(params["nonce"].clone())?;
        if self.ready
            || self.closing
            || request.method != "system.hello"
            || nonce.is_nil()
            || params["cefVersion"] != cef_version()
            || params["minVersion"]
                .as_u64()
                .is_none_or(|v| v > VERSION.into())
            || params["maxVersion"]
                .as_u64()
                .is_none_or(|v| v < VERSION.into())
            || params["apiVersion"] != 15800
        {
            return Err(Fault::new("Incompatible", "Unsupported desktop host."));
        }
        self.ready = true;
        self.expires = None;
        Ok(
            json!({"nonce":nonce,"connectionId":self.instance,"version":VERSION,
            "engineId":CHROMIUM,"profileId":self.owner,"isEphemeral":self.private,
            "home":self.home,"root":self.storage.path,"maxFrameBytes":MAX_FRAME}),
        )
    }
    pub fn view_cache(&mut self, view: StaticView) -> Result<Value> {
        self.storage
            .view_cache(self.owner, view)
            .map(|path| json!(path))
            .map_err(|_| Fault::unavailable())
    }
    pub fn send(&mut self, value: Value) {
        let bytes = value.to_string().into_bytes();
        if bytes.len() > MAX_FRAME || self.output.try_send(bytes).is_err() {
            self.disconnected();
        }
    }
    pub fn notify(&mut self, method: &str, args: Value) {
        if self.ready && !self.closing {
            self.send(json!({"jsonrpc":"2.0","method":method,"params":args}));
        }
    }
    pub fn closing(&mut self, delete_for: Option<Uuid>) {
        self.delete_for = delete_for;
        self.closing = true;
        self.expires = Some(Instant::now() + Duration::from_secs(20));
    }
    pub fn disconnected(&mut self) {
        if !self.closing {
            self.expires = Some(Instant::now() + Duration::from_secs(6));
        }
    }
    pub fn exited(&mut self) -> io::Result<Option<ExitStatus>> {
        if let Some(status) = self.process.try_wait()? {
            return Ok(Some(status));
        }
        if self.expires.is_some_and(|end| Instant::now() > end) {
            self.process.kill()?;
            return self.process.wait().map(Some);
        }
        Ok(None)
    }
}
impl Drop for Host {
    fn drop(&mut self) {
        if let Ok(None) = self.process.try_wait() {
            let _ = self.process.kill();
            let _ = self.process.wait();
        }
    }
}
