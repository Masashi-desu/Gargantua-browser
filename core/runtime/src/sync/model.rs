//! This is the complete allow-list for the cloud format. Do not serialize a
//! database row, profile.settings dictionary, session or DashboardDefinition.
use super::*;
use base64::{Engine as _, engine::general_purpose::STANDARD};
use serde::Deserialize;
use std::collections::BTreeSet;

#[derive(Clone, Copy, Debug, Deserialize, Serialize, PartialEq, Eq, PartialOrd, Ord)]
#[serde(rename_all = "camelCase")]
pub(super) enum Kind {
    Profile,
    Settings,
    Bookmarks,
    Favorites,
    History,
    Tabs,
    Home,
}

pub(super) type Sections = BTreeSet<Kind>;

#[derive(Clone, Copy, Debug, Deserialize, Serialize, PartialEq, Eq, PartialOrd, Ord)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub(super) struct Key {
    pub kind: Kind,
    pub profile: Uuid,
    pub id: Uuid,
}
impl Key {
    pub fn new(kind: Kind, profile: Uuid, id: Uuid) -> Self {
        Self { kind, profile, id }
    }
    pub fn profile(id: Uuid) -> Self {
        Self::new(Kind::Profile, id, id)
    }
    pub fn removable(self) -> bool {
        matches!(self.kind, Kind::Home | Kind::Tabs)
    }
}
#[derive(Clone, Copy, Debug, Deserialize, Serialize, PartialEq, Eq, PartialOrd, Ord)]
#[serde(deny_unknown_fields)]
pub(super) struct Stamp {
    pub clock: u64,
    pub author: Uuid,
}
#[derive(Clone, Debug, Deserialize, Serialize)]
#[serde(deny_unknown_fields)]
pub(super) struct Record {
    pub key: Key,
    pub stamp: Stamp,
    pub data: Option<Body>,
}
impl Record {
    pub fn validate(&self) -> Result<()> {
        let k = self.key;
        if k.id.is_nil()
            || k.profile.is_nil()
            || self.stamp.author.is_nil()
            || !(1..=MAX_SAFE_INTEGER).contains(&self.stamp.clock)
            || (matches!(k.kind, Kind::Profile | Kind::Settings | Kind::Home) && k.profile != k.id)
            || (k.kind == Kind::Tabs && self.stamp.author != k.id)
        {
            return Err(invalid());
        }
        let Some(content) = &self.data else {
            if k.kind == Kind::Settings {
                return Err(invalid());
            }
            return Ok(());
        };
        let valid = match (k.kind, content) {
            (Kind::Profile, Body::Profile(p)) => p.valid(),
            (Kind::Settings, Body::Settings(p)) => {
                [WEBKIT, CHROMIUM, GECKO].contains(&p.engine.as_str())
            }
            (Kind::History, Body::History(h)) => {
                h.profile == k.profile && h.id == k.id && h.tab.is_none() && visit_allowed(h)
            }
            (Kind::Favorites, Body::Favorites(f)) => {
                f.profile_id == k.profile && f.id == k.id && f.valid()
            }
            (Kind::Bookmarks, Body::Bookmarks(b)) => {
                b.id == k.id && b.profile == k.profile && bookmark_allowed(b)
            }
            (Kind::Tabs, Body::Tabs(g)) => g.valid(),
            (Kind::Home, Body::Home(h)) => h.valid(),
            _ => false,
        };
        if valid { Ok(()) } else { Err(invalid()) }
    }
}

#[derive(Clone, Debug, Deserialize, Serialize)]
#[serde(
    rename_all = "camelCase",
    tag = "type",
    content = "content",
    deny_unknown_fields
)]
pub(super) enum Body {
    Profile(Identity),
    Settings(Preferences),
    History(Visit),
    Bookmarks(Bookmark),
    Favorites(Favorite),
    Tabs(Group),
    Home(Home),
}
impl Body {
    pub fn fingerprint(&self) -> Result<String> {
        Ok(crypto::digest(&serde_json::to_vec(self)?))
    }
}

#[derive(Clone, Debug, Deserialize, Serialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub(super) struct Identity {
    pub name: String,
    pub created_at: f64,
    pub appearance: Appearance,
}
#[derive(Clone, Debug, Deserialize, Serialize)]
pub(super) struct Appearance {
    avatar: Avatar,
    theme: Theme,
}
#[derive(Clone, Debug, Deserialize, Serialize)]
#[serde(rename_all = "camelCase")]
struct Avatar {
    kind: String,
    color_hex: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    image_data: Option<String>,
}
#[derive(Clone, Debug, Deserialize, Serialize)]
struct Theme {
    identifier: String,
    colors: Vec<String>,
}
fn color(s: &str) -> bool {
    matches!(s.len(), 7 | 9) && s.starts_with('#') && s[1..].bytes().all(|b| b.is_ascii_hexdigit())
}
fn label(s: &str, max: usize) -> bool {
    !s.trim().is_empty() && s.len() <= max && !s.contains('\0')
}
const MAX_TITLE: usize = 16_384;

fn title(s: &str) -> bool {
    s.len() <= MAX_TITLE && !s.contains('\0')
}

// A locally valid page title may be longer than the portable format.
// Normalize the projection only, before hashing, without relaxing wire validation.
pub(super) fn project_title(mut text: String) -> String {
    text.retain(|c| c != '\0');
    if text.len() > MAX_TITLE {
        let mut end = MAX_TITLE;
        while !text.is_char_boundary(end) {
            end -= 1;
        }
        text.truncate(end);
    }
    text
}
fn timestamp(t: f64) -> bool {
    t.is_finite() && t.abs() < 8_640_000_000_000_000.0
}
impl Identity {
    pub fn project(p: &Profile) -> Result<Self> {
        let default = || {
            decode::<Appearance>(&json!({
                "theme":{"identifier":"graphite","colors":["#505154","#A8C5F4","#85868A"]},
                "avatar":{"kind":"color","colorHex":"#3D8B63"}
            }))
        };
        let mut item = Self {
            name: p.name.clone(),
            created_at: p.created_at,
            appearance: decode(&p.appearance).or_else(|_| default())?,
        };
        // A color avatar can retain a previously selected photo in local
        // storage. Its bytes are not part of the visible profile.
        if item.appearance.avatar.kind != "image" {
            item.appearance.avatar.image_data = None;
        }
        if !item.valid() {
            item.appearance = default()?;
        }
        Ok(item)
    }
    fn valid(&self) -> bool {
        let a = &self.appearance.avatar;
        let t = &self.appearance.theme;
        label(&self.name, 1024)
            && timestamp(self.created_at)
            && matches!(
                (a.kind.as_str(), a.image_data.is_some()),
                ("color", false) | ("image", true)
            )
            && color(&a.color_hex)
            && label(&t.identifier, 128)
            && t.colors.len() == 3
            && t.colors.iter().all(|c| color(c))
            && a.image_data.as_ref().is_none_or(|encoded| {
                if encoded.len() > 2_000_000 {
                    return false;
                }
                let Ok(bytes) = STANDARD.decode(encoded) else {
                    return false;
                };
                bytes.starts_with(b"\x89PNG\r\n\x1a\n\x00\x00\x00\rIHDR")
                    && bytes.len() >= 24
                    && bytes[16..24]
                        .as_chunks::<4>()
                        .0
                        .iter()
                        .all(|&n| (1..=2048).contains(&u32::from_be_bytes(n)))
            })
    }
}

/// The list is intentionally explicit. Browser permissions, extension enablement,
/// developer tools, network credentials and arbitrary JSON stay on the device.
#[derive(Clone, Debug, Deserialize, Serialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub(super) struct Preferences {
    pub engine: String,
    pub web_kit_scripts: bool,
    pub link_previews: bool,
    pub media_autoplay: bool,
    pub chrome_scripts: bool,
    pub images: bool,
    pub local_storage: bool,
    pub gecko_scripts: bool,
}
impl Preferences {
    pub fn project(p: &Profile, engine: String) -> Self {
        let b = p.other.get("browserSettings").unwrap_or(&Value::Null);
        let w = &b["webKit"];
        let c = &b["chrome"];
        Self {
            engine,
            web_kit_scripts: w["javaScriptEnabled"].as_bool().unwrap_or(true),
            link_previews: w["linkPreviewsEnabled"].as_bool().unwrap_or(true),
            media_autoplay: w["mediaAutoplayEnabled"].as_bool().unwrap_or(false),
            chrome_scripts: c["javaScriptEnabled"].as_bool().unwrap_or(true),
            images: c["imagesEnabled"].as_bool().unwrap_or(true),
            local_storage: c["localStorageEnabled"].as_bool().unwrap_or(true),
            gecko_scripts: p
                .settings
                .get("javascript")
                .and_then(Value::as_bool)
                .unwrap_or(true),
        }
    }
    pub fn apply(&self, p: &mut Profile) {
        let b = p.other.get("browserSettings").unwrap_or(&Value::Null);
        let local = |engine: &str, key: &str| b[engine][key].as_bool().unwrap_or(true);
        let value = json!({
            "webKit":{"javaScriptEnabled":self.web_kit_scripts,"linkPreviewsEnabled":self.link_previews,
                "mediaAutoplayEnabled":self.media_autoplay,"developerToolsEnabled":local("webKit","developerToolsEnabled"),
                "extensionsEnabled":local("webKit","extensionsEnabled")},
            "chrome":{"javaScriptEnabled":self.chrome_scripts,"imagesEnabled":self.images,
                "localStorageEnabled":self.local_storage,"developerToolsEnabled":local("chrome","developerToolsEnabled"),
                "extensionsEnabled":local("chrome","extensionsEnabled")}
        });
        p.other.insert("browserSettings".into(), value);
        p.settings
            .insert("javascript".into(), json!(self.gecko_scripts));
    }
}

#[derive(Clone, Debug, Deserialize, Serialize)]
#[serde(rename_all = "camelCase")]
pub(super) struct Favorite {
    pub id: Uuid,
    #[serde(rename = "profileID")]
    pub profile_id: Uuid,
    pub title: String,
    pub url: String,
    pub sort_order: i64,
    pub created_at: f64,
    pub updated_at: f64,
}
impl Favorite {
    pub fn valid(&self) -> bool {
        domain::shareable_url(&self.url)
            && title(&self.title)
            && timestamp(self.created_at)
            && timestamp(self.updated_at)
    }
}
pub(super) fn visit_allowed(h: &Visit) -> bool {
    // Some engines label form submissions or unknown requests as "link".
    // A standalone history import has no tab or engine replay classification.
    (h.replay_safety == Some(Replay::SafeGet) || (h.tab.is_none() && h.replay_safety.is_none()))
        && timestamp(h.visited_at)
        && title(&h.title)
        && matches!(
            h.transition.as_str(),
            "link" | "typed" | "reload" | "redirect" | "historyNavigation" | "external"
        )
        && domain::shareable_url(&h.url)
}
pub(super) fn bookmark_allowed(b: &Bookmark) -> bool {
    matches!(b.root.as_str(), "bar" | "other")
        && title(&b.title)
        && timestamp(b.created_at)
        && timestamp(b.updated_at)
        && b.url.as_deref().is_none_or(domain::shareable_url)
}

#[derive(Clone, Debug, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub(super) struct SharedTab {
    pub id: Uuid,
    pub title: String,
    pub url: String,
    pub selected: bool,
    pub pinned: bool,
    pub updated_at: f64,
}
#[derive(Clone, Debug, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
pub(super) struct Group {
    pub device_name: String,
    pub tabs: Vec<SharedTab>,
}
impl Group {
    fn valid(&self) -> bool {
        let mut seen = BTreeSet::new();
        label(&self.device_name, 160)
            && self.tabs.len() <= 4096
            && self.tabs.iter().all(|t| {
                !t.id.is_nil()
                    && seen.insert(t.id)
                    && title(&t.title)
                    && timestamp(t.updated_at)
                    && domain::shareable_url(&t.url)
            })
    }
}

#[derive(Clone, Debug, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub(super) struct Home {
    pub name: String,
    pub files: BTreeMap<String, String>,
}
impl Home {
    // Code is inert until explicitly reviewed on the destination. Only public
    // static assets belong in this format. No dotfiles, private keys or links.
    pub fn valid(&self) -> bool {
        if !label(&self.name, 160)
            || self.files.len() > 512
            || !self.files.contains_key("index.html")
        {
            return false;
        }
        let mut names = BTreeSet::new();
        let mut total = 0;
        self.files.iter().all(|(path, body)| {
            let lower = path.to_lowercase();
            if path.len() > 512
                || path.contains(['\\', ':', '\0'])
                || path.chars().any(char::is_control)
                || path
                    .split('/')
                    .any(|p| p.is_empty() || p.starts_with('.') || p.ends_with([' ', '.']))
                || !matches!(
                    lower.rsplit('.').next(),
                    Some(
                        "html"
                            | "htm"
                            | "css"
                            | "js"
                            | "mjs"
                            | "json"
                            | "svg"
                            | "png"
                            | "jpg"
                            | "jpeg"
                            | "webp"
                            | "gif"
                            | "ico"
                            | "avif"
                            | "woff"
                            | "woff2"
                            | "ttf"
                            | "otf"
                    )
                )
                || !names.insert(lower)
                || body.len() > 12 * 1024 * 1024
            {
                return false;
            }
            let Ok(bytes) = STANDARD.decode(body) else {
                return false;
            };
            total += bytes.len();
            total <= 8 * 1024 * 1024
        })
    }
}
