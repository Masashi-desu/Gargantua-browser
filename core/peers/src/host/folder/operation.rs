//! Existing items are bound to the version displayed by the phone. Each
//! round trip authorizes both grants and advances a bounded amount of work.
//! A staged copy becomes visible in a single no-replace rename.
mod tree;

use super::*;
use tree::{Stage, Walk};
use write::{file_id, io_page};

struct Place {
    dir: Dir,
    path: PathBuf,
    name: String,
}

impl Place {
    fn resolve(root: &Root, parts: &[String]) -> ReadResult<Self> {
        let (name, parents) = parts.split_last().ok_or(Page::Denied)?;
        let (dir, path) = root.parent(parents)?;
        Ok(Self {
            dir,
            path,
            name: name.clone(),
        })
    }

    fn checked(&self, root: &Root, parts: &[String]) -> ReadResult<()> {
        let current = Self::resolve(root, parts)?;
        if file_id(&self.dir.dir_metadata().map_err(io_page)?)
            != file_id(&current.dir.dir_metadata().map_err(io_page)?)
        {
            return Err(Page::Changed);
        }
        Ok(())
    }

    fn source(&self, root: &Root, expected: &str) -> ReadResult<Metadata> {
        let meta = entry_metadata(&self.dir, &self.path, &self.name, root.device)?;
        if version(&meta)? != expected {
            return Err(Page::Changed);
        }
        Ok(meta)
    }

    // Only system Trash APIs and Windows MoveFileExW require an absolute
    // pathname. Check the ambient parent against the pinned handle first.
    fn system_path(&self) -> ReadResult<PathBuf> {
        let canonical = self.path.canonicalize().map_err(io_page)?;
        let current = Dir::open_ambient_dir(&canonical, ambient_authority())
            .and_then(|d| d.dir_metadata())
            .map_err(io_page)?;
        if canonical != self.path
            || file_id(&current) != file_id(&self.dir.dir_metadata().map_err(io_page)?)
        {
            return Err(Page::Changed);
        }
        Ok(canonical.join(&self.name))
    }

    fn vacant(&self) -> ReadResult<()> {
        match self.dir.symlink_metadata(&self.name) {
            Ok(_) => Err(Page::Exists),
            Err(e) if e.kind() == io::ErrorKind::NotFound => Ok(()),
            Err(e) => Err(io_page(e)),
        }
    }

    fn move_to(&self, target: &Place) -> ReadResult<()> {
        target.vacant()?;
        #[cfg(unix)]
        let result = rustix::fs::renameat_with(
            &self.dir,
            &self.name,
            &target.dir,
            &target.name,
            rustix::fs::RenameFlags::NOREPLACE,
        )
        .map_err(io::Error::from);
        #[cfg(windows)]
        let result = renamore::rename_exclusive(self.system_path()?, target.system_path()?);
        result.map_err(|e| {
            if e.kind() == io::ErrorKind::CrossesDevices {
                Page::DifferentVolume
            } else {
                io_page(e)
            }
        })
    }

    fn recycle(&self) -> ReadResult<()> {
        let path = self.system_path()?;
        // NSFileManager avoids automating Finder. On Windows trash2 uses
        // ITransferSource::RecycleItem, never DeleteItem with a delete fallback.
        let context = trash2::TrashContext::new();
        #[cfg(target_os = "macos")]
        let context = {
            use trash2::macos::{DeleteMethod, TrashContextExtMacos};
            let mut context = context;
            context.set_delete_method(DeleteMethod::NsFileManager);
            context
        };
        context.delete(path).map_err(|_| Page::TrashUnavailable)
    }
}

pub(super) struct Operation {
    query: Query,
    source: Place,
    destination: Option<(Place, Vec<String>)>,
    // Drop open child handles before the (possibly incomplete) stage.
    walk: Walk,
    stage: Option<Stage>,
    copied_tree: Option<[u8; 32]>,
    pub(super) touched: Instant,
}

impl Operation {
    pub(super) fn start(
        root: &Root,
        target: &Root,
        q: &Query,
        action: &WriteRequest,
    ) -> ReadResult<Self> {
        let source = Place::resolve(root, &q.parts)?;
        let meta = source.source(root, q.version.as_deref().ok_or(Page::Denied)?)?;
        let copying = matches!(action, WriteRequest::Copy { .. });
        let across = matches!(action, WriteRequest::Move { .. }) && root.device != target.device;
        let parts = match action {
            WriteRequest::Rename { name, .. } => {
                let mut parts = q.parts.clone();
                *parts.last_mut().ok_or(Page::Denied)? = name.clone();
                Some(parts)
            }
            WriteRequest::Move { destination, .. } | WriteRequest::Copy { destination, .. } => {
                Some(destination.parts.clone())
            }
            WriteRequest::Trash { .. } => None,
            _ => return Err(Page::Denied),
        };
        let destination = if let Some(parts) = parts {
            let place = Place::resolve(target, &parts)?;
            place.vacant()?;
            // Compare identities even for different grants, case aliases and
            // a destination grant that starts inside the source folder.
            if meta.is_dir() && root.device == target.device {
                for ancestor in place.path.ancestors() {
                    let parent = Dir::open_ambient_dir(ancestor, ambient_authority())
                        .and_then(|d| d.dir_metadata())
                        .map_err(io_page)?;
                    if file_id(&parent) == file_id(&meta) {
                        return Err(Page::InsideSource);
                    }
                }
            }
            Some((place, parts))
        } else {
            None
        };
        let mut walk = Walk::new(copying, across && meta.is_dir());
        let (stage, output) = if copying || across {
            let (place, _) = destination.as_ref().ok_or(Page::Denied)?;
            let (stage, output) = Stage::new(place, &meta)?;
            (Some(stage), Some(output))
        } else {
            (None, None)
        };
        walk.start(&source, &meta, output)?;
        Ok(Self {
            query: q.clone(),
            source,
            destination,
            walk,
            stage,
            copied_tree: None,
            touched: Instant::now(),
        })
    }

    pub(super) fn destination(&self) -> Option<&Destination> {
        self.query.write.as_ref()?.destination()
    }

    pub(super) fn matches(&self, q: &Query) -> bool {
        self.query.parts == q.parts
            && self.query.version == q.version
            && self.query.offset == q.offset
            && self.query.write == q.write
    }

    fn check_source(&self, root: &Root) -> ReadResult<Metadata> {
        self.source.checked(root, &self.query.parts)?;
        self.source
            .source(root, self.query.version.as_deref().ok_or(Page::Denied)?)
    }

    fn check(&self, root: &Root, target: &Root) -> ReadResult<Metadata> {
        let meta = self.check_source(root)?;
        if let Some((place, parts)) = &self.destination {
            place.checked(target, parts)?;
            place.vacant()?;
        }
        if let Some(stage) = &self.stage {
            stage.check()?;
        }
        Ok(meta)
    }

    pub(super) fn advance(&mut self, root: &Root, target: &Root) -> ReadResult<bool> {
        self.check(root, target)?;
        if !self.walk.batch(
            root,
            target,
            &self.query.parts,
            self.destination.as_ref().map(|(_, parts)| parts.as_slice()),
        )? {
            self.touched = Instant::now();
            self.query.offset += 1;
            return Ok(false);
        }
        let meta = self.check(root, target)?;
        if let Some(manifest) = self.walk.manifest() {
            // A cross-volume move cannot rely on a parent's timestamp to
            // detect edits to earlier files. Check the full source tree a
            // second time, before publishing or touching the original.
            if let Some(previous) = self.copied_tree {
                if previous != manifest {
                    return Err(Page::Changed);
                }
            } else {
                self.copied_tree = Some(manifest);
                self.walk = Walk::new(false, true);
                self.walk.start(&self.source, &meta, None)?;
                self.touched = Instant::now();
                self.query.offset += 1;
                return Ok(false);
            }
        }
        match (&self.destination, &mut self.stage) {
            (Some((place, _)), Some(stage)) => {
                stage.publish(place)?;
                if matches!(self.query.write, Some(WriteRequest::Move { .. })) {
                    // The complete new item now belongs to the user. Never
                    // roll it back, even when the host's Trash is unavailable.
                    self.check_source(root)
                        .and_then(|_| self.source.recycle())
                        .map_err(|_| Page::CopiedOnly)?;
                }
            }
            (Some((place, _)), None) => self.source.move_to(place)?,
            (None, None) => self.source.recycle()?,
            _ => return Err(Page::Denied),
        }
        Ok(true)
    }
}
