//! Each grant pins one directory. Traverse one component at a time relative
//! to its handle, including the final open. Never join a peer-supplied path
//! onto the ambient filesystem to read it.
mod operation;
mod write;
use super::*;
use base64::{Engine, engine::general_purpose::STANDARD};
use cap_fs_ext::{
    DirExt, FollowSymlinks, Metadata, MetadataExt, OpenOptions, OpenOptionsFollowExt,
};
use cap_std::{
    ambient_authority,
    fs::{Dir, File},
};
use std::{
    io::{self, Read, Seek, SeekFrom},
    path::{Component, PathBuf},
    time::UNIX_EPOCH,
};
pub(super) use write::Uploads;

type ReadResult<T> = std::result::Result<T, Page>;
const MAX_ITEMS: usize = 32_768;

pub(super) struct Root {
    pub peer: PublicKey,
    pub name: String,
    pub home: bool,
    pub permission: Permission,
    path: PathBuf,
    dir: Dir,
    device: u64,
    inode: u64,
}

fn visible(meta: &Metadata) -> bool {
    #[cfg(windows)]
    if cap_fs_ext::OsMetadataExt::file_attributes(meta) & (0x2 | 0x4 | 0x400) != 0 {
        // Hidden, system or reparse point (including junctions).
        return false;
    }
    meta.is_file() || meta.is_dir()
}

fn accessible(meta: &Metadata, device: u64) -> bool {
    // On Windows these attributes require metadata from an open handle.
    visible(meta) && meta.dev() == device && (meta.is_dir() || meta.nlink() == 1)
}

fn version(meta: &Metadata) -> ReadResult<String> {
    let time = meta
        .modified()
        .map_err(|_| Page::Unavailable)?
        .into_std()
        .duration_since(UNIX_EPOCH)
        .map_or(0, |d| d.as_nanos());
    let raw = format!("{}:{}:{}:{time}", meta.dev(), meta.ino(), meta.len());
    Ok(fingerprint(&Sha256::digest(raw.as_bytes()).into()))
}

fn regular(dir: &Dir, name: &str) -> io::Result<File> {
    let mut options = OpenOptions::new();
    options.read(true).follow(FollowSymlinks::No);
    #[cfg(unix)]
    cap_fs_ext::OpenOptionsExt::custom_flags(&mut options, libc::O_NONBLOCK | libc::O_NOCTTY);
    dir.open_with(name, &options)
}

// Use the same rules for listing, mutation and recursive copies. Windows
// needs a handle to obtain a stable file ID and link count.
fn entry_metadata(dir: &Dir, path: &Path, name: &str, device: u64) -> ReadResult<Metadata> {
    if !name_allowed(name) {
        return Err(Page::Denied);
    }
    let meta = dir.symlink_metadata(name).map_err(write::io_page)?;
    if !visible(&meta) || hidden(&path.join(name)) {
        return Err(Page::Denied);
    }
    #[cfg(windows)]
    let meta = if meta.is_dir() {
        dir.open_dir_nofollow(name).and_then(|d| d.dir_metadata())
    } else {
        regular(dir, name).and_then(|f| f.metadata())
    }
    .map_err(write::io_page)?;
    if !accessible(&meta, device) {
        return Err(Page::Denied);
    }
    Ok(meta)
}

fn allowed_root(path: &Path) -> bool {
    if !path.is_absolute() || path.parent().is_none() {
        return false;
    }
    path.components().all(|part| match part {
        Component::Normal(s) => s.to_str().is_some_and(name_allowed),
        Component::RootDir => true,
        #[cfg(windows)]
        Component::Prefix(p) => matches!(
            p.kind(),
            std::path::Prefix::Disk(_) | std::path::Prefix::VerbatimDisk(_)
        ),
        _ => false,
    })
}

impl Root {
    pub fn new(peer: PublicKey, selected: Option<&Path>) -> Result<Self> {
        // Only the separate, confirmed home action may grant the entire home.
        let home = std::env::home_dir()
            .and_then(|p| p.canonicalize().ok())
            .ok_or_else(Fault::denied)?;
        let path = if let Some(path) = selected {
            if !allowed_root(path) || !std::fs::symlink_metadata(path).is_ok_and(|m| m.is_dir()) {
                return Err(Fault::denied());
            }
            path.canonicalize().map_err(|_| Fault::denied())?
        } else {
            home.clone()
        };
        if !allowed_root(&path) {
            return Err(Fault::denied());
        }
        let dir = Dir::open_ambient_dir(&path, ambient_authority()).map_err(|_| Fault::denied())?;
        let meta = dir.dir_metadata().map_err(|_| Fault::denied())?;
        if !visible(&meta) || hidden(&path) {
            return Err(Fault::denied());
        }
        if selected.is_some() {
            // Also compare handles. A case-insensitive volume can have several
            // spellings of the very same directory.
            for ancestor in home.ancestors() {
                let same = path == ancestor
                    || Dir::open_ambient_dir(ancestor, ambient_authority())
                        .and_then(|d| d.dir_metadata())
                        .is_ok_and(|a| a.dev() == meta.dev() && a.ino() == meta.ino());
                if same {
                    return Err(if ancestor == home {
                        Fault::new("ConfirmHome", "Use the separate home sharing confirmation.")
                    } else {
                        Fault::denied()
                    });
                }
            }
        }
        let name = if selected.is_none() {
            "ホーム".to_string()
        } else {
            path.file_name()
                .and_then(|s| s.to_str())
                .ok_or_else(Fault::denied)?
                .to_owned()
        };
        Ok(Self {
            peer,
            name,
            path,
            home: selected.is_none(),
            permission: Permission::Read,
            dir,
            device: meta.dev(),
            inode: meta.ino(),
        })
    }

    pub fn same(&self, other: &Self) -> bool {
        self.peer == other.peer && self.inode == other.inode && self.device == other.device
    }

    fn listing(&self, dir: &Dir, path: &Path, query: &Query) -> ReadResult<Page> {
        let stamp = version(&dir.dir_metadata().map_err(|_| Page::Missing)?)?;
        if query.version.as_ref().is_some_and(|v| *v != stamp) {
            return Err(Page::Changed);
        }
        let mut entries = Vec::new();
        for item in dir.entries().map_err(|_| Page::Denied)?.flatten() {
            let Ok(name) = item.file_name().into_string() else {
                continue;
            };
            let Ok(meta) = entry_metadata(dir, path, &name, self.device) else {
                continue;
            };
            if entries.len() >= MAX_ITEMS {
                return Err(Page::Unavailable);
            }
            entries.push(Entry {
                name,
                directory: meta.is_dir(),
                size: if meta.is_file() { meta.len() } else { 0 },
                share: None,
                version: Some(version(&meta)?),
                writable: false,
            });
        }
        entries.sort_unstable_by(|a, b| {
            b.directory
                .cmp(&a.directory)
                .then_with(|| a.name.cmp(&b.name))
        });
        if version(&dir.dir_metadata().map_err(|_| Page::Missing)?)? != stamp
            || query.offset > entries.len() as u64
        {
            return Err(Page::Changed);
        }
        let more = entries.len() > query.offset as usize + PAGE;
        let entries = entries
            .into_iter()
            .skip(query.offset as usize)
            .take(PAGE)
            .collect();
        Ok(Page::Directory {
            entries,
            more,
            version: stamp,
        })
    }

    fn file(&self, dir: &Dir, name: &str, query: &Query) -> ReadResult<Page> {
        let mut file = regular(dir, name).map_err(|_| Page::Denied)?;
        let meta = file.metadata().map_err(|_| Page::Missing)?;
        if !meta.is_file() || !accessible(&meta, self.device) {
            return Err(Page::Denied);
        }
        let stamp = version(&meta)?;
        if query.version.as_ref().is_some_and(|v| *v != stamp) || query.offset > meta.len() {
            return Err(Page::Changed);
        }
        let mut bytes = vec![0; (meta.len() - query.offset).min(BLOCK as u64) as usize];
        file.seek(SeekFrom::Start(query.offset))
            .map_err(|_| Page::Unavailable)?;
        file.read_exact(&mut bytes).map_err(|_| Page::Changed)?;
        let current = file.metadata().map_err(|_| Page::Missing)?;
        if version(&current)? != stamp || !accessible(&current, self.device) {
            return Err(Page::Changed);
        }
        Ok(Page::File {
            data: STANDARD.encode(bytes),
            size: meta.len(),
            version: stamp,
        })
    }

    pub fn read(&self, q: &Query) -> Page {
        self.lookup(q).unwrap_or_else(|e| e)
    }

    fn anchor(&self) -> ReadResult<Dir> {
        let current = Dir::open_ambient_dir(&self.path, ambient_authority())
            .and_then(|d| d.dir_metadata())
            .map_err(|_| Page::Missing)?;
        if current.dev() != self.device
            || current.ino() != self.inode
            || !visible(&current)
            || hidden(&self.path)
        {
            return Err(Page::Missing);
        }
        self.dir.try_clone().map_err(|_| Page::Unavailable)
    }

    fn lookup(&self, q: &Query) -> ReadResult<Page> {
        if q.write.is_some() {
            return Err(Page::Denied);
        }
        let mut dir = self.anchor()?;
        let mut path = self.path.clone();
        for (index, name) in q.parts.iter().enumerate() {
            if !name_allowed(name) || hidden(&path.join(name)) {
                return Err(Page::Denied);
            }
            let meta = dir.symlink_metadata(name).map_err(|_| Page::Missing)?;
            if !visible(&meta) {
                return Err(Page::Denied);
            }
            if meta.is_file() && index + 1 == q.parts.len() {
                return self.file(&dir, name, q);
            }
            dir = dir.open_dir_nofollow(name).map_err(|_| Page::Denied)?;
            let opened = dir.dir_metadata().map_err(|_| Page::Missing)?;
            if !accessible(&opened, self.device) {
                return Err(Page::Denied);
            }
            path.push(name);
        }
        self.listing(&dir, &path, q)
    }
}

// macOS also supports Finder's invisible flag independently of dot names.
// This ambient check can only deny access. All reads use the pinned handles.
#[cfg(target_os = "macos")]
fn hidden(path: &Path) -> bool {
    use std::os::macos::fs::MetadataExt;
    !std::fs::symlink_metadata(path).is_ok_and(|m| m.st_flags() & libc::UF_HIDDEN == 0)
}
#[cfg(not(target_os = "macos"))]
fn hidden(_path: &Path) -> bool {
    false
}
