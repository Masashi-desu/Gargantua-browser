//! Walk through pinned handles, retaining only the current ancestry and one
//! file block. A rename, move or trash must not affect an excluded descendant.
use super::*;
use cap_std::fs::{DirBuilder, ReadDir};
use std::io::Write;

pub(super) enum Output {
    Directory(Dir),
    File(File),
}

impl Output {
    fn create(dir: &Dir, name: &str, meta: &Metadata) -> ReadResult<Self> {
        if meta.is_dir() {
            let mut options = DirBuilder::new();
            options.recursive(false);
            #[cfg(unix)]
            cap_std::fs::DirBuilderExt::mode(&mut options, 0o700);
            dir.create_dir_with(name, &options).map_err(io_page)?;
            Ok(Self::Directory(
                dir.open_dir_nofollow(name).map_err(io_page)?,
            ))
        } else {
            let mut options = OpenOptions::new();
            options
                .write(true)
                .create_new(true)
                .follow(FollowSymlinks::No);
            #[cfg(unix)]
            {
                use cap_std::fs::PermissionsExt;
                let mode = 0o600 | (meta.permissions().mode() & 0o100);
                cap_fs_ext::OpenOptionsExt::mode(&mut options, mode);
            }
            Ok(Self::File(dir.open_with(name, &options).map_err(io_page)?))
        }
    }
}

pub(super) struct Stage {
    place: Place,
    id: (u64, u64),
    directory: bool,
    published: bool,
}

impl Stage {
    pub(super) fn new(target: &Place, meta: &Metadata) -> ReadResult<(Self, Output)> {
        let place = Place {
            dir: target.dir.try_clone().map_err(io_page)?,
            path: target.path.clone(),
            name: format!(".gargantua-{}.part", Uuid::new_v4()),
        };
        let output = Output::create(&place.dir, &place.name, meta)?;
        let created = match &output {
            Output::Directory(dir) => dir.dir_metadata(),
            Output::File(file) => file.metadata(),
        }
        .map_err(io_page)?;
        let stage = Self {
            place,
            id: file_id(&created),
            directory: meta.is_dir(),
            published: false,
        };
        Ok((stage, output))
    }

    pub(super) fn check(&self) -> ReadResult<()> {
        let Place { dir, name, .. } = &self.place;
        let current = if self.directory {
            dir.open_dir_nofollow(name).and_then(|d| d.dir_metadata())
        } else {
            regular(dir, name).and_then(|f| f.metadata())
        }
        .map_err(io_page)?;
        if file_id(&current) != self.id || !accessible(&current, self.id.0) {
            return Err(Page::Changed);
        }
        Ok(())
    }

    pub(super) fn publish(&mut self, target: &Place) -> ReadResult<()> {
        self.place.move_to(target)?;
        self.published = true;
        Ok(())
    }
}

impl Drop for Stage {
    fn drop(&mut self) {
        if self.published || self.check().is_err() {
            return;
        }
        // Only our private, unpublished temporary objects are ever unlinked.
        let Place { dir, name, .. } = &self.place;
        if self.directory {
            let _ = dir.remove_dir_all(name);
        } else {
            let _ = dir.remove_file(name);
        }
    }
}

struct Folder {
    dir: Dir,
    path: PathBuf,
    version: String,
    entries: ReadDir,
    output: Option<Dir>,
    seen: usize,
}

struct FileCopy {
    input: File,
    output: File,
    expected: String,
    remaining: u64,
}

impl FileCopy {
    fn block(&mut self, root: &Root, target: &Root, buf: &mut [u8]) -> ReadResult<usize> {
        let count = self.remaining.min(buf.len() as u64) as usize;
        if fs4::available_space(&target.path).map_err(io_page)? < write::FREE_RESERVE + count as u64
        {
            return Err(Page::LowSpace);
        }
        self.input
            .read_exact(&mut buf[..count])
            .map_err(|_| Page::Changed)?;
        self.output.write_all(&buf[..count]).map_err(io_page)?;
        self.remaining -= count as u64;
        if self.remaining == 0 {
            let end = self.input.metadata().map_err(io_page)?;
            if !accessible(&end, root.device) || version(&end)? != self.expected {
                return Err(Page::Changed);
            }
            self.output.sync_all().map_err(io_page)?;
        }
        Ok(count)
    }
}

#[derive(Default)]
pub(super) struct Walk {
    stack: Vec<Folder>,
    file: Option<FileCopy>,
    relative: Vec<String>,
    skip_excluded: bool,
    manifest: Option<Sha256>,
}

impl Walk {
    pub(super) fn new(skip_excluded: bool, verify_tree: bool) -> Self {
        Self {
            skip_excluded,
            manifest: verify_tree.then(Sha256::new),
            ..Self::default()
        }
    }

    pub(super) fn manifest(&mut self) -> Option<[u8; 32]> {
        self.manifest.take().map(|hash| hash.finalize().into())
    }

    pub(super) fn start(
        &mut self,
        place: &Place,
        meta: &Metadata,
        output: Option<Output>,
    ) -> ReadResult<()> {
        let stamp = version(meta)?;
        if let Some(manifest) = &mut self.manifest {
            manifest.update((self.stack.len() as u64).to_le_bytes());
            manifest.update((place.name.len() as u64).to_le_bytes());
            manifest.update(place.name.as_bytes());
            manifest.update(stamp.as_bytes());
        }
        if meta.is_dir() {
            let dir = place.dir.open_dir_nofollow(&place.name).map_err(io_page)?;
            let opened = dir.dir_metadata().map_err(io_page)?;
            if !accessible(&opened, meta.dev()) || version(&opened)? != stamp {
                return Err(Page::Changed);
            }
            let entries = dir.entries().map_err(io_page)?;
            let output = match output {
                Some(Output::Directory(out)) => Some(out),
                None => None,
                _ => return Err(Page::Changed),
            };
            self.stack.push(Folder {
                dir,
                path: place.path.join(&place.name),
                version: stamp,
                entries,
                output,
                seen: 0,
            });
        } else if let Some(Output::File(output)) = output {
            let input = regular(&place.dir, &place.name).map_err(io_page)?;
            let opened = input.metadata().map_err(io_page)?;
            if !accessible(&opened, meta.dev()) || version(&opened)? != stamp {
                return Err(Page::Changed);
            }
            self.file = Some(FileCopy {
                input,
                output,
                expected: stamp,
                remaining: meta.len(),
            });
        }
        Ok(())
    }

    fn step(
        &mut self,
        root: &Root,
        parts: &[String],
        destination: Option<&[String]>,
    ) -> ReadResult<()> {
        let Some(folder) = self.stack.last_mut() else {
            return Ok(());
        };
        let Some(entry) = folder.entries.next() else {
            if version(&folder.dir.dir_metadata().map_err(io_page)?)? != folder.version {
                return Err(Page::Changed);
            }
            self.stack.pop();
            self.relative.pop();
            return Ok(());
        };
        folder.seen += 1;
        if folder.seen > MAX_ITEMS {
            return Err(Page::ProtectedContents);
        }
        let name = entry
            .map_err(io_page)?
            .file_name()
            .into_string()
            .map_err(|_| Page::ProtectedContents)?;
        // Finder writes its own layout file into ordinary folders. It can
        // travel with the enclosing folder, but never expose or copy it.
        #[cfg(target_os = "macos")]
        if name == ".DS_Store"
            && folder
                .dir
                .symlink_metadata(&name)
                .is_ok_and(|m| m.is_file() && accessible(&m, root.device))
        {
            return Ok(());
        }
        let meta = match entry_metadata(&folder.dir, &folder.path, &name, root.device) {
            Ok(meta) => meta,
            // Other excluded items cannot be moved or trashed indirectly.
            Err(Page::Denied) if self.skip_excluded => return Ok(()),
            Err(Page::Denied) => return Err(Page::ProtectedContents),
            Err(e) => return Err(e),
        };
        self.relative.push(name.clone());
        for base in std::iter::once(parts).chain(destination) {
            if base.len() + self.relative.len() > 128
                || base
                    .iter()
                    .chain(&self.relative)
                    .map(String::len)
                    .sum::<usize>()
                    > 8192
            {
                return Err(Page::ProtectedContents);
            }
        }
        let output = folder
            .output
            .as_ref()
            .map(|out| Output::create(out, &name, &meta))
            .transpose()?;
        let child = Place {
            dir: folder.dir.try_clone().map_err(io_page)?,
            path: folder.path.clone(),
            name,
        };
        if !meta.is_dir() {
            self.relative.pop();
        }
        self.start(&child, &meta, output)
    }

    pub(super) fn batch(
        &mut self,
        root: &Root,
        target: &Root,
        parts: &[String],
        destination: Option<&[String]>,
    ) -> ReadResult<bool> {
        let started = Instant::now();
        let mut bytes = 0;
        let mut buf = Vec::new();
        for _ in 0..256 {
            if let Some(file) = &mut self.file {
                buf.resize(BLOCK, 0);
                bytes += file.block(root, target, &mut buf)?;
                if file.remaining == 0 {
                    self.file = None;
                }
            } else {
                self.step(root, parts, destination)?;
            }
            if self.file.is_none() && self.stack.is_empty() {
                return Ok(true);
            }
            if bytes >= 16 * BLOCK || started.elapsed() >= Duration::from_millis(200) {
                break;
            }
        }
        Ok(false)
    }
}
