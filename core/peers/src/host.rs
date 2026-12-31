mod folder;

use super::*;
use folder::{Root, Uploads};
use std::{
    cell::OnceCell,
    net::TcpListener,
    path::Path,
    sync::{Mutex, RwLock},
    thread::{self, JoinHandle},
};
use zeroize::Zeroizing;

type Roots = BTreeMap<Uuid, Arc<Root>>;

fn interfaces() -> Vec<Route> {
    let mut routes = Vec::new();
    for nic in if_addrs::get_if_addrs().unwrap_or_default() {
        let address = nic.ip();
        let name = nic.name.to_ascii_lowercase();
        let vpn = nic.is_p2p()
            || [
                "utun",
                "tun",
                "tap",
                "wg",
                "tailscale",
                "wireguard",
                "zerotier",
                "zt",
            ]
            .iter()
            .any(|prefix| name.starts_with(prefix))
            || matches!(address, IpAddr::V4(ip) if Route::carrier(ip.octets()))
            || matches!(address, IpAddr::V6(ip) if ip.segments()[..3] == [0xfd7a,0x115c,0xa1e0]);
        let route = Route {
            address,
            network: if vpn { Network::Vpn } else { Network::Lan },
        };
        if route.permitted() && !routes.iter().any(|r: &Route| r.address == address) {
            routes.push(route);
        }
    }
    routes.sort_by_key(|r| (r.network == Network::Vpn, r.address.is_ipv6(), r.address));
    prioritize(routes)
}

// Preserve a VPN candidate even on hosts with many virtual LAN adapters.
fn prioritize(mut routes: Vec<Route>) -> Vec<Route> {
    if let Some(first_vpn) = routes.iter().position(|r| r.network == Network::Vpn)
        && first_vpn >= ROUTES
    {
        routes.swap(first_vpn, ROUTES - 1);
    }
    routes.truncate(ROUTES);
    routes
}

fn respond(roots: &Roots, peer: PublicKey, q: Query) -> Page {
    if let Some(id) = q.share {
        return match roots.get(&id) {
            Some(root) if root.peer == peer => root.read(&q),
            _ => Page::Denied,
        };
    }
    let entries: Vec<_> = roots
        .iter()
        .filter(|(_, root)| root.peer == peer)
        .map(|(id, root)| Entry {
            name: root.name.clone(),
            share: Some(*id),
            version: None,
            writable: root.permission != Permission::Read,
            size: 0,
            directory: true,
        })
        .collect();
    if entries.is_empty() {
        return Page::Denied;
    }
    Page::Directory {
        entries,
        more: false,
        version: "1".into(),
    }
}

// Each read uses a snapshot. Before releasing another encrypted record,
// check that its precise grants are still present in the live map.
struct Access {
    roots: RwLock<Arc<Roots>>,
    harness: harness::Hub,
    uploads: Mutex<Uploads>,
    live: AtomicBool,
}
impl Access {
    fn harness(
        self: &Arc<Self>,
        peer: PublicKey,
        request: harness::Request,
        used: &OnceCell<Vec<Uuid>>,
    ) -> Page {
        let Ok(roots) = self.roots.read() else {
            return Page::Denied;
        };
        let Some(id) = roots.iter().find_map(|(id, r)| {
            (r.peer == peer && r.home && r.permission == Permission::Trusted(*id)).then_some(*id)
        }) else {
            return Page::Denied;
        };
        let _ = used.set(vec![id]);
        drop(roots);
        // No grant/tree lock is held across IPC. The adapter checks this
        // exact generation on dispatch, approval and while a turn is running.
        let access = Arc::downgrade(self);
        let lease = harness::Lease::remote(id, move || {
            access.upgrade().is_some_and(|access| {
                access.live.load(Ordering::Acquire)
                    && access.roots.read().is_ok_and(|roots| {
                        roots.get(&id).is_some_and(|root| {
                            root.peer == peer && root.permission == Permission::Trusted(id)
                        })
                    })
            })
        });
        let mutation = request.changes_state();
        let reply = match self.harness.submit(request, lease) {
            Ok(rx) => rx.recv_timeout(Duration::from_secs(7)).unwrap_or_else(|_| {
                harness::Reply::error(if mutation {
                    harness::Issue::Unconfirmed
                } else {
                    harness::Issue::Unavailable
                })
            }),
            Err(e) => harness::Reply::error(e),
        };
        Page::Harness {
            reply: Box::new(reply),
        }
    }
    fn serve(self: &Arc<Self>, stream: std::net::TcpStream, key: &PublicKey) {
        let used = OnceCell::<Vec<Uuid>>::new();
        let live = || {
            self.live.load(Ordering::Acquire)
                && used.get().is_none_or(|ids| {
                    self.roots
                        .read()
                        .is_ok_and(|current| ids.iter().all(|id| current.contains_key(id)))
                })
        };
        let _ = wire::serve(stream, key, live, |peer, q| {
            if let Some(request) = q.harness {
                return self.harness(peer, request, &used);
            }
            if let Some(write) = &q.write {
                let _ = used.set(
                    q.share
                        .into_iter()
                        .chain(write.destination().map(|d| d.share))
                        .collect(),
                );
                // Check membership after taking the write lock. Revocation
                // waits for at most one block and discards the staging file.
                let Ok(mut uploads) = self.uploads.lock() else {
                    return Page::Unavailable;
                };
                let Ok(roots) = self.roots.read() else {
                    return Page::Denied;
                };
                if !self.live.load(Ordering::Acquire) {
                    return Page::Denied;
                }
                return uploads.handle(&roots, peer, &q);
            }
            let Ok(view) = self.roots.read().map(|r| r.clone()) else {
                return Page::Denied;
            };
            let ids = view
                .iter()
                .filter(|(id, r)| r.peer == peer && q.share.is_none_or(|s| s == **id))
                .map(|(&id, _)| id)
                .collect();
            let _ = used.set(ids);
            respond(&view, peer, q)
        });
    }
}

struct Worker {
    routes: Vec<Route>,
    access: Arc<Access>,
    thread: Option<JoinHandle<()>>,
}

impl Drop for Worker {
    fn drop(&mut self) {
        // Stop accepting immediately. In-flight channels check this flag
        // before each record and cannot send a new page after revocation.
        self.access.live.store(false, Ordering::Release);
        if let Ok(mut uploads) = self.access.uploads.lock() {
            *uploads = Uploads::default();
        }
        if let Some(handle) = self.thread.take() {
            let _ = handle.join();
        }
    }
}

impl Worker {
    fn launch(
        roots: Roots,
        identity: &Identity,
        routes: &[Route],
        harness: harness::Hub,
    ) -> Option<Self> {
        let mut bound = Vec::new();
        let mut sockets = Vec::new();
        for &route in routes {
            if !route.permitted() {
                continue;
            }
            if let Ok(socket) = TcpListener::bind((route.address, PORT))
                && socket.set_nonblocking(true).is_ok()
            {
                sockets.push(socket);
                bound.push(route);
            }
        }
        if sockets.is_empty() {
            return None;
        }
        let access = Arc::new(Access {
            roots: RwLock::new(Arc::new(roots)),
            harness,
            uploads: Mutex::new(Uploads::default()),
            live: AtomicBool::new(true),
        });
        let key = Arc::new(Zeroizing::new(identity.private));
        let active_access = access.clone();
        let thread = thread::Builder::new()
            .name("folder-listener".into())
            .spawn(move || {
                let mut active: Vec<JoinHandle<()>> = Vec::new();
                let mut swept = Instant::now();
                while active_access.live.load(Ordering::Acquire) {
                    if swept.elapsed() >= Duration::from_secs(5)
                        && let Ok(mut uploads) = active_access.uploads.try_lock()
                    {
                        uploads.expire();
                        swept = Instant::now();
                    }
                    active.retain(|h| !h.is_finished());
                    for listener in &sockets {
                        if active.len() >= 8 {
                            break;
                        }
                        let Ok((stream, source)) = listener.accept() else {
                            continue;
                        };
                        if !(Route {
                            address: source.ip(),
                            network: Network::Lan,
                        })
                        .permitted()
                        {
                            continue;
                        }
                        let (key, active_access) = (key.clone(), active_access.clone());
                        if let Ok(handle) = thread::Builder::new()
                            .name("folder-reader".into())
                            .spawn(move || active_access.serve(stream, &key))
                        {
                            active.push(handle);
                        }
                    }
                    thread::sleep(Duration::from_millis(20));
                }
            })
            .ok()?;
        Some(Self {
            routes: bound,
            access,
            thread: Some(thread),
        })
    }
}

#[derive(Default)]
pub(super) struct Server {
    pub(super) harness: harness::Hub,
    roots: Roots,
    worker: Option<Worker>,
}

impl Server {
    pub fn routes(&self) -> Vec<Route> {
        self.worker
            .as_ref()
            .map(|w| w.routes.clone())
            .unwrap_or_default()
    }

    pub fn grants(&self) -> Vec<Grant> {
        self.roots
            .iter()
            .map(|(&id, root)| Grant {
                id,
                peer: fingerprint(&root.peer),
                name: root.name.clone(),
                home: root.home,
                writable: root.permission != Permission::Read,
                trusted: matches!(root.permission, Permission::Trusted(_)),
            })
            .collect()
    }

    pub fn grant(
        &mut self,
        identity: &Identity,
        peer: PublicKey,
        path: Option<&Path>,
        permission: Permission,
    ) -> Result<()> {
        let trusted = matches!(permission, Permission::Trusted(_));
        if peer == identity.public || (trusted && path.is_some()) {
            return Err(Fault::denied());
        }
        let mut root = Root::new(peer, path)?;
        root.permission = permission;
        if let Some((&id, existing)) = self.roots.iter().find(|(_, r)| r.same(&root)) {
            if existing.permission == permission {
                return Ok(());
            }
            if matches!(existing.permission, Permission::Trusted(_)) {
                return Err(Fault::denied());
            }
            // A permission change invalidates previous URLs and pending writes.
            self.roots.remove(&id);
        }
        if self.roots.len() >= PAGE {
            return Err(Fault::denied());
        }
        // Duplicate leaf names are common on different volumes. Disambiguate
        // without disclosing the parent path to the phone.
        let original = root.name.clone();
        let mut suffix = 2;
        while self
            .roots
            .values()
            .any(|r| r.peer == peer && r.name == root.name)
        {
            root.name = format!("{original} ({suffix})");
            suffix += 1;
        }
        let id = match permission {
            Permission::Trusted(id) => id,
            _ => Uuid::new_v4(),
        };
        self.roots.insert(id, Arc::new(root));
        self.update(identity, &interfaces());
        if self.worker.is_none() && !trusted {
            self.roots.remove(&id);
            return Err(Fault::new(
                "PeerBind",
                "No available private LAN or VPN address.",
            ));
        }
        Ok(())
    }

    fn update(&mut self, identity: &Identity, routes: &[Route]) {
        if !self.roots.is_empty()
            && let Some(worker) = &self.worker
            && worker.routes == routes
            && let Ok(mut uploads) = worker.access.uploads.lock()
            && let Ok(mut map) = worker.access.roots.write()
        {
            uploads.retain(&self.roots);
            *map = Arc::new(self.roots.clone());
            return;
        }
        self.worker = None;
        if !self.roots.is_empty() {
            self.worker =
                Worker::launch(self.roots.clone(), identity, routes, self.harness.clone());
        }
    }

    pub fn revoke(&mut self, identity: &Identity, id: Uuid) {
        if self.roots.remove(&id).is_some() {
            self.update(identity, &interfaces());
        }
    }

    pub fn forget(&mut self, identity: &Identity, peer: PublicKey) {
        self.roots.retain(|_, r| r.peer != peer);
        self.update(identity, &interfaces());
    }

    pub fn refresh(&mut self, identity: &Identity, valid: &[PublicKey]) {
        if self.roots.is_empty() {
            return;
        }
        let before = self.roots.len();
        self.roots.retain(|_, r| valid.contains(&r.peer));
        let routes = interfaces();
        if self.roots.len() != before || routes != self.routes() {
            self.update(identity, &routes);
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use base64::{Engine, engine::general_purpose::STANDARD};
    use std::fs;

    pub(super) fn temporary() -> tempfile::TempDir {
        // Windows puts the system temp directory in AppData, which cannot be shared.
        let mut temp = tempfile::Builder::new();
        temp.prefix("GargantuaPeer");
        #[cfg(windows)]
        return temp.tempdir_in(std::env::current_dir().unwrap()).unwrap();
        #[cfg(not(windows))]
        temp.tempdir().unwrap()
    }

    #[test]
    fn explicit_folder_is_read_only_scoped_and_cannot_be_replaced() {
        let temp = temporary();
        let path = temp.path().join("share");
        let sub = path.join("資料");
        fs::create_dir_all(&sub).unwrap();
        fs::write(sub.join("file.txt"), "こんにちは").unwrap();
        fs::write(path.join(".env"), "private").unwrap();
        fs::write(path.join("id_rsa"), "private").unwrap();
        fs::write(path.join("ssl.PEM"), "private").unwrap();
        fs::create_dir(path.join("Library")).unwrap();
        let outside = temp.path().join("outside");
        fs::write(&outside, "private").unwrap();
        fs::hard_link(&outside, path.join("linked")).unwrap();
        #[cfg(unix)]
        {
            std::os::unix::fs::symlink(&outside, path.join("alias")).unwrap();
            std::os::unix::fs::symlink(temp.path(), path.join("back")).unwrap();
        }
        let peer = [1; 32];
        let root = Root::new(peer, Some(&path)).unwrap();
        let id = Uuid::new_v4();
        let mut roots = Roots::from([(id, Arc::new(root))]);
        let request = |parts: &[&str]| Query {
            share: Some(id),
            parts: parts.iter().map(|s| s.to_string()).collect(),
            ..Query::default()
        };
        let Page::Directory { entries, .. } = respond(&roots, peer, Query::default()) else {
            panic!()
        };
        assert_eq!(entries[0].share, Some(id));
        assert!(matches!(
            respond(&roots, [2; 32], request(&[])),
            Page::Denied
        ));
        let Page::Directory { entries, .. } = respond(&roots, peer, request(&[])) else {
            panic!()
        };
        assert_eq!(
            entries.iter().map(|e| e.name.as_str()).collect::<Vec<_>>(),
            ["資料"]
        );
        let Page::File { data, .. } = respond(&roots, peer, request(&["資料", "file.txt"]))
        else {
            panic!()
        };
        assert_eq!(STANDARD.decode(data).unwrap(), "こんにちは".as_bytes());
        for forbidden in [
            "..",
            ".",
            "alias",
            "back",
            "../outside",
            "Library",
            "linked",
            ".env",
            "id_rsa",
            "reverse\u{202e}txt",
            "ssl.PEM",
            "C:",
            "a\\b",
            "a\0b",
            "/",
        ] {
            assert!(matches!(
                respond(&roots, peer, request(&[forbidden])),
                Page::Denied | Page::Missing
            ));
        }
        fs::rename(&path, temp.path().join("renamed")).unwrap();
        fs::create_dir(&path).unwrap();
        assert!(matches!(respond(&roots, peer, request(&[])), Page::Missing));
        roots.clear();
        assert!(matches!(
            respond(&roots, peer, Query::default()),
            Page::Denied
        ));
    }

    #[test]
    fn virtual_interfaces_cannot_crowd_out_vpn() {
        let lan = Route {
            address: "192.168.1.3".parse().unwrap(),
            network: Network::Lan,
        };
        let vpn = Route {
            address: "100.64.0.2".parse().unwrap(),
            network: Network::Vpn,
        };
        let mut routes = vec![lan; ROUTES + 1];
        routes.push(vpn);
        let preferred = prioritize(routes);
        assert_eq!(preferred.len(), ROUTES);
        assert_eq!(preferred[0], lan);
        assert_eq!(preferred[ROUTES - 1], vpn);
    }

    #[test]
    fn home_requires_separate_action_and_regular_paths_are_checked() {
        let home = std::env::home_dir().unwrap();
        for path in [
            home.as_path(),
            home.parent().unwrap(),
            Path::new("/"),
            Path::new("Documents"),
        ] {
            assert!(Root::new([1; 32], Some(path)).is_err());
        }
        assert!(Server::default().routes().is_empty());
        for (address, expected) in [
            ("10.0.0.1", true),
            ("172.16.2.9", true),
            ("192.168.10.20", true),
            ("100.64.1.9", true),
            ("100.128.1.1", false),
            ("fd7a:115c:a1e0::1", true),
            ("0.0.0.0", false),
            ("::1", false),
            ("127.0.0.1", false),
            ("169.254.1.1", false),
            ("1.1.1.1", false),
        ] {
            assert_eq!(
                Route {
                    address: address.parse().unwrap(),
                    network: Network::Lan
                }
                .permitted(),
                expected
            );
        }
    }

    #[test]
    fn stable_pages_and_transfer_version() {
        let temp = temporary();
        for i in 0..=PAGE {
            fs::write(temp.path().join(format!("item{i:03}")), []).unwrap();
        }
        let root = Root::new([1; 32], Some(temp.path())).unwrap();
        let mut q = Query {
            share: Some(Uuid::new_v4()),
            ..Query::default()
        };
        let Page::Directory {
            entries,
            version,
            more: true,
        } = root.read(&q)
        else {
            panic!()
        };
        assert_eq!(entries.len(), PAGE);
        q.offset = PAGE as u64;
        q.version = Some(version);
        assert!(
            matches!(root.read(&q),Page::Directory { entries,more:false,.. } if entries.len()==1)
        );
        let file = temp.path().join("big");
        fs::write(&file, vec![7u8; BLOCK + 1]).unwrap();
        q.parts = vec!["big".into()];
        q.offset = 0;
        q.version = None;
        let Page::File { version, .. } = root.read(&q) else {
            panic!()
        };
        q.offset = BLOCK as u64;
        q.version = Some(version);
        assert!(matches!(root.read(&q),Page::File { data,.. } if data=="Bw=="));
        fs::write(&file, b"changed").unwrap();
        assert!(matches!(root.read(&q), Page::Changed));
    }
}

#[cfg(test)]
mod write_tests {
    mod operations;
    use super::*;
    use base64::{Engine, engine::general_purpose::STANDARD};
    use std::fs;

    const PHONE: PublicKey = [42; 32];

    struct Share {
        home: tempfile::TempDir,
        id: Uuid,
        roots: Roots,
        pending: Uploads,
    }

    impl Share {
        fn new(permission: Permission) -> Self {
            let home = super::tests::temporary();
            let path = home.path().join("Shared");
            fs::create_dir(&path).unwrap();
            let mut root = Root::new(PHONE, Some(&path)).unwrap();
            root.permission = permission;
            let id = Uuid::new_v4();
            Self {
                home,
                id,
                roots: Roots::from([(id, Arc::new(root))]),
                pending: Uploads::default(),
            }
        }
        fn path(&self) -> std::path::PathBuf {
            self.home.path().join("Shared")
        }
        fn query(&self, parts: &[&str]) -> Query {
            Query {
                share: Some(self.id),
                parts: parts.iter().map(|s| s.to_string()).collect(),
                ..Query::default()
            }
        }
        fn write(&mut self, q: &Query, write: WriteRequest) -> Page {
            self.pending.handle(
                &self.roots,
                PHONE,
                &Query {
                    write: Some(write),
                    ..q.clone()
                },
            )
        }
        fn version(&self, q: &Query) -> String {
            let Page::File { version, .. } = respond(&self.roots, PHONE, q.clone()) else {
                panic!()
            };
            version
        }
    }

    fn block(transfer: Uuid, bytes: &[u8], last: bool) -> WriteRequest {
        WriteRequest::Upload {
            transfer,
            data: STANDARD.encode(bytes),
            last,
        }
    }

    #[test]
    fn read_only_and_unauthorized_writes_leave_no_files() {
        let mut s = Share::new(Permission::Read);
        let mut q = s.query(&["文書"]);
        assert!(matches!(
            s.write(&q, WriteRequest::CreateFolder),
            Page::ReadOnly
        ));
        q.write = Some(block(Uuid::new_v4(), b"hello", true));
        assert!(matches!(
            s.pending.handle(&s.roots, PHONE, &q),
            Page::ReadOnly
        ));
        assert!(matches!(
            s.pending.handle(&s.roots, [12; 32], &q),
            Page::Denied
        ));
        assert_eq!(fs::read_dir(s.path()).unwrap().count(), 0);
    }

    #[test]
    fn create_replace_and_concurrent_writes_require_the_right_version() {
        let mut s = Share::new(Permission::ReadWrite);
        let id = Uuid::new_v4();
        let dir = s.query(&["資料"]);
        assert!(matches!(
            s.write(&dir, WriteRequest::CreateFolder),
            Page::Written { offset: 0 }
        ));
        assert!(matches!(
            s.write(&dir, WriteRequest::CreateFolder),
            Page::Exists
        ));
        let mut q = s.query(&["資料", "note.txt"]);
        let path = s.path().join("資料/note.txt");
        assert!(matches!(
            s.write(&q, block(id, b"", true)),
            Page::Written { offset: 0 }
        ));
        assert_eq!(fs::read(&path).unwrap(), b"");
        assert!(matches!(s.write(&q, block(id, b"new", true)), Page::Exists));
        q.version = Some(s.version(&q));
        assert!(matches!(
            s.write(&q, block(id, b"first", false)),
            Page::Written { offset: 5 }
        ));
        assert_eq!(fs::read(&path).unwrap(), b"");
        let other = Uuid::new_v4();
        assert!(matches!(
            s.write(&q, block(other, b"other", false)),
            Page::Written { offset: 5 }
        ));
        q.offset = 5;
        assert!(matches!(
            s.write(&q, block(id, b"!", true)),
            Page::Written { offset: 6 }
        ));
        assert!(matches!(
            s.write(&q, block(other, b"?", true)),
            Page::Changed
        ));
        assert_eq!(fs::read(&path).unwrap(), b"first!");
        assert_eq!(fs::read_dir(path.parent().unwrap()).unwrap().count(), 1);
    }

    #[test]
    fn cancelled_revoked_or_invalid_uploads_never_publish_partial_content() {
        let mut s = Share::new(Permission::ReadWrite);
        let id = Uuid::new_v4();
        let mut q = s.query(&["note"]);
        for mode in 0..4 {
            assert!(matches!(
                s.write(&q, block(id, b"a", false)),
                Page::Written { offset: 1 }
            ));
            assert!(!s.path().join("note").exists());
            match mode {
                0 => assert!(matches!(
                    s.write(&q, WriteRequest::Abort { transfer: id }),
                    Page::Written { offset: 0 }
                )),
                1 => {
                    q.offset = 2;
                    assert!(matches!(s.write(&q, block(id, b"b", true)), Page::Changed));
                    q.offset = 0;
                }
                2 => s.pending.retain(&Roots::new()),
                _ => s.pending = Uploads::default(),
            }
            assert_eq!(fs::read_dir(s.path()).unwrap().count(), 0);
        }
        assert!(matches!(
            s.write(&q, block(id, b"a", false)),
            Page::Written { offset: 1 }
        ));
        fs::write(s.path().join("note"), b"race").unwrap();
        q.offset = 1;
        assert!(matches!(s.write(&q, block(id, b"b", true)), Page::Exists));
        assert_eq!(fs::read(s.path().join("note")).unwrap(), b"race");
    }

    #[cfg(unix)]
    #[test]
    fn moving_the_destination_during_upload_does_not_redirect_writes() {
        let mut s = Share::new(Permission::ReadWrite);
        let id = Uuid::new_v4();
        let old = s.path().join("folder");
        let moved = s.home.path().join("moved");
        fs::create_dir(&old).unwrap();
        let mut q = s.query(&["folder", "report"]);
        assert!(matches!(
            s.write(&q, block(id, b"test", false)),
            Page::Written { offset: 4 }
        ));
        fs::rename(&old, &moved).unwrap();
        fs::create_dir(&old).unwrap();
        q.offset = 4;
        assert!(matches!(s.write(&q, block(id, b"!", true)), Page::Changed));
        for folder in [old, moved] {
            assert_eq!(fs::read_dir(folder).unwrap().count(), 0);
        }
    }

    #[cfg(unix)]
    #[test]
    fn replacing_a_file_respects_its_access_mode() {
        use std::os::unix::fs::PermissionsExt;
        let mut s = Share::new(Permission::ReadWrite);
        let file = s.path().join("report");
        fs::write(&file, b"before").unwrap();
        let mut q = s.query(&["report"]);
        fs::set_permissions(&file, fs::Permissions::from_mode(0o400)).unwrap();
        q.version = Some(s.version(&q));
        assert!(matches!(
            s.write(&q, block(Uuid::new_v4(), b"no", true)),
            Page::Denied
        ));
        assert_eq!(fs::read(&file).unwrap(), b"before");
        fs::set_permissions(&file, fs::Permissions::from_mode(0o640)).unwrap();
        q.version = Some(s.version(&q));
        assert!(matches!(
            s.write(&q, block(Uuid::new_v4(), b"yes", true)),
            Page::Written { offset: 3 }
        ));
        assert_eq!(
            fs::metadata(&file).unwrap().permissions().mode() & 0o777,
            0o640
        );
    }

    #[test]
    fn no_path_or_link_traversal_on_writes() {
        let mut s = Share::new(Permission::ReadWrite);
        let outside = s.home.path().join("private");
        fs::write(&outside, b"original").unwrap();
        fs::hard_link(&outside, s.path().join("file")).unwrap();
        #[cfg(unix)]
        std::os::unix::fs::symlink(s.home.path(), s.path().join("escape")).unwrap();
        for names in [
            vec!["..", "private"],
            vec!["escape", "private"],
            vec![".ssh", "x"],
            vec!["id_rsa"],
            vec!["name:stream"],
            vec!["file"],
        ] {
            let q = s.query(&names);
            assert!(!matches!(
                s.write(&q, block(Uuid::new_v4(), b"no", true)),
                Page::Written { .. }
            ));
            assert!(!matches!(
                s.write(
                    &Query {
                        version: Some("fake".into()),
                        ..q
                    },
                    block(Uuid::new_v4(), b"no", true)
                ),
                Page::Written { .. }
            ));
        }
        assert_eq!(fs::read(&outside).unwrap(), b"original");
    }
}
