//! The exchange format is just the nine UTF-8 files below. Internal pointer
//! files carry only hashes, revisions and expiry times. Never persist web data.
use crate::{Result, css, layout};
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};
use std::{
    env,
    fs::{self, File},
    io::{Cursor, Read, Write},
    path::{Path, PathBuf},
    time::{SystemTime, UNIX_EPOCH},
};
use tempfile::NamedTempFile;
use uuid::Uuid;
use zip::{ZipArchive, ZipWriter, write::SimpleFileOptions};

/// A local preference, independent of the editable and shareable design.
#[derive(Clone, Copy, Debug, Default, Serialize, PartialEq, Eq)]
#[serde(rename_all = "lowercase")]
pub enum Appearance {
    #[default]
    System,
    Dark,
    Light,
}

impl Appearance {
    fn name(self) -> &'static str {
        match self {
            Self::System => "system",
            Self::Dark => "dark",
            Self::Light => "light",
        }
    }

    pub fn parse(value: &str) -> Result<Self> {
        [Self::System, Self::Dark, Self::Light]
            .into_iter()
            .find(|mode| mode.name() == value)
            .ok_or_else(|| "表示モードが不正です".into())
    }
}

pub const ROLES: [Role; 4] = [Role::Shell, Role::Agent, Role::Directory, Role::Settings];

#[derive(Clone, Copy, Debug, Serialize, Deserialize, PartialEq, Eq)]
#[serde(rename_all = "lowercase")]
pub enum Role {
    Shell,
    Agent,
    Directory,
    Settings,
}

impl Role {
    pub fn name(self) -> &'static str {
        match self {
            Self::Shell => "shell",
            Self::Agent => "agent",
            Self::Directory => "directory",
            Self::Settings => "settings",
        }
    }
    pub fn parse(s: &str) -> Result<Self> {
        ROLES
            .into_iter()
            .find(|role| role.name() == s)
            .ok_or_else(|| "画面名が不正です".into())
    }
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize)]
pub struct Theme {
    pub html: String,
    pub css: String,
}
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Design {
    screens: [Theme; 4],
    pub palette: String,
}

pub(crate) const DEFAULT_PALETTE: &str = include_str!("../templates/palette.css");

macro_rules! screen {
    ($name:literal) => {
        Theme {
            html: include_str!(concat!("../templates/", $name, "/layout.html")).to_owned(),
            css: include_str!(concat!("../templates/", $name, "/style.css")).to_owned(),
        }
    };
}
impl Default for Design {
    fn default() -> Self {
        Self {
            screens: [
                screen!("shell"),
                screen!("agent"),
                screen!("directory"),
                screen!("settings"),
            ],
            palette: DEFAULT_PALETTE.to_owned(),
        }
    }
}

const MAX_FILE: u64 = 64 * 1024;
const MAX_ZIP: u64 = 768 * 1024;

fn problem(e: impl std::fmt::Display) -> String {
    e.to_string()
}

fn read_text(reader: impl Read) -> Result<String> {
    let mut value = String::new();
    reader
        .take(MAX_FILE + 1)
        .read_to_string(&mut value)
        .map_err(problem)?;
    if value.len() as u64 > MAX_FILE {
        return Err("ファイルの上限は64 KiBです".into());
    }
    Ok(value)
}

fn regular(path: &Path, limit: u64) -> Result<File> {
    let meta = path.symlink_metadata().map_err(problem)?;
    if !meta.is_file() || meta.len() > limit {
        return Err("通常ファイルではないか、サイズが大きすぎます".into());
    }
    File::open(path).map_err(problem)
}

fn read(path: &Path) -> Result<String> {
    read_text(regular(path, MAX_FILE)?)
}

fn allowed_index(path: &str) -> Result<usize> {
    if path == "palette.css" {
        return Ok(8);
    }
    let (role, name) = path.split_once('/').ok_or("ファイル名が不正です")?;
    Ok(Role::parse(role)? as usize * 2
        + match name {
            "layout.html" => 0,
            "style.css" => 1,
            _ => return Err("ファイル名が不正です".into()),
        })
}

impl Design {
    pub fn screen(&self, role: Role) -> &Theme {
        &self.screens[role as usize]
    }

    pub fn files(&self) -> impl Iterator<Item = (String, &str)> {
        ROLES
            .into_iter()
            .flat_map(|r| {
                let theme = self.screen(r);
                [
                    (format!("{}/layout.html", r.name()), theme.html.as_str()),
                    (format!("{}/style.css", r.name()), theme.css.as_str()),
                ]
            })
            .chain(std::iter::once((
                "palette.css".into(),
                self.palette.as_str(),
            )))
    }

    pub fn replace(&mut self, path: &str, value: String) -> Result<()> {
        if value.len() as u64 > MAX_FILE {
            return Err("ファイルの上限は64 KiBです".into());
        }
        let index = allowed_index(path)?;
        if index == 8 {
            self.palette = value
        } else if index % 2 == 0 {
            self.screens[index / 2].html = value
        } else {
            self.screens[index / 2].css = value
        }
        Ok(())
    }

    pub fn validate(&self) -> Result<()> {
        for (name, content) in self.files() {
            if content.len() as u64 > MAX_FILE {
                return Err(format!("{name} の上限は64 KiBです"));
            }
            if name.ends_with(".html") {
                layout::parse(content, Role::parse(name.split('/').next().unwrap())?).map(|_| ())
            } else {
                css::validate(content)
            }
            .map_err(|e| format!("{name} — {e}"))?;
        }
        Ok(())
    }

    // Keep only overridden sources in the local revision. Untouched HTML
    // and CSS then follow future app releases. Exports are self-contained.
    fn archive(&self, changes_only: bool) -> Result<Vec<u8>> {
        let mut zip = ZipWriter::new(Cursor::new(Vec::new()));
        let defaults = Self::default();
        for ((name, value), (_, original)) in self.files().zip(defaults.files()) {
            if changes_only && value == original {
                continue;
            }
            zip.start_file(name, SimpleFileOptions::default().unix_permissions(0o600))
                .map_err(problem)?;
            zip.write_all(value.as_bytes()).map_err(problem)?;
        }
        Ok(zip.finish().map_err(problem)?.into_inner())
    }

    fn share(&self, path: &Path) -> Result<Vec<u8>> {
        self.validate()?;
        if css_file(path) {
            if self.screens != Self::default().screens {
                return Err(
                    "画面別の変更があります。すべての変更を保存するには ZIP を選んでください。"
                        .into(),
                );
            }
            return Ok(self.palette.as_bytes().to_vec());
        }
        self.archive(false)
    }

    pub fn export(&self, path: &Path) -> Result<()> {
        write_atomic(path, &self.share(path)?)
    }

    /// The CLI has no native save dialog to confirm replacing a file.
    pub fn export_new(&self, path: &Path) -> Result<()> {
        staged_file(path, &self.share(path)?)?
            .persist_noclobber(path)
            .map_err(problem)?;
        Ok(())
    }

    pub fn import(path: &Path) -> Result<Self> {
        if css_file(path) {
            let design = Self {
                palette: read(path)?,
                ..Self::default()
            };
            design.validate()?;
            return Ok(design);
        }
        Self::unpack(regular(path, MAX_ZIP)?)
    }

    fn unpack(source: impl Read + std::io::Seek) -> Result<Self> {
        let mut archive = ZipArchive::new(source).map_err(problem)?;
        let mut seen = [false; 9];
        let mut design = Self::default();
        if archive.len() > 13 {
            return Err("アーカイブの項目数が多すぎます".into());
        }
        for i in 0..archive.len() {
            let file = archive.by_index(i).map_err(problem)?;
            if file.is_symlink() || file.encrypted() || file.size() > MAX_FILE {
                return Err("リンク、暗号化、または上限を超えたファイルです".into());
            }
            let name = file.name().to_owned();
            if file.is_dir()
                && name
                    .strip_suffix('/')
                    .is_some_and(|n| Role::parse(n).is_ok())
            {
                continue;
            }
            let n = allowed_index(&name)?;
            if std::mem::replace(&mut seen[n], true) {
                return Err(format!("{name} が重複しています"));
            }
            // No entry paths are ever joined to a local directory.
            design.replace(&name, read_text(file)?)?;
        }
        if !seen.into_iter().any(|v| v) {
            return Err("HTML または CSS のファイルが必要です".into());
        }
        design.validate()?;
        Ok(design)
    }
}

fn css_file(path: &Path) -> bool {
    path.extension()
        .is_some_and(|ext| ext.eq_ignore_ascii_case("css"))
}

fn checksum(bytes: &[u8]) -> String {
    use std::fmt::Write;
    Sha256::digest(bytes)
        .iter()
        .fold(String::new(), |mut s, b| {
            write!(&mut s, "{b:02x}").unwrap();
            s
        })
}

pub fn home() -> Result<PathBuf> {
    if let Some(root) = env::var_os("GARGANTUA_HOME") {
        return Ok(PathBuf::from(root));
    }
    #[cfg(target_os = "macos")]
    let result = env::var_os("HOME")
        .map(|base| PathBuf::from(base).join("Library/Application Support/Gargantua-v2"));
    #[cfg(windows)]
    let result =
        env::var_os("LOCALAPPDATA").map(|base| PathBuf::from(base).join("Gargantua/Browser-v2"));
    #[cfg(not(any(target_os = "macos", windows)))]
    let result = env::var_os("XDG_DATA_HOME")
        .map(PathBuf::from)
        .filter(|p| p.is_absolute())
        .or_else(|| env::var_os("HOME").map(|p| PathBuf::from(p).join(".local/share")))
        .map(|base| base.join("Gargantua/Browser-v2"));
    result.ok_or_else(|| "アプリの保存先が見つかりません".into())
}

fn ensure_dir(path: &Path) -> Result<()> {
    if !path.try_exists().map_err(problem)? {
        let builder = fs::DirBuilder::new();
        #[cfg(unix)]
        let builder = {
            use std::os::unix::fs::DirBuilderExt;
            let mut builder = builder;
            builder.mode(0o700);
            builder
        };
        if let Err(e) = builder.create(path)
            && e.kind() != std::io::ErrorKind::AlreadyExists
        {
            return Err(problem(e));
        }
    }
    if !path.symlink_metadata().map_err(problem)?.is_dir() {
        return Err("保存先がディレクトリではありません".into());
    }
    Ok(())
}

fn staged_file(path: &Path, bytes: &[u8]) -> Result<NamedTempFile> {
    let dir = path.parent().ok_or("保存先が不正です")?;
    let mut temp = NamedTempFile::new_in(if dir.as_os_str().is_empty() {
        Path::new(".")
    } else {
        dir
    })
    .map_err(problem)?;
    temp.write_all(bytes).map_err(problem)?;
    temp.as_file().sync_all().map_err(problem)?;
    Ok(temp)
}

fn write_atomic(path: &Path, bytes: &[u8]) -> Result<()> {
    staged_file(path, bytes)?.persist(path).map_err(problem)?;
    Ok(())
}

fn now() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap_or_default()
        .as_secs()
}

#[derive(Clone, Debug)]
pub struct Profile {
    root: PathBuf,
}
#[derive(Debug, Clone, Serialize)]
pub struct Revision {
    pub id: String,
    pub current: String,
    pub previous: String,
}
#[derive(Debug, Clone, Serialize)]
pub struct Preview {
    pub token: String,
    pub base: String,
    pub hash: String,
    pub expires: u64,
    pub requested: bool,
}

const STANDARD: &str = "default";
fn digest(s: &str) -> bool {
    s.len() == 64 && s.bytes().all(|b| b.is_ascii_hexdigit())
}

impl Profile {
    /// Only called by the host after resolving a non-private profile.
    pub fn create(home: &Path, profile: Uuid) -> Result<Self> {
        Self::open(home, profile, true)
    }
    /// CLI and MCP cannot create a profile or address a private session.
    pub fn existing(home: &Path, profile: Uuid) -> Result<Self> {
        Self::open(home, profile, false)
    }
    fn open(home: &Path, profile: Uuid, create: bool) -> Result<Self> {
        if !home.is_absolute() || home.parent().is_none() || home.is_symlink() || !home.is_dir() {
            return Err("アプリの保存先が不正です".into());
        }
        // macOS already has an owned profile root which is erased on deletion.
        // The desktop supervisor keeps engine and UI data in separate trees.
        let id = profile.to_string();
        let mut root = home.to_owned();
        #[cfg(target_os = "macos")]
        let components = ["Profiles", &id, "Designs"];
        #[cfg(not(target_os = "macos"))]
        let components = ["Designs", &id];
        for component in components {
            root.push(component);
            if !create && !root.is_dir() {
                return Err("通常プロフィールを先にアプリで開いてください".into());
            }
            ensure_dir(&root)?;
        }
        let marker = root.join(".gargantua-profile");
        if create && fs::read_dir(&root).map_err(problem)?.next().is_none() {
            write_atomic(&marker, id.as_bytes())?;
        }
        if !read(&marker).is_ok_and(|owner| owner == id) {
            return Err("デザインの保存先とプロフィールが一致しません".into());
        }
        Ok(Self { root })
    }

    fn lock(&self) -> Result<File> {
        let path = self.root.join(".lock");
        if path.is_symlink() {
            return Err("ロック先が不正です".into());
        }
        let file = File::options()
            .read(true)
            .write(true)
            .create(true)
            .truncate(false)
            .open(path)
            .map_err(problem)?;
        file.lock().map_err(problem)?;
        Ok(file)
    }

    pub fn appearance(&self) -> Appearance {
        read(&self.root.join("appearance"))
            .and_then(|value| Appearance::parse(value.trim()))
            .unwrap_or_default()
    }

    pub fn set_appearance(&self, appearance: Appearance) -> Result<()> {
        let _lock = self.lock()?;
        write_atomic(&self.root.join("appearance"), appearance.name().as_bytes())
    }

    pub fn revision(&self) -> Result<Revision> {
        let path = self.root.join("active");
        if !path.try_exists().map_err(problem)? {
            return Ok(Revision {
                id: STANDARD.into(),
                current: STANDARD.into(),
                previous: STANDARD.into(),
            });
        }
        let data = read(&path)?;
        match data.split_ascii_whitespace().collect::<Vec<_>>().as_slice() {
            [id, current, previous]
                if Uuid::try_parse(id).is_ok()
                    && [current, previous]
                        .iter()
                        .all(|s| **s == STANDARD || digest(s)) =>
            {
                Ok(Revision {
                    id: id.to_string(),
                    current: current.to_string(),
                    previous: previous.to_string(),
                })
            }
            _ => Err("デザインの版情報を読み取れません".into()),
        }
    }

    pub fn load(&self, hash: &str) -> Result<Design> {
        if hash == STANDARD {
            return Ok(Design::default());
        }
        if !digest(hash) {
            return Err("版が不正です".into());
        }
        let mut bytes = Vec::new();
        regular(&self.root.join(format!("{hash}.zip")), MAX_ZIP)?
            .take(MAX_ZIP + 1)
            .read_to_end(&mut bytes)
            .map_err(problem)?;
        if bytes.len() as u64 > MAX_ZIP || checksum(&bytes) != hash {
            return Err("保存したデザインが変更されています".into());
        }
        Design::unpack(Cursor::new(bytes))
    }

    pub fn current(&self) -> Result<(Revision, Design)> {
        let _lock = self.lock()?;
        let rev = self.revision()?;
        let design = self.load(&rev.current)?;
        Ok((rev, design))
    }

    pub fn draft(&self) -> Result<PathBuf> {
        let _lock = self.lock()?;
        let path = self.root.join("draft");
        if !path.try_exists().map_err(problem)? {
            let rev = self.revision()?;
            let tmp = tempfile::tempdir_in(&self.root).map_err(problem)?;
            for role in ROLES {
                ensure_dir(&tmp.path().join(role.name()))?
            }
            for (name, value) in self.load(&rev.current)?.files() {
                write_atomic(&tmp.path().join(name), value.as_bytes())?;
            }
            fs::rename(tmp.path(), &path).map_err(problem)?;
        }
        ensure_dir(&path)?;
        Ok(path)
    }

    pub fn read_draft(&self) -> Result<Design> {
        let path = self.draft()?;
        let mut design = Design::default();
        for role in ROLES {
            if !path
                .join(role.name())
                .symlink_metadata()
                .map_err(problem)?
                .is_dir()
            {
                return Err("作業用フォルダが不正です".into());
            }
        }
        for (name, _) in Design::default().files() {
            let file = path.join(&name);
            if (name.ends_with(".html") || name == "palette.css")
                && matches!(file.symlink_metadata(), Err(e) if e.kind() == std::io::ErrorKind::NotFound)
            {
                continue;
            }
            design.replace(&name, read(&file).map_err(|e| format!("{name} — {e}"))?)?;
        }
        design.validate()?;
        Ok(design)
    }

    pub fn preview(&self, base: &str, design: &Design) -> Result<Preview> {
        design.validate()?;
        let _lock = self.lock()?;
        let rev = self.revision()?;
        if base != rev.id {
            return Err("別の操作でデザインが変更されました".into());
        }
        let hash = if *design == Design::default() {
            STANDARD.to_owned()
        } else {
            let bytes = design.archive(true)?;
            let hash = checksum(&bytes);
            write_atomic(&self.root.join(format!("{hash}.zip")), &bytes)?;
            hash
        };
        let preview = Preview {
            token: Uuid::new_v4().to_string(),
            base: rev.id.clone(),
            hash,
            expires: now() + 600,
            requested: false,
        };
        self.save_pending(&preview)?;
        self.prune(&rev, &preview.hash);
        Ok(preview)
    }

    fn save_pending(&self, p: &Preview) -> Result<()> {
        write_atomic(
            &self.root.join("pending"),
            format!(
                "{} {} {} {} {}\n",
                p.token,
                p.base,
                p.hash,
                p.expires,
                u8::from(p.requested)
            )
            .as_bytes(),
        )
    }

    pub fn pending(&self) -> Result<Option<Preview>> {
        let path = self.root.join("pending");
        if !path.try_exists().map_err(problem)? {
            return Ok(None);
        }
        let value = read(&path)?;
        match value
            .split_ascii_whitespace()
            .collect::<Vec<_>>()
            .as_slice()
        {
            [token, base, hash, expires, request]
                if Uuid::try_parse(token).is_ok() && (*hash == STANDARD || digest(hash)) =>
            {
                let expires = expires.parse::<u64>().map_err(problem)?;
                if expires < now() || *base != self.revision()?.id {
                    return Ok(None);
                }
                Ok(Some(Preview {
                    token: token.to_string(),
                    base: base.to_string(),
                    hash: hash.to_string(),
                    expires,
                    requested: *request == "1",
                }))
            }
            _ => Err("プレビュー情報が不正です".into()),
        }
    }

    fn matching(&self, token: &str) -> Result<Preview> {
        self.pending()?
            .filter(|p| p.token == token)
            .ok_or_else(|| "プレビューが失効しました".into())
    }

    pub fn request(&self, token: &str) -> Result<Preview> {
        let _lock = self.lock()?;
        let mut p = self.matching(token)?;
        p.requested = true;
        self.save_pending(&p)?;
        Ok(p)
    }

    pub fn cancel(&self, token: &str) -> Result<()> {
        let _lock = self.lock()?;
        self.matching(token)?;
        fs::remove_file(self.root.join("pending")).map_err(problem)?;
        self.prune(&self.revision()?, STANDARD);
        Ok(())
    }

    /// Only the trusted native confirmation path calls this. Recheck both
    /// the version the user reviewed and the staged bytes under one lock.
    pub fn confirm(&self, token: &str, reviewed_hash: &str) -> Result<()> {
        let _lock = self.lock()?;
        let pending = self.matching(token)?;
        if pending.hash != reviewed_hash || !pending.requested {
            return Err("確認対象が一致しません".into());
        }
        self.load(&pending.hash)?;
        let rev = self.revision()?;
        self.activate(&pending.hash, &rev.current)
    }

    /// Native recovery also works with damaged metadata or an invalid ZIP.
    pub fn reset(&self) -> Result<()> {
        let _lock = self.lock()?;
        let old = self
            .revision()
            .ok()
            .filter(|r| self.load(&r.current).is_ok());
        self.activate(STANDARD, old.as_ref().map_or(STANDARD, |r| &r.current))
    }

    fn activate(&self, current: &str, previous: &str) -> Result<()> {
        let rev = Revision {
            id: Uuid::new_v4().to_string(),
            current: current.into(),
            previous: previous.into(),
        };
        write_atomic(
            &self.root.join("active"),
            format!("{} {current} {previous}\n", rev.id).as_bytes(),
        )?;
        let _ = fs::remove_file(self.root.join("pending"));
        self.prune(&rev, STANDARD);
        Ok(())
    }

    fn prune(&self, rev: &Revision, pending: &str) {
        let Ok(entries) = self.root.read_dir() else {
            return;
        };
        for entry in entries.flatten() {
            let name = entry.file_name();
            if let Some(hash) = name.to_str().and_then(|n| n.strip_suffix(".zip"))
                && digest(hash)
                && hash != rev.current
                && hash != rev.previous
                && hash != pending
            {
                let _ = fs::remove_file(entry.path());
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn appearance_is_private_to_the_profile_and_survives_design_changes() {
        let root = tempfile::tempdir().unwrap();
        let owner = Uuid::new_v4();
        let profile = Profile::create(root.path(), owner).unwrap();
        let other = Profile::create(root.path(), Uuid::new_v4()).unwrap();
        assert_eq!(profile.appearance(), Appearance::System);
        let (rev, design) = profile.current().unwrap();
        for mode in [
            Appearance::Dark,
            Appearance::Light,
            Appearance::System,
            Appearance::Dark,
        ] {
            profile.set_appearance(mode).unwrap();
            let opened = Profile::existing(root.path(), owner).unwrap();
            assert_eq!(opened.appearance(), mode);
            assert_eq!(other.appearance(), Appearance::System);
            assert_eq!(opened.current().unwrap().1, design);
            assert_eq!(opened.revision().unwrap().id, rev.id);
        }
        profile.reset().unwrap();
        assert_eq!(profile.appearance(), Appearance::Dark);
        fs::write(profile.root.join("appearance"), "untrusted").unwrap();
        assert_eq!(profile.appearance(), Appearance::System);
    }

    #[test]
    fn every_screen_is_editable_but_only_contains_its_own_components() {
        let mut design = Design::default();
        design.validate().unwrap();
        for role in ROLES {
            let name = format!("{}/layout.html", role.name());
            let html = design.screen(role).html.clone();
            for fragment in [
                r#"<script>alert(1)</script>"#,
                r#"<nav onclick="doSomething()"></nav>"#,
                r#"<div data-ui="wrongRole"></div>"#,
                r#"<a href="https://example.org">open</a>"#,
                "<iframe/>",
                "<!DOCTYPE html>",
                "<main>偽の承認</main>",
                "<aside>",
                r#"<div class="x" class="y"></div>"#,
                r#"<div class="&amp;"></div>"#,
            ] {
                design.replace(&name, format!("{html}{fragment}")).unwrap();
                assert!(design.validate().is_err(), "{fragment}");
            }
            design.replace(&name, html.repeat(2)).unwrap();
            assert!(design.validate().is_err());
            design.replace(&name, "<div/>".into()).unwrap();
            assert!(design.validate().is_err());
            design
                .replace(&name, format!("<section class=\"group\">{html}</section>"))
                .unwrap();
            design.validate().unwrap();
        }
    }

    #[test]
    fn explicit_approval_compare_and_swap_and_recovery() {
        let tmp = tempfile::tempdir().unwrap();
        let id = Uuid::new_v4();
        assert!(Profile::existing(tmp.path(), id).is_err());
        let a = Profile::create(tmp.path(), id).unwrap();
        let b = Profile::create(tmp.path(), Uuid::new_v4()).unwrap();
        let (base, mut design) = a.current().unwrap();
        design.palette.push_str("\n:root { --accent: #009999; }\n");
        let old = a.preview(&base.id, &design).unwrap();
        let p = a.preview(&base.id, &design).unwrap();
        assert!(a.request(&old.token).is_err());
        assert!(a.confirm(&p.token, &p.hash).is_err());
        a.request(&p.token).unwrap();
        assert!(a.confirm(&p.token, "wrong").is_err());
        assert!(b.confirm(&p.token, &p.hash).is_err());
        assert_eq!(Design::default(), a.current().unwrap().1);
        a.confirm(&p.token, &p.hash).unwrap();
        assert!(a.confirm(&p.token, &p.hash).is_err());
        assert!(a.preview(&base.id, &Design::default()).is_err());
        assert_eq!(b.current().unwrap().1, Design::default());
        assert_eq!(a.current().unwrap().1, design);
        a.reset().unwrap();
        let rev = a.revision().unwrap();
        assert_eq!(a.load(&rev.previous).unwrap(), design);
        assert_eq!(a.load(&rev.current).unwrap(), Design::default());
        assert!(a.preview(&base.id, &design).is_err());
        let p = a.preview(&rev.id, &design).unwrap();
        a.request(&p.token).unwrap();
        fs::write(a.root.join(format!("{}.zip", p.hash)), b"invalid").unwrap();
        assert!(a.confirm(&p.token, &p.hash).is_err());
        a.cancel(&p.token).unwrap();
        fs::write(a.root.join("active"), b"invalid").unwrap();
        assert!(a.current().is_err());
        a.reset().unwrap();
        assert_eq!(a.current().unwrap().1, Design::default());
    }

    #[test]
    fn css_sharing_and_partial_revisions_follow_unmodified_default_templates() {
        let dir = tempfile::tempdir().unwrap();
        let source = dir.path().join("shared.css");
        let destination = dir.path().join("received.CSS");
        let custom = include_str!("../examples/study.css");
        fs::write(&source, custom).unwrap();
        let mut design = Design::import(&source).unwrap();
        design.export_new(&destination).unwrap();
        assert_eq!(fs::read_to_string(&destination).unwrap(), custom);
        assert_eq!(Design::import(&destination).unwrap(), design);
        let profile = Profile::create(dir.path(), Uuid::new_v4()).unwrap();
        let pending = profile.preview(STANDARD, &design).unwrap();
        let path = profile.root.join(format!("{}.zip", pending.hash));
        let archive = ZipArchive::new(File::open(&path).unwrap()).unwrap();
        assert_eq!(archive.file_names().collect::<Vec<_>>(), ["palette.css"]);
        assert_eq!(profile.load(&pending.hash).unwrap(), design);
        let draft = profile.draft().unwrap();
        fs::remove_file(draft.join("shell/layout.html")).unwrap();
        fs::remove_file(draft.join("palette.css")).unwrap();
        assert_eq!(profile.read_draft().unwrap(), Design::default());
        design
            .replace("directory/style.css", "main {gap:2px;}".into())
            .unwrap();
        assert!(design.export(&destination).is_err());
        assert_eq!(fs::read_to_string(&destination).unwrap(), custom);
        fs::write(&source, "a{background:url(https://example.org)}").unwrap();
        assert!(Design::import(&source).is_err());
    }

    #[test]
    fn draft_and_zip_keep_exact_text_for_all_roles() {
        let tmp = tempfile::tempdir().unwrap();
        let a = Profile::create(tmp.path(), Uuid::new_v4()).unwrap();
        let folder = a.draft().unwrap();
        let mut design = Design::default();
        for (name, src) in Design::default().files() {
            let edited = format!("{src}\n  \n");
            fs::write(folder.join(&name), &edited).unwrap();
            design.replace(&name, edited).unwrap();
        }
        assert_eq!(design, a.read_draft().unwrap());
        let zip = tmp.path().join("theme.zip");
        design.export(&zip).unwrap();
        assert_eq!(design, Design::import(&zip).unwrap());
        fs::write(folder.join("agent/style.css"), "@import 'abc';").unwrap();
        assert!(a.read_draft().is_err());
        assert_eq!(Design::default(), a.current().unwrap().1);
        assert!(design.replace("../../tmp/invalid", String::new()).is_err());
        for name in [
            "../outside",
            "shell/theme.js",
            r"directory\layout.html",
            "/tmp/external",
        ] {
            let mut writer = ZipWriter::new(File::create(&zip).unwrap());
            writer
                .start_file(name, SimpleFileOptions::default())
                .unwrap();
            writer.finish().unwrap();
            assert!(Design::import(&zip).is_err());
        }
        #[cfg(unix)]
        {
            fs::remove_file(folder.join("agent/style.css")).unwrap();
            std::os::unix::fs::symlink(folder.join("palette.css"), folder.join("agent/style.css"))
                .unwrap();
            assert!(a.read_draft().is_err());
        }
    }
}
