use std::{
    env, fs, io,
    path::{Path, PathBuf},
};
use tempfile::TempDir;
use uuid::Uuid;

/// Only storage previously marked by this supervisor is eligible for cleanup.
const MARK: &str = ".gargantua-profile";
const SHOW_HIDDEN: &str = "ShowHiddenFiles";

// A device preference, outside of profile snapshots and cloud sync.
pub fn show_hidden(home: &Path) -> bool {
    let path = home.join(SHOW_HIDDEN);
    fs::symlink_metadata(&path).is_ok_and(|m| m.is_file() && m.len() == 1)
        && fs::read(path).is_ok_and(|data| data == b"1")
}

pub fn set_show_hidden(home: &Path, enabled: bool) -> io::Result<()> {
    use std::io::Write;
    let mut temp = tempfile::NamedTempFile::new_in(home)?;
    temp.write_all(if enabled { b"1" } else { b"0" })?;
    temp.persist(home.join(SHOW_HIDDEN))?;
    Ok(())
}

pub enum StaticView {
    Home,
    Files,
    Agents,
}

pub struct Storage {
    pub path: PathBuf,
    _private: Option<TempDir>,
    home_cache: Option<TempDir>,
    files_cache: Option<TempDir>,
    agent_cache: Option<TempDir>,
}

pub fn home() -> io::Result<PathBuf> {
    let path = if let Some(root) = env::var_os("GARGANTUA_HOME") {
        PathBuf::from(root)
    } else {
        #[cfg(windows)]
        let base = env::var_os("LOCALAPPDATA").map(PathBuf::from);
        #[cfg(not(windows))]
        let base = env::var_os("XDG_DATA_HOME")
            .map(PathBuf::from)
            .filter(|p| p.is_absolute())
            .or_else(|| env::var_os("HOME").map(|d| PathBuf::from(d).join(".local/share")));
        base.ok_or_else(|| io::Error::other("No data directory."))?
            .join("Gargantua/Browser-v2")
    };
    if !path.is_absolute() || path.parent().is_none() || path.is_symlink() {
        return Err(io::Error::other("Invalid data directory."));
    }
    secure_dir(&path)?;
    // std::fs::canonicalize adds the verbatim \\?\ prefix on Windows.
    // Chromium expects an absolute, normalized DOS path, not a device path.
    #[cfg(windows)]
    return std::path::absolute(path);
    #[cfg(not(windows))]
    fs::canonicalize(path)
}
fn secure_dir(path: &Path) -> io::Result<()> {
    let mut builder = fs::DirBuilder::new();
    #[cfg(unix)]
    {
        use std::os::unix::fs::DirBuilderExt;
        builder.mode(0o700);
    }
    builder.recursive(true).create(path)?;
    if path.is_symlink() || !path.is_dir() {
        return Err(io::Error::other("Invalid storage path."));
    }
    #[cfg(unix)]
    {
        use std::os::unix::fs::MetadataExt;
        let info = fs::symlink_metadata(path)?;
        if info.mode() & 0o077 != 0 {
            return Err(io::Error::new(
                io::ErrorKind::PermissionDenied,
                "Browser storage must be private to the current user (0700).",
            ));
        }
    }
    Ok(())
}
fn managed(path: &Path, id: Uuid) -> bool {
    let marker = path.join(MARK);
    !path.is_symlink()
        && !marker.is_symlink()
        && fs::read_to_string(marker).is_ok_and(|s| s == id.to_string())
}
impl Storage {
    pub fn open(home: &Path, id: Uuid, private: bool) -> io::Result<Self> {
        let base = home.join(if private { "Transient" } else { "Chromium" });
        secure_dir(&base)?;
        let temp = if private {
            let mut builder = tempfile::Builder::new();
            let prefix = format!("private-{id}-");
            builder.prefix(&prefix);
            #[cfg(unix)]
            {
                use std::os::unix::fs::PermissionsExt;
                builder.permissions(fs::Permissions::from_mode(0o700));
            }
            Some(builder.tempdir_in(&base)?)
        } else {
            None
        };
        let path = temp
            .as_ref()
            .map(|t| t.path().to_owned())
            .unwrap_or_else(|| base.join(id.to_string()));
        secure_dir(&path)?;
        if !managed(&path, id) {
            if fs::read_dir(&path)?.next().is_some() {
                return Err(io::Error::other("Unrecognized engine data directory."));
            }
            use std::io::Write;
            fs::File::create_new(path.join(MARK))?.write_all(id.to_string().as_bytes())?;
        }
        if !private {
            for entry in fs::read_dir(&path)? {
                let entry = entry?;
                if entry.file_type()?.is_dir()
                    && entry.file_name().to_str().is_some_and(|s| {
                        s.starts_with("GargantuaHome-")
                            || s.starts_with("GargantuaFiles-")
                            || s.starts_with("GargantuaAgents-")
                    })
                    && managed(&entry.path(), id)
                {
                    fs::remove_dir_all(entry.path())?;
                }
            }
        }
        Ok(Self {
            path,
            _private: temp,
            home_cache: None,
            files_cache: None,
            agent_cache: None,
        })
    }

    /// Alloy requires a separate named context for each offline view in the
    /// same native window. Never reuse a browsing profile or a previous cache.
    pub fn view_cache(&mut self, owner: Uuid, view: StaticView) -> io::Result<&Path> {
        if !managed(&self.path, owner) {
            return Err(io::Error::other("Unrecognized engine data directory."));
        }
        let (cache, prefix) = match view {
            StaticView::Home | StaticView::Agents if self._private.is_some() => {
                return Err(io::Error::other("View unavailable."));
            }
            StaticView::Home => (&mut self.home_cache, "GargantuaHome-"),
            StaticView::Files => (&mut self.files_cache, "GargantuaFiles-"),
            StaticView::Agents => (&mut self.agent_cache, "GargantuaAgents-"),
        };
        if cache.is_none() {
            let mut builder = tempfile::Builder::new();
            builder.prefix(prefix);
            #[cfg(unix)]
            {
                use std::os::unix::fs::PermissionsExt;
                builder.permissions(fs::Permissions::from_mode(0o700));
            }
            let dir = builder.tempdir_in(&self.path)?;
            fs::write(dir.path().join(MARK), owner.to_string())?;
            *cache = Some(dir);
        }
        Ok(cache.as_ref().unwrap().path())
    }

    pub fn erase(home: &Path, id: Uuid) -> io::Result<()> {
        let mut owned = Vec::new();
        for name in ["Chromium", "Designs"] {
            let base = home.join(name);
            let root = base.join(id.to_string());
            if !root.try_exists()? {
                continue;
            }
            if base.is_symlink() || !managed(&root, id) {
                return Err(io::Error::other("Refusing to delete unrecognized data."));
            }
            owned.push(root);
        }
        for path in owned {
            fs::remove_dir_all(path)?;
        }
        Ok(())
    }

    /// Called only after acquiring the database's single-writer lease.
    pub fn reap(home: &Path) -> io::Result<()> {
        let base = home.join("Transient");
        secure_dir(&base)?;
        for entry in fs::read_dir(base)? {
            let entry = entry?;
            if !entry.file_type()?.is_dir() {
                continue;
            }
            let name = entry.file_name();
            let Some(id) = name
                .to_str()
                .and_then(|s| s.strip_prefix("private-"))
                .and_then(|s| s.get(..36))
                .and_then(|s| Uuid::parse_str(s).ok())
            else {
                continue;
            };
            if managed(&entry.path(), id) {
                fs::remove_dir_all(entry.path())?;
            }
        }
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn hidden_files_are_opt_in_and_local_to_the_browser_home() {
        let home = tempfile::tempdir().unwrap();
        let other = tempfile::tempdir().unwrap();
        assert!(!show_hidden(home.path()));
        set_show_hidden(home.path(), true).unwrap();
        assert!(show_hidden(home.path()));
        assert!(!show_hidden(other.path()));
        set_show_hidden(home.path(), false).unwrap();
        assert!(!show_hidden(home.path()));
    }

    #[cfg(unix)]
    #[test]
    fn does_not_reuse_world_readable_profile_directories() {
        use std::os::unix::fs::PermissionsExt;
        let root = tempfile::tempdir().unwrap();
        let base = root.path().join("Chromium");
        fs::create_dir(&base).unwrap();
        fs::set_permissions(&base, fs::Permissions::from_mode(0o755)).unwrap();
        assert!(Storage::open(root.path(), Uuid::new_v4(), false).is_err());
        assert!(fs::read_dir(base).unwrap().next().is_none());
    }

    #[test]
    fn static_views_have_independent_temporary_profiles() {
        let dir = tempfile::tempdir().unwrap();
        let owner = Uuid::new_v4();
        let mut store = Storage::open(dir.path(), owner, false).unwrap();
        let path = store
            .view_cache(owner, StaticView::Home)
            .unwrap()
            .to_owned();
        let files = store
            .view_cache(owner, StaticView::Files)
            .unwrap()
            .to_owned();
        assert_eq!(path.parent(), Some(store.path.as_path()));
        assert_ne!(path, store.path.join("Default"));
        let agents = store
            .view_cache(owner, StaticView::Agents)
            .unwrap()
            .to_owned();
        assert_ne!(agents, path);
        assert_ne!(agents, files);
        assert_ne!(files, path);
        assert_ne!(files, store.path.join("Default"));
        assert_eq!(store.view_cache(owner, StaticView::Files).unwrap(), files);
        assert!(store.view_cache(Uuid::new_v4(), StaticView::Files).is_err());
        drop(store);
        assert!(!path.exists());
        assert!(!files.exists());
        assert!(!agents.exists());
        let mut store = Storage::open(dir.path(), owner, false).unwrap();
        let stale = store
            .view_cache(owner, StaticView::Home)
            .unwrap()
            .to_owned();
        let stale_files = store
            .view_cache(owner, StaticView::Files)
            .unwrap()
            .to_owned();
        std::mem::forget(store);
        let _normal = Storage::open(dir.path(), owner, false).unwrap();
        assert!(!stale.exists());
        assert!(!stale_files.exists());
        let mut private = Storage::open(dir.path(), owner, true).unwrap();
        assert!(private.view_cache(owner, StaticView::Home).is_err());
        assert!(private.view_cache(owner, StaticView::Agents).is_err());
        let local = private
            .view_cache(owner, StaticView::Files)
            .unwrap()
            .to_owned();
        assert!(local.starts_with(dir.path().join("Transient")));
        drop(private);
        assert!(!local.exists());
    }

    #[test]
    fn profiles_only_delete_their_own_engine_state() {
        let root = tempfile::tempdir().unwrap();
        let owner = Uuid::new_v4();
        let other = Uuid::new_v4();
        let first = Storage::open(root.path(), owner, false).unwrap();
        let protected = root.path().join("Chromium").join(other.to_string());
        fs::create_dir(&protected).unwrap();
        fs::write(protected.join("keep"), "user data").unwrap();
        assert!(Storage::erase(root.path(), other).is_err());
        assert!(Storage::open(root.path(), other, false).is_err());
        let designs = root.path().join("Designs").join(owner.to_string());
        fs::create_dir_all(&designs).unwrap();
        fs::write(designs.join(MARK), other.to_string()).unwrap();
        assert!(Storage::erase(root.path(), owner).is_err());
        assert!(first.path.is_dir());
        fs::write(designs.join(MARK), owner.to_string()).unwrap();
        Storage::erase(root.path(), owner).unwrap();
        assert!(!designs.exists());
        assert!(!first.path.exists());
        assert!(protected.join("keep").exists());
        let temporary = Storage::open(root.path(), owner, true).unwrap();
        let path = temporary.path.clone();
        drop(temporary);
        assert!(!path.exists());
        let abandoned = Storage::open(root.path(), owner, true).unwrap();
        let abandoned_path = abandoned.path.clone();
        std::mem::forget(abandoned);
        Storage::reap(root.path()).unwrap();
        assert!(!abandoned_path.exists());
    }
}
