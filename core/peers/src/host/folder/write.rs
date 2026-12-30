//! Uploads live in a private, create-new file relative to the destination
//! directory. Nothing opens the destination for truncation. The commit point
//! is a no-clobber link (new file) or a version-checked atomic rename.
use super::operation::Operation;
use super::*;
use std::io::Write;

pub(super) const FREE_RESERVE: u64 = 64 * 1024 * 1024;
const IDLE: Duration = Duration::from_secs(120);
const PENDING: usize = 8;

type Key = (Uuid, Uuid); // grant and transfer
#[derive(Default)]
pub(in crate::host) struct Uploads {
    uploads: BTreeMap<Key, Pending>,
    operations: BTreeMap<Key, Operation>,
}

struct Pending {
    parent: Dir,
    stage: String,
    file: File,
    parts: Vec<String>,
    expected: Option<String>,
    count: u64,
    touched: Instant,
}

impl Drop for Pending {
    fn drop(&mut self) {
        if !self.stage.is_empty() {
            let _ = self.parent.remove_file(&self.stage);
        }
    }
}

pub(super) fn io_page(error: io::Error) -> Page {
    match error.kind() {
        io::ErrorKind::AlreadyExists => Page::Exists,
        io::ErrorKind::NotFound => Page::Missing,
        io::ErrorKind::StorageFull => Page::LowSpace,
        io::ErrorKind::PermissionDenied => Page::Denied,
        _ => Page::Unavailable,
    }
}

pub(super) fn file_id(meta: &Metadata) -> (u64, u64) {
    (meta.dev(), meta.ino())
}

impl Root {
    pub(super) fn parent(&self, parts: &[String]) -> ReadResult<(Dir, PathBuf)> {
        let mut dir = self.anchor()?;
        let mut path = self.path.clone();
        for component in parts {
            path.push(component);
            let meta = dir.symlink_metadata(component).map_err(io_page)?;
            if !visible(&meta) || !meta.is_dir() || hidden(&path) {
                return Err(Page::Denied);
            }
            dir = dir.open_dir_nofollow(component).map_err(io_page)?;
            if !accessible(&dir.dir_metadata().map_err(io_page)?, self.device) {
                return Err(Page::Denied);
            }
        }
        Ok((dir, path))
    }

    fn verify_target(
        &self,
        dir: &Dir,
        path: &Path,
        name: &str,
        expected: Option<&str>,
    ) -> ReadResult<Option<Metadata>> {
        let initial = match dir.symlink_metadata(name) {
            Err(e) if e.kind() == io::ErrorKind::NotFound => {
                return if expected.is_none() {
                    Ok(None)
                } else {
                    Err(Page::Changed)
                };
            }
            Err(e) => return Err(io_page(e)),
            Ok(meta) => meta,
        };
        if !visible(&initial) || hidden(&path.join(name)) {
            return Err(Page::Denied);
        }
        let Some(stamp) = expected else {
            return Err(Page::Exists);
        };
        if !initial.is_file() || initial.permissions().readonly() {
            return Err(Page::Denied);
        }
        // Require OS write permission on the original as well as the directory.
        let mut options = OpenOptions::new();
        options.write(true).follow(FollowSymlinks::No);
        #[cfg(unix)]
        cap_fs_ext::OpenOptionsExt::custom_flags(&mut options, libc::O_NONBLOCK | libc::O_NOCTTY);
        let meta = dir
            .open_with(name, &options)
            .and_then(|f| f.metadata())
            .map_err(io_page)?;
        if !meta.is_file() || !accessible(&meta, self.device) {
            return Err(Page::Denied);
        }
        if version(&meta)? != stamp {
            return Err(Page::Changed);
        }
        Ok(Some(meta))
    }
}

impl Pending {
    fn create(root: &Root, q: &Query, name: &str, parents: &[String]) -> ReadResult<Self> {
        let (parent, path) = root.parent(parents)?;
        root.verify_target(&parent, &path, name, q.version.as_deref())?;
        let stage = format!(".gargantua-{}.part", Uuid::new_v4());
        let mut options = OpenOptions::new();
        options
            .write(true)
            .create_new(true)
            .follow(FollowSymlinks::No);
        #[cfg(unix)]
        cap_fs_ext::OpenOptionsExt::mode(&mut options, 0o600);
        let file = parent.open_with(&stage, &options).map_err(io_page)?;
        Ok(Self {
            parent,
            stage,
            file,
            parts: q.parts.clone(),
            expected: q.version.clone(),
            count: 0,
            touched: Instant::now(),
        })
    }

    fn commit(&mut self, root: &Root, name: &str, parents: &[String]) -> ReadResult<()> {
        self.file.sync_all().map_err(io_page)?;
        let (dir, path) = root.parent(parents)?;
        // A moved parent or substituted staging file cannot redirect publication.
        if file_id(&dir.dir_metadata().map_err(io_page)?)
            != file_id(&self.parent.dir_metadata().map_err(io_page)?)
        {
            return Err(Page::Changed);
        }
        let stage = regular(&dir, &self.stage)
            .and_then(|f| f.metadata())
            .map_err(io_page)?;
        if file_id(&stage) != file_id(&self.file.metadata().map_err(io_page)?)
            || !accessible(&stage, root.device)
            || stage.len() != self.count
        {
            return Err(Page::Changed);
        }
        if let Some(original) = root.verify_target(&dir, &path, name, self.expected.as_deref())? {
            // Never transfer set-ID bits to content supplied by another device.
            #[cfg(unix)]
            let permissions = {
                use cap_std::fs::{Permissions, PermissionsExt};
                Permissions::from_mode(original.permissions().mode() & 0o777)
            };
            #[cfg(not(unix))]
            let permissions = original.permissions();
            self.file.set_permissions(permissions).map_err(io_page)?;
            dir.rename(&self.stage, &dir, name).map_err(io_page)?;
            self.stage.clear();
        } else {
            // hard_link cannot silently replace another writer's new file.
            dir.hard_link(&self.stage, &dir, name).map_err(io_page)?;
        }
        Ok(())
    }
}

impl Uploads {
    pub(in crate::host) fn expire(&mut self) {
        self.uploads.retain(|_, file| file.touched.elapsed() < IDLE);
        self.operations.retain(|_, op| op.touched.elapsed() < IDLE);
    }

    pub(in crate::host) fn retain(&mut self, roots: &Roots) {
        self.uploads.retain(|(id, _), _| roots.contains_key(id));
        self.operations.retain(|(id, _), op| {
            roots.contains_key(id)
                && op
                    .destination()
                    .is_none_or(|target| roots.contains_key(&target.share))
        });
    }

    pub(in crate::host) fn handle(&mut self, roots: &Roots, peer: PublicKey, q: &Query) -> Page {
        self.apply(roots, peer, q).unwrap_or_else(|page| page)
    }

    fn apply(&mut self, roots: &Roots, peer: PublicKey, q: &Query) -> ReadResult<Page> {
        if !q.valid() {
            return Err(Page::Denied);
        }
        let id = q.share.ok_or(Page::Denied)?;
        let root = roots
            .get(&id)
            .filter(|root| root.peer == peer)
            .ok_or(Page::Denied)?;
        let action = q.write.as_ref().ok_or(Page::Denied)?;
        if root.permission == Permission::Read
            && !matches!(
                action,
                WriteRequest::Copy { .. } | WriteRequest::Abort { .. }
            )
        {
            return Err(Page::ReadOnly);
        }
        let (name, parents) = q.parts.split_last().ok_or(Page::Denied)?;
        self.expire();
        let full = self.uploads.len() + self.operations.len() >= PENDING;
        match action {
            WriteRequest::Abort { transfer } => {
                self.uploads.remove(&(id, *transfer));
                self.operations.remove(&(id, *transfer));
                Ok(Page::Written { offset: 0 })
            }
            WriteRequest::CreateFolder => {
                let (dir, _) = root.parent(parents)?;
                dir.create_dir(name).map_err(io_page)?;
                Ok(Page::Written { offset: 0 })
            }
            WriteRequest::Upload {
                transfer,
                data,
                last,
            } => {
                let key = (id, *transfer);
                // Take ownership of the staging file. Any error from this point
                // discards the partial upload, including a stale continuation.
                let mut pending = match self.uploads.remove(&key) {
                    Some(pending)
                        if pending.count == q.offset
                            && pending.parts == q.parts
                            && pending.expected == q.version =>
                    {
                        pending
                    }
                    Some(_) => return Err(Page::Changed),
                    None if q.offset != 0 => return Err(Page::Changed),
                    None if full => return Err(Page::Unavailable),
                    None => Pending::create(root, q, name, parents)?,
                };
                let bytes = STANDARD.decode(data).map_err(|_| Page::Denied)?;
                if bytes.len() > BLOCK || (!last && bytes.is_empty()) {
                    return Err(Page::Denied);
                }
                if fs4::available_space(&root.path).map_err(io_page)?
                    < FREE_RESERVE + bytes.len() as u64
                {
                    return Err(Page::LowSpace);
                }
                pending.file.write_all(&bytes).map_err(io_page)?;
                pending.count = pending
                    .count
                    .checked_add(bytes.len() as u64)
                    .ok_or(Page::Unavailable)?;
                pending.touched = Instant::now();
                let offset = pending.count;
                if *last {
                    pending.commit(root, name, parents)?;
                } else {
                    self.uploads.insert(key, pending);
                }
                Ok(Page::Written { offset })
            }
            _ => {
                let key = (id, action.operation().ok_or(Page::Denied)?);
                let target = action
                    .destination()
                    .map(|d| {
                        let other = roots
                            .get(&d.share)
                            .filter(|r| r.peer == peer)
                            .ok_or(Page::Denied)?;
                        if other.permission == Permission::Read {
                            return Err(Page::ReadOnly);
                        }
                        Ok(other.as_ref())
                    })
                    .transpose()?
                    .unwrap_or(root);
                let mut operation = match self.operations.remove(&key) {
                    Some(op) if op.matches(q) => op,
                    Some(_) => return Err(Page::Changed),
                    None if q.offset != 0 => return Err(Page::Changed),
                    None if full => return Err(Page::Unavailable),
                    None => Operation::start(root, target, q, action)?,
                };
                if operation.advance(root, target)? {
                    Ok(Page::Written { offset: 0 })
                } else {
                    self.operations.insert(key, operation);
                    Ok(Page::Working {
                        offset: q.offset + 1,
                    })
                }
            }
        }
    }
}
