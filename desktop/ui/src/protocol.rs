//! The native host publishes a snapshot. A webview receives only its own
//! slice. It never gets native handles, arbitrary file paths as operations,
//! permission challenges, browser cookies or an all-purpose RPC method.
use crate::{Result, Role};
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use uuid::Uuid;

#[derive(Default, Debug, Clone, Deserialize, Serialize, PartialEq)]
#[serde(default)]
pub(crate) struct Tab {
    pub id: String,
    pub window: String,
    pub title: String,
    pub kind: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub favicon: Option<String>,
    // A tab can leave an internal screen and later open it again under the
    // same tab ID. Do not revive the old screen's unsaved state in that case.
    #[serde(skip)]
    pub view: Uuid,
}

#[derive(Debug, Clone, Deserialize, Serialize, PartialEq)]
pub(crate) struct Choice {
    pub id: String,
    pub title: String,
}

#[derive(Debug, Clone, Deserialize, Serialize, PartialEq)]
#[serde(rename_all = "camelCase")]
pub(crate) struct ProfileAvatar {
    pub color_hex: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub image_data: Option<String>,
}

/// These labels and the request ID stay in the protected native menu. No
/// role projection includes the list of destinations for an external link.
#[derive(Debug, Clone, Deserialize, Serialize, PartialEq)]
pub(crate) struct ProfileMenu {
    pub request: String,
    pub origin: String,
    pub choices: Vec<Choice>,
}

#[derive(Default, Debug, Clone, Deserialize, Serialize, PartialEq)]
#[serde(default, rename_all = "camelCase")]
pub(crate) struct Snapshot {
    pub profile: String,
    pub profile_name: String,
    pub profile_avatar: Option<ProfileAvatar>,
    pub profile_menu: Option<ProfileMenu>,
    pub private: bool,
    pub mode: String,
    pub selected: String,
    pub tabs: Vec<Tab>,
    pub can_back: bool,
    pub can_forward: bool,
    pub loading: bool,
    pub engine: String,
    pub switching: String,
    pub engines: Vec<Choice>,
    pub can_agent: bool,
    pub status: String,
    pub home: bool,
    pub page_fullscreen: bool,
    pub window_controls: WindowControls,
    pub agent: Value,
    pub directory: Value,
    pub settings: Value,
}

impl Snapshot {
    pub fn track_views(&mut self, previous: &Self) {
        let views: std::collections::HashMap<_, _> = previous
            .tabs
            .iter()
            .map(|tab| ((&tab.id, &tab.kind), tab.view))
            .collect();
        for tab in &mut self.tabs {
            if matches!(tab.kind.as_str(), "agent" | "settings" | "directory") {
                tab.view = views
                    .get(&(&tab.id, &tab.kind))
                    .copied()
                    .unwrap_or_else(Uuid::new_v4);
            }
        }
    }

    /// Validate the entire displayed order, then forward the owning window's order.
    pub fn tab_move(&self, a: &Action) -> Option<Action> {
        if !self.tabs.iter().map(|t| &t.id).eq(&a.order) {
            return None;
        }
        let from = self.tabs.iter().position(|t| t.id == a.id)?;
        let tab = &self.tabs[from];
        let mut tabs = self.tabs.clone();
        tabs.remove(from);
        let to = if a.before.is_empty() {
            tabs.len()
        } else {
            tabs.iter().position(|t| t.id == a.before)?
        };
        let crossed = &tabs[from.min(to)..from.max(to)];
        if tab.window.is_empty() || crossed.iter().any(|t| t.window != tab.window) {
            return None;
        }
        Some(Action {
            kind: "reorder".into(),
            id: a.id.clone(),
            before: tabs[to..]
                .iter()
                .find(|t| t.window == tab.window)
                .map(|t| t.id.clone())
                .unwrap_or_default(),
            order: self
                .tabs
                .iter()
                .filter(|t| t.window == tab.window)
                .map(|t| t.id.clone())
                .collect(),
            ..Default::default()
        })
    }

    fn selected_settings(&self) -> bool {
        self.tabs
            .iter()
            .any(|tab| tab.id == self.selected && tab.kind == "settings")
    }

    pub fn profile_id(&self) -> Option<Uuid> {
        if self.private {
            return None;
        }
        Uuid::try_parse(&self.profile).ok()
    }

    pub fn internal(&self) -> Option<Role> {
        match self.mode.as_str() {
            "agent" if self.profile_id().is_some() && self.can_agent => Some(Role::Agent),
            "directory" => Some(Role::Directory),
            "settings" if self.profile_id().is_some() => Some(Role::Settings),
            "settings"
                if self.private
                    && self.selected_settings()
                    && self.settings["localOnly"] == true =>
            {
                Some(Role::Settings)
            }
            _ => None,
        }
    }

    pub fn native(&self) -> bool {
        self.mode != "browser" && self.internal().is_none()
    }

    pub fn data(&self, role: Role) -> Value {
        let avatar = self.profile_avatar.as_ref().filter(|_| !self.private);
        match role {
            Role::Shell => json!({"tabs":self.tabs,"selected":self.selected,"mode":self.mode,
                "profileName":self.profile_name,"profileAvatar":avatar,"private":self.private,"canBack":self.can_back,
                "canForward":self.can_forward,"loading":self.loading,"engine":self.engine,"switching":self.switching,
                "engines":self.engines,"canAgent":self.can_agent && self.profile_id().is_some(),
                "status":self.status,"home":self.home}),
            Role::Settings if self.private => {
                json!({"private":true,"preferences":{"showHidden":self.settings["showHidden"] == true}})
            }
            Role::Settings => {
                json!({"profileName":self.profile_name,"profileAvatar":avatar,"profile":self.profile,"preferences":self.settings})
            }
            Role::Directory => {
                let mut directory = self.directory.clone();
                directory["tab"] = json!(self.selected);
                directory
            }
            Role::Agent => self.agent.clone(),
        }
    }

    pub fn changed_context(&self, other: &Self) -> bool {
        self.profile != other.profile
            || self.profile_menu != other.profile_menu
            || self.private != other.private
            || self.mode != other.mode
            || self.page_fullscreen != other.page_fullscreen
            || self.selected != other.selected
            || self.settings["page"] != other.settings["page"]
            || self.directory["revision"] != other.directory["revision"]
            || self.agent["session"] != other.agent["session"]
    }

    // Only the active host-supplied controls have an action. The HTML can
    // place a group but cannot supply an action, option, target or prompt.
    fn setting(&self, a: &Action) -> Option<(&Value, &Value, &Value)> {
        if self.private
            || self.internal() != Some(Role::Settings)
            || !self.selected_settings()
            || self.settings["page"].as_str()?.is_empty()
            || a.revision.is_empty()
            || self.settings["revision"] != a.revision
            || a.id.is_empty()
        {
            return None;
        }
        let mut controls = self.settings["groups"]
            .as_array()?
            .iter()
            .flat_map(|group| {
                group["items"]
                    .as_array()
                    .into_iter()
                    .flatten()
                    .map(move |row| (group, row))
            })
            .flat_map(|(group, row)| {
                row["controls"]
                    .as_array()
                    .into_iter()
                    .flatten()
                    .map(move |control| (group, row, control))
            })
            .filter(|(_, _, control)| control["id"] == a.id);
        let (group, row, c) = controls.next()?;
        if controls.next().is_some() || c["disabled"] == true {
            return None;
        }
        if !a.fields.is_empty() && c["kind"] != "form" {
            return None;
        }
        let valid = match c["kind"].as_str()? {
            "form" => {
                let inputs = c["inputs"].as_array()?;
                a.value.is_empty()
                    && (1..=12).contains(&inputs.len())
                    && inputs.len() == a.fields.len()
                    && inputs.iter().zip(&a.fields).all(|(field, value)| {
                        if field["required"] == true && value.trim().is_empty() {
                            return false;
                        }
                        match field["kind"].as_str() {
                            Some("color") => {
                                value.len() == 7
                                    && value.starts_with('#')
                                    && value[1..].bytes().all(|b| b.is_ascii_hexdigit())
                            }
                            Some("select") => field["options"].as_array().is_some_and(|options| {
                                options
                                    .iter()
                                    .any(|o| o["id"] == *value && o["disabled"] != true)
                            }),
                            Some("text") => {
                                value.len() <= 4096 && !value.chars().any(char::is_control)
                            }
                            _ => false,
                        }
                    })
            }
            "select" => c["options"]
                .as_array()?
                .iter()
                .any(|o| o["id"] == a.value && o["disabled"] != true),
            "search" => a.value.len() <= 512 && !a.value.chars().any(char::is_control),
            "text" => a.value.len() <= 4096 && !a.value.chars().any(char::is_control),
            "multiline" => {
                a.value.len() <= 8192
                    && a.value
                        .chars()
                        .all(|ch| !ch.is_control() || matches!(ch, '\n' | '\t'))
            }
            "toggle" => c["active"].is_boolean() && a.value.is_empty(),
            "action" | "primary" | "danger" | "link" | "secure" => a.value.is_empty(),
            _ => false,
        };
        valid.then_some((group, row, c))
    }

    /// The OS confirmation identifies the host's target even when CSS has
    /// obscured or rearranged labels. Never take prompt text from the DOM.
    pub fn settings_prompt(&self, a: &Action, custom: bool) -> Result<Option<String>> {
        if a.kind == "toggleHidden" && custom {
            return Ok(Some(
                if self.settings["showHidden"] == true {
                    "隠しファイルを非表示にします。"
                } else {
                    "隠しファイルを表示します。"
                }
                .into(),
            ));
        }
        if a.kind != "setting" {
            return Ok(None);
        }
        let (group, row, c) = self.setting(a).ok_or("項目を再選択してください")?;
        if let Some(question) = c["confirm"].as_str() {
            return Ok(Some(question.to_owned()));
        }
        let kind = c["kind"].as_str().unwrap_or_default();
        if kind != "danger" && (!custom || matches!(kind, "link" | "secure" | "search")) {
            return Ok(None);
        }
        let mut path: Vec<_> = [&self.settings, group, row, c]
            .into_iter()
            .filter_map(|v| v["title"].as_str())
            .filter(|t| !t.is_empty())
            .collect();
        path.dedup();
        let mut prompt = path.join(" › ");
        let choice = |field: &Value, value: &str| -> String {
            let text = field["options"]
                .as_array()
                .and_then(|options| options.iter().find(|opt| opt["id"] == value))
                .and_then(|opt| opt["title"].as_str())
                .unwrap_or(value);
            let mut result: String = text
                .split_whitespace()
                .collect::<Vec<_>>()
                .join(" ")
                .chars()
                .take(100)
                .collect();
            if text.chars().count() > 100 {
                result.push('…');
            }
            result
        };
        match kind {
            "toggle" => prompt.push_str(if c["active"] == true {
                "をオフにします。"
            } else {
                "をオンにします。"
            }),
            "select" | "text" | "multiline" => {
                prompt.push_str(&format!("\n{}", choice(c, &a.value)))
            }
            "form" => {
                for (input, value) in c["inputs"].as_array().into_iter().flatten().zip(&a.fields) {
                    prompt.push_str(&format!(
                        "\n{}　{}",
                        input["title"].as_str().unwrap_or_default(),
                        choice(input, value)
                    ));
                }
            }
            _ => {}
        }
        Ok(Some(prompt))
    }

    pub fn authorize(&self, source: Role, a: &Action) -> Result<()> {
        if self.native() || (source != Role::Shell && self.internal() != Some(source)) {
            return Err("対象の画面は閉じられました".into());
        }
        if source == Role::Agent && self.agent["session"].as_str().is_none_or(str::is_empty) {
            return Err("会話の対象が変更されました".into());
        }
        let tab = self.tabs.iter().find(|t| t.id == a.id);
        let has = |items: &Value| {
            items
                .as_array()
                .is_some_and(|rows| rows.iter().any(|row| row["id"] == a.id))
        };
        let ok = match (source, a.kind.as_str()) {
            (Role::Shell, "select" | "close") => tab.is_some(),
            (Role::Shell, "reorder") => self.tab_move(a).is_some(),
            (Role::Shell, "toggleTabs") => true,
            (Role::Shell, "back") => self.can_back,
            (Role::Shell, "forward") => self.can_forward,
            (Role::Shell, "cancelSwitch") => {
                self.mode == "browser" && !a.id.is_empty() && self.switching == a.id
            }
            (Role::Shell, "engine") => {
                self.mode == "browser"
                    && self.switching.is_empty()
                    && self.engines.len() > 1
                    && !a.id.is_empty()
                    && self.engine != a.id
                    && self.engines.iter().any(|engine| engine.id == a.id)
            }
            (Role::Shell, "agent") => self.can_agent && self.profile_id().is_some(),
            (
                Role::Shell,
                "newTab" | "settings" | "profile" | "directory" | "reload" | "address",
            ) => true,
            (Role::Agent, "send") => {
                self.agent["canSend"] == true
                    && !a.value.trim().is_empty()
                    && a.value.len() <= 64 * 1024
                    && !a.value.contains('\0')
            }
            (Role::Agent, "stop") => self.agent["canStop"] == true,
            (Role::Agent, "conversation") => has(&self.agent["items"]),
            (Role::Agent, "chooseModel") => {
                self.agent["canChooseModel"] == true && has(&self.agent["models"])
            }
            (Role::Agent, "chooseProvider") => {
                self.agent["canChooseProvider"] == true
                    && !a.id.is_empty()
                    && self.agent["provider"] != a.id
                    && has(&self.agent["providers"])
            }
            (Role::Agent, "loadMore") => self.agent["canLoadMore"] == true,
            (Role::Agent, "loadEarlier") => self.agent["canLoadEarlier"] == true,
            (Role::Agent, "reviewApproval") => self.agent["canReviewApproval"] == true,
            (Role::Agent, "newConversation" | "manageAgent" | "refreshAgent") => true,
            (Role::Directory, "detail") => self.directory["hasDetail"] == true,
            (Role::Directory, "entry" | "entryMenu") => has(&self.directory["items"]),
            (Role::Directory, "crumb" | "crumbMenu") => has(&self.directory["crumbs"]),
            (Role::Directory, "parent") => self.directory["canParent"] == true,
            (Role::Settings, kind) if self.private => {
                kind == "toggleHidden" || (kind == "close" && a.id == self.selected)
            }
            (Role::Settings, "setting") => self.setting(a).is_some(),
            (Role::Settings, "section") => {
                self.settings["page"] != a.id && has(&self.settings["sections"])
            }
            (Role::Settings, "overview") => self.settings["page"].is_string(),
            (Role::Settings, _) if self.settings["page"] != "design" => false,
            (Role::Settings, "appearance") => crate::Appearance::parse(&a.id).is_ok(),
            (Role::Settings, "preview") => {
                a.id.is_empty()
                    && (a.value.is_empty()
                        || (a.value.split_whitespace().count() == 6
                            && crate::palette::valid_colors(&a.value)))
            }
            (
                Role::Settings,
                "clearPalette" | "reset" | "draft" | "rollback" | "import" | "export" | "review",
            ) => true,
            _ => false,
        };
        ok.then_some(())
            .ok_or_else(|| "画面の状態が変わったか、この操作は許可されていません".into())
    }
}

#[derive(Default, Debug, Deserialize)]
#[serde(default, deny_unknown_fields)]
pub(crate) struct Action {
    pub kind: String,
    pub id: String,
    pub value: String,
    pub before: String,
    pub order: Vec<String>,
    pub epoch: u64,
    pub revision: String,
    pub fields: Vec<String>,
}

impl Action {
    /// Copy only fields defined for the specific action. Sources cannot add
    /// an arbitrary RPC payload to an otherwise valid action.
    pub fn event(&self, s: &Snapshot) -> Value {
        let mut event = json!({"kind":self.kind,"profile":s.profile,"selected":s.selected});
        match self.kind.as_str() {
            "select" | "close" | "engine" | "cancelSwitch" | "section" => {
                event["id"] = json!(self.id)
            }
            "setting" => {
                event["id"] = json!(self.id);
                event["value"] = json!(self.value);
                event["revision"] = s.settings["revision"].clone();
                if !self.fields.is_empty() {
                    event["fields"] = json!(&self.fields);
                }
            }
            "entry" | "entryMenu" | "crumb" | "crumbMenu" | "detail" => {
                event["id"] = json!(self.id);
                event["revision"] = s.directory["revision"].clone();
            }
            "chooseModel" | "chooseProvider" | "conversation" => {
                event["session"] = s.agent["session"].clone();
                event["id"] = json!(self.id);
            }
            "send" | "stop" | "newConversation" | "refreshAgent" | "manageAgent" | "loadMore"
            | "loadEarlier" | "reviewApproval" => {
                event["session"] = s.agent["session"].clone();
                if self.kind == "send" {
                    event["value"] = json!(self.value)
                }
            }
            "reorder" => {
                event["id"] = json!(self.id);
                event["before"] = json!(self.before);
                event["order"] = json!(self.order);
            }
            _ => {}
        }
        if matches!(
            self.kind.as_str(),
            "setting" | "section" | "overview" | "toggleHidden"
        ) {
            event["page"] = s.settings["page"].clone();
        }
        event
    }
}

#[derive(Clone, Copy, Debug, Default, Serialize, Deserialize, PartialEq)]
pub(crate) struct BoxRect {
    pub x: f64,
    pub y: f64,
    pub width: f64,
    pub height: f64,
}

impl BoxRect {
    fn fits(self, viewport: &Self, w: f64, h: f64) -> bool {
        self.x >= -0.5
            && self.y >= -0.5
            && self.width >= w
            && self.height >= h
            && self.x + self.width <= viewport.width + 0.5
            && self.y + self.height <= viewport.height + 0.5
    }
    fn overlaps(self, other: &Self) -> bool {
        self.x < other.x + other.width - 0.5
            && self.x + self.width > other.x + 0.5
            && self.y < other.y + other.height - 0.5
            && self.y + self.height > other.y + 0.5
    }
}

/// Reserved area in logical pixels, supplied by the host, never the design.
/// macOS publishes AppKit's button extents. On the other desktops the
/// bundled title controls are outside the editable component tree.
#[derive(Clone, Copy, Debug, Serialize, Deserialize, PartialEq)]
pub(crate) struct WindowControls {
    pub left: f64,
    pub right: f64,
    pub height: f64,
}

impl Default for WindowControls {
    fn default() -> Self {
        if cfg!(target_os = "macos") {
            Self {
                left: 84.,
                right: 0.,
                height: 48.,
            }
        } else {
            Self {
                left: 0.,
                right: 172.,
                height: 48.,
            }
        }
    }
}

// The native macOS launcher receives only opaque color components from
// the shell, never arbitrary CSS, HTML, or a document URL.
#[derive(Clone, Debug, Serialize, Deserialize, PartialEq)]
#[serde(deny_unknown_fields)]
pub(crate) struct LauncherColors {
    dark: bool,
    accent: Option<[u8; 3]>,
    surface: Option<[u8; 3]>,
    text: Option<[u8; 3]>,
}

#[derive(Clone, Debug, Default, Serialize, Deserialize, PartialEq)]
#[serde(rename_all = "camelCase")]
pub(crate) struct Geometry {
    pub launcher: Option<LauncherColors>,
    pub separate: bool,
    pub controls: Vec<BoxRect>,
    pub address_color: Option<[u8; 3]>,
    pub viewport: BoxRect,
    pub content: BoxRect,
    pub address: BoxRect,
    pub tabs: BoxRect,
    pub settings: BoxRect,
    #[serde(default)]
    pub tabs_hidden: bool,
    pub tab_toggle: Option<BoxRect>,
}

impl Geometry {
    // Only an opaque RGB triplet crosses the native input boundary. Keep the
    // foreground under application control, choosing the higher contrast.
    pub fn dark_address(&self) -> bool {
        let Some([r, g, b]) = self.address_color else {
            return false;
        };
        let linear = |value: u8| {
            let c = f64::from(value) / 255.;
            if c <= 0.04045 {
                c / 12.92
            } else {
                ((c + 0.055) / 1.055).powf(2.4)
            }
        };
        let luminance = 0.2126 * linear(r) + 0.7152 * linear(g) + 0.0722 * linear(b);
        luminance + 0.05 < (1.05_f64 * 0.05).sqrt()
    }

    pub fn valid(&self, width: f64, height: f64, frame: WindowControls) -> bool {
        let v = &self.viewport;
        if (v.width - width).abs() > 2.0 || (v.height - height).abs() > 2.0 {
            return false;
        }
        let mut boxes = vec![(&self.content, 240., 140.), (&self.address, 112., 24.)];
        if let Some(toggle) = &self.tab_toggle {
            if self.controls.iter().any(|r| r.overlaps(toggle)) {
                return false;
            }
            boxes.push((toggle, 20., 20.));
        }
        if self.tabs_hidden {
            if self.tab_toggle.is_none() || self.tabs.width != 0. || self.tabs.height != 0. {
                return false;
            }
        } else {
            boxes.push((&self.tabs, 48., 22.));
        }
        if !self.tabs_hidden || self.settings.width != 0. || self.settings.height != 0. {
            boxes.push((&self.settings, 20., 20.));
        }
        let clear = |rect: &BoxRect| {
            rect.y >= frame.height - 0.5
                || (!self.separate
                    && rect.x >= frame.left - 0.5
                    && rect.x + rect.width <= v.width - frame.right + 0.5)
        };
        self.controls.len() <= Role::Shell.components().len()
            // A CSS layer cannot cover the native editor or a child webview.
            // Include visible notices as well as optional navigation controls.
            && self.controls.iter().all(|r| {
                clear(r) && !r.overlaps(&self.address) && !r.overlaps(&self.content)
            })
            && boxes.iter().enumerate().all(|(i, (r, w, h))| {
                r.fits(v, *w, *h) && clear(r) && boxes[..i].iter().all(|(s, _, _)| !r.overlaps(s))
            })
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    fn snapshot() -> Snapshot {
        serde_json::from_value(json!({
            "profile":Uuid::new_v4().to_string(),"mode":"directory","canAgent":true,
            "tabs":[{"id":"a","window":"1"},{"id":"b","window":"1"},{"id":"c","window":"2"}],
            "directory":{"items":[{"id":"1","name":"secret"}],"revision":11},
            "agent":{"canSend":true,"session":"id","messages":[{"text":"private text"}]}
        }))
        .unwrap()
    }
    #[test]
    fn favicon_is_optional_and_confined_to_the_shell() {
        let mut s = snapshot();
        s.tabs[0].favicon = Some("icon-png".into());
        let shell = s.data(Role::Shell);
        assert_eq!(shell["tabs"][0]["favicon"], "icon-png");
        assert!(shell["tabs"][1].get("favicon").is_none());
        for role in [Role::Settings, Role::Agent, Role::Directory] {
            assert!(!s.data(role).to_string().contains("icon-png"));
        }
        let mut next = s.clone();
        next.tabs[0].favicon = None;
        assert!(!s.changed_context(&next));
    }

    #[test]
    fn settings_forms_validate_every_field_and_stay_in_the_active_view() {
        let mut s = snapshot();
        s.mode = "settings".into();
        s.selected = "a".into();
        s.tabs[0].kind = "settings".into();
        s.settings = json!({"page":"profile","revision":"draft","groups":[{
            "items":[{"title":"profile-only", "controls":[
                {"kind":"form","id":"edit","inputs":[
                    {"kind":"text","required":true},{"kind":"color"},
                    {"kind":"select","options":[{"id":"one"},{"id":"two","disabled":true}]}
                ]},{"kind":"multiline","id":"rules"}
            ]}]
        }]});
        for role in [Role::Shell, Role::Agent, Role::Directory] {
            assert!(!s.data(role).to_string().contains("profile-only"));
        }
        let mut a = Action {
            kind: "setting".into(),
            id: "edit".into(),
            revision: "draft".into(),
            fields: vec!["日本語".into(), "#ABCd09".into(), "one".into()],
            ..Default::default()
        };
        assert!(s.authorize(Role::Settings, &a).is_ok());
        assert_eq!(a.event(&s)["fields"], json!(a.fields));
        assert_eq!(s.settings_prompt(&a, false).unwrap(), None);
        let prompt = s.settings_prompt(&a, true).unwrap().unwrap();
        assert!(
            prompt.contains("profile-only")
                && prompt.contains("日本語")
                && prompt.contains("#ABCd09")
        );
        s.settings["groups"][0]["items"][0]["controls"][0]["confirm"] = json!("host prompt");
        assert_eq!(
            s.settings_prompt(&a, false).unwrap().as_deref(),
            Some("host prompt")
        );
        for (i, invalid) in [
            (0, " "),
            (0, "a\nb"),
            (1, "#111"),
            (1, "#11abcz"),
            (2, "two"),
            (2, "other"),
        ] {
            let valid = std::mem::replace(&mut a.fields[i], invalid.into());
            assert!(s.authorize(Role::Settings, &a).is_err());
            assert!(s.settings_prompt(&a, true).is_err());
            a.fields[i] = valid;
        }
        a.fields.pop();
        assert!(s.authorize(Role::Settings, &a).is_err());
        a.fields.clear();
        a.id = "rules".into();
        a.value = "line\n日本語".into();
        assert!(s.authorize(Role::Settings, &a).is_ok());
        a.value = "x".repeat(8193);
        assert!(s.authorize(Role::Settings, &a).is_err());
        s.mode = "management".into();
        assert_ne!(s.internal(), Some(Role::Settings));
    }

    #[test]
    fn management_stays_in_settings_and_rejects_stale_controls() {
        let mut state = snapshot();
        state.selected = "a".into();
        state.tabs[0].kind = "settings".into();
        state.mode = "settings".into();
        state.settings = json!({"sections":[{"id":"bookmarks"}]});
        let mut action = Action {
            kind: "section".into(),
            id: "profile".into(),
            ..Default::default()
        };
        assert!(state.authorize(Role::Settings, &action).is_err());
        action.id = "bookmarks".into();
        assert!(state.authorize(Role::Settings, &action).is_ok());
        let mut page = state.clone();
        page.settings["page"] = json!("bookmarks");
        page.can_back = true;
        assert!(state.changed_context(&page));
        assert_eq!(page.internal(), Some(Role::Settings));
        assert!(!page.native());
        assert!(page.authorize(Role::Settings, &action).is_err());
        action.kind = "back".into();
        assert!(page.authorize(Role::Shell, &action).is_ok());
        assert!(page.authorize(Role::Settings, &action).is_err());
        let mut button = Action {
            kind: "setting".into(),
            id: "row".into(),
            revision: "32".into(),
            ..Default::default()
        };
        page.settings["groups"] = json!([{"items":[{"controls":[{"id":"row","kind":"select","options":[{"id":"ok"},{"id":"no","disabled":true}]}]}]}]);
        page.settings["revision"] = json!("32");
        for bad in ["", "no", "path", "javascript:1"] {
            button.value = bad.into();
            assert!(page.authorize(Role::Settings, &button).is_err());
        }
        button.value = "ok".into();
        assert!(page.authorize(Role::Settings, &button).is_ok());
        assert!(page.authorize(Role::Shell, &button).is_err());
        assert!(state.authorize(Role::Settings, &button).is_err());
        assert_eq!(button.event(&page)["page"], "bookmarks");
        for kind in ["preview", "reset", "toggleHidden", "advanced"] {
            let stale = Action {
                kind: kind.into(),
                ..Default::default()
            };
            assert!(page.authorize(Role::Settings, &stale).is_err());
        }
        let mut next = page.clone();
        next.settings["revision"] = json!("33");
        assert!(next.authorize(Role::Settings, &button).is_err());
        next.settings["page"] = json!("activity");
        assert!(page.changed_context(&next));
        page.private = true;
        assert!(page.authorize(Role::Shell, &action).is_err());
    }

    #[test]
    fn only_regular_shell_and_settings_receive_the_active_avatar() {
        let mut state = snapshot();
        let avatar = json!({"colorHex":"#123456","imageData":"profile-picture"});
        state.profile_avatar = Some(serde_json::from_value(avatar.clone()).unwrap());
        for role in [Role::Shell, Role::Settings] {
            assert_eq!(state.data(role)["profileAvatar"], avatar);
        }
        for role in [Role::Agent, Role::Directory] {
            assert!(state.data(role).get("profileAvatar").is_none());
        }
        state.private = true;
        for role in [Role::Shell, Role::Settings] {
            assert!(state.data(role)["profileAvatar"].is_null());
        }
    }

    #[test]
    fn external_link_and_private_profile_choices_never_reach_custom_documents() {
        let mut s = snapshot();
        s.profile_menu = Some(ProfileMenu {
            request: "request-secret".into(),
            origin: "https://other.invalid".into(),
            choices: vec![Choice {
                id: "dest-secret".into(),
                title: "other-private".into(),
            }],
        });
        for private in [false, true] {
            s.private = private;
            for role in crate::ROLES {
                let data = s.data(role).to_string();
                for field in [
                    "request-secret",
                    "other.invalid",
                    "dest-secret",
                    "other-private",
                ] {
                    assert!(!data.contains(field));
                }
                let event = Action {
                    kind: "chooseProfile".into(),
                    id: "dest-secret".into(),
                    ..Default::default()
                };
                assert!(s.authorize(role, &event).is_err());
            }
        }
    }

    #[test]
    fn engine_switch_uses_the_offered_identity_even_when_labels_match() {
        let mut s = snapshot();
        s.engines = ["engine-a", "engine-b"]
            .map(|id| Choice {
                id: id.into(),
                title: "閲覧用".into(),
            })
            .into();
        s.engine = "engine-a".into();
        let mut a = Action {
            kind: "engine".into(),
            id: "engine-b".into(),
            ..Default::default()
        };
        assert!(s.authorize(Role::Shell, &a).is_err());
        s.mode = "browser".into();
        assert!(s.authorize(Role::Shell, &a).is_ok());
        assert_eq!(a.event(&s)["id"], "engine-b");
        s.switching = "pending".into();
        assert!(s.authorize(Role::Shell, &a).is_err());
        s.switching.clear();
        for invalid in ["閲覧用", "engine-a", "", "engine-c"] {
            a.id = invalid.into();
            assert!(s.authorize(Role::Shell, &a).is_err());
        }
    }

    #[test]
    fn agent_controls_are_bound_to_the_session_and_cannot_answer_a_prompt() {
        let mut s = snapshot();
        s.mode = "agent".into();
        s.agent["providers"] = json!([{"id":"one"},{"id":"two"}]);
        s.agent["provider"] = json!("one");
        let mut a = Action {
            kind: "chooseProvider".into(),
            id: "two".into(),
            value: "accept".into(),
            ..Default::default()
        };
        assert!(s.authorize(Role::Agent, &a).is_err());
        s.agent["canChooseProvider"] = json!(true);
        assert!(s.authorize(Role::Agent, &a).is_ok());
        assert_eq!(a.event(&s)["session"], "id");
        assert_eq!(a.event(&s)["id"], "two");
        for id in ["one", "unknown", ""] {
            a.id = id.into();
            assert!(s.authorize(Role::Agent, &a).is_err());
        }
        a.id = "spoofed".into();
        for (kind, flag) in [
            ("loadMore", "canLoadMore"),
            ("loadEarlier", "canLoadEarlier"),
            ("reviewApproval", "canReviewApproval"),
        ] {
            a.kind = kind.into();
            assert!(s.authorize(Role::Agent, &a).is_err());
            s.agent[flag] = json!(true);
            assert!(s.authorize(Role::Agent, &a).is_ok());
            assert!(s.authorize(Role::Settings, &a).is_err());
            let event = a.event(&s);
            assert_eq!(event["session"], "id");
            assert!(event.get("id").is_none() && event.get("value").is_none());
        }
        a.kind = "accept".into();
        assert!(s.authorize(Role::Agent, &a).is_err());
        s.agent["session"] = Value::Null;
        a.kind = "reviewApproval".into();
        assert!(s.authorize(Role::Agent, &a).is_err());
    }

    #[test]
    fn model_choices_are_limited_to_the_eligible_agent_session() {
        let mut s = snapshot();
        s.mode = "agent".into();
        s.agent["models"] = json!([{"id":""},{"id":"one"}]);
        s.agent["canChooseModel"] = json!(true);
        let mut a = Action {
            kind: "chooseModel".into(),
            id: "one".into(),
            ..Default::default()
        };
        assert!(s.authorize(Role::Agent, &a).is_ok());
        assert_eq!(a.event(&s)["session"], "id");
        assert!(s.authorize(Role::Settings, &a).is_err());
        assert!(s.authorize(Role::Shell, &a).is_err());
        a.id = "unknown".into();
        assert!(s.authorize(Role::Agent, &a).is_err());
        a.id.clear();
        assert!(s.authorize(Role::Agent, &a).is_ok());
        s.agent["canChooseModel"] = json!(false);
        assert!(s.authorize(Role::Agent, &a).is_err());
    }

    #[test]
    fn each_view_has_a_scoped_command_and_a_scoped_projection() {
        let mut s = snapshot();
        let mut a = Action {
            kind: "entry".into(),
            id: "1".into(),
            ..Default::default()
        };
        assert!(s.authorize(Role::Directory, &a).is_ok());
        assert!(s.authorize(Role::Shell, &a).is_err());
        a.kind = "entryMenu".into();
        assert!(s.authorize(Role::Directory, &a).is_ok());
        a.kind = "launch".into();
        assert!(s.authorize(Role::Directory, &a).is_err());
        a.kind = "entry".into();
        a.id = "../../etc".into();
        assert!(s.authorize(Role::Directory, &a).is_err());
        a.kind = "send".into();
        a.value = "hi".into();
        assert!(s.authorize(Role::Agent, &a).is_err());
        s.mode = "agent".into();
        assert!(s.authorize(Role::Agent, &a).is_ok());
        assert!(s.authorize(Role::Settings, &a).is_err());
        s.private = true;
        assert!(s.authorize(Role::Agent, &a).is_err());
        for role in [Role::Shell, Role::Settings] {
            let text = s.data(role).to_string();
            assert!(!text.contains("secret") && !text.contains("private text"));
        }
    }

    #[test]
    fn switching_a_directory_invalidates_its_previous_actions() {
        let s = snapshot();
        let mut next = s.clone();
        next.directory["revision"] = json!(12);
        assert!(s.changed_context(&next));
        let action = Action {
            id: "1".into(),
            kind: "entry".into(),
            value: "../../unexpected".into(),
            ..Default::default()
        };
        let event = action.event(&s);
        assert_eq!(event["revision"], 11);
        assert!(event.get("value").is_none());
        assert!(event.get("path").is_none());
    }

    #[test]
    fn dragging_is_window_scoped() {
        let s = snapshot();
        let mut a = Action {
            kind: "reorder".into(),
            id: "a".into(),
            before: "c".into(),
            order: vec!["a".into(), "b".into(), "c".into()],
            ..Default::default()
        };
        assert!(s.authorize(Role::Shell, &a).is_ok());
        let native = s.tab_move(&a).unwrap();
        assert!(native.before.is_empty());
        assert_eq!(native.order, ["a", "b"]);
        a.before.clear();
        assert!(s.authorize(Role::Shell, &a).is_err());
        a.before = "b".into();
        a.order.pop();
        assert!(s.authorize(Role::Shell, &a).is_err());
    }

    #[test]
    fn internal_view_lasts_until_the_tab_changes_kind() {
        let mut s = snapshot();
        s.tabs[0].kind = "agent".into();
        s.tabs[1].kind = "agent".into();
        s.track_views(&Snapshot::default());
        assert_ne!(s.tabs[0].view, s.tabs[1].view);
        let mut next = s.clone();
        next.tabs.swap(0, 1);
        next.tabs[0].kind = "browser".into();
        next.track_views(&s);
        assert_eq!(next.tabs[1].view, s.tabs[0].view);
        let mut reopened = s.clone();
        reopened.track_views(&next);
        assert_ne!(reopened.tabs[1].view, s.tabs[1].view);
    }

    #[test]
    fn same_kind_tabs_keep_distinct_targets_and_order() {
        for kind in ["settings", "agent"] {
            let mut s = snapshot();
            s.tabs[0].kind = kind.into();
            s.tabs[1].kind = kind.into();
            s.selected = "a".into();
            s.mode = kind.into();
            let mut next = s.clone();
            next.selected = "b".into();
            assert!(s.changed_context(&next));
            let action = Action {
                kind: "reorder".into(),
                id: "b".into(),
                before: "a".into(),
                order: vec!["a".into(), "b".into(), "c".into()],
                ..Default::default()
            };
            let native = s.tab_move(&action).unwrap();
            assert_eq!(native.order, ["a", "b"]);
            assert_eq!(native.before, "a");
            s.tabs.swap(0, 1);
            assert!(s.tab_move(&action).is_none());
        }
    }

    #[test]
    fn appearance_and_colors_are_strictly_scoped_to_the_design_page() {
        let mut state = snapshot();
        state.mode = "settings".into();
        state.settings = json!({"page":"design"});
        let mut action = Action {
            kind: "appearance".into(),
            ..Action::default()
        };
        for name in ["system", "dark", "light", "other", "dark;display:none", ""] {
            action.id = name.into();
            assert_eq!(
                state.authorize(Role::Settings, &action).is_ok(),
                matches!(name, "system" | "dark" | "light")
            );
            assert!(state.authorize(Role::Shell, &action).is_err());
        }
        action.id = "dark".into();
        let mut preview = Action {
            kind: "preview".into(),
            ..Action::default()
        };
        assert!(state.authorize(Role::Settings, &preview).is_ok());
        for invalid in [
            " ",
            "draft",
            "#125634 #f0f0f0 #222222",
            "#125634 #f0f0f0 #222222 #aaeebb #202020 #ffffff;",
            "#125634 #f0f0f0 #222222 #aaeebb #202020 #ffffff url(dummy)",
        ] {
            preview.value = invalid.into();
            assert!(state.authorize(Role::Settings, &preview).is_err());
        }
        preview.value = "#125634 #f0f0f0 #222222 #aaeebb #202020 #ffffff".into();
        preview.id = "dark".into();
        assert!(state.authorize(Role::Settings, &preview).is_err());
        preview.id.clear();
        assert!(state.authorize(Role::Settings, &preview).is_ok());
        for page in [Value::Null, json!("browser"), json!("files")] {
            state.settings["page"] = page;
            assert!(state.authorize(Role::Settings, &preview).is_err());
            assert!(state.authorize(Role::Settings, &action).is_err());
        }
        state.settings["page"] = json!("design");
        state.private = true;
        assert!(state.authorize(Role::Settings, &preview).is_err());
        assert!(state.authorize(Role::Settings, &action).is_err());
    }

    #[test]
    fn private_file_settings_only_expose_the_local_preference() {
        let mut s = snapshot();
        s.private = true;
        s.mode = "settings".into();
        s.selected = "a".into();
        s.tabs[0].kind = "settings".into();
        assert_eq!(s.internal(), None);
        s.settings = json!({"localOnly":true,"showHidden":true,"sections":[{"id":"browser"}]});
        assert_eq!(s.internal(), Some(Role::Settings));
        assert_eq!(
            s.data(Role::Settings),
            json!({"private":true,"preferences":{"showHidden":true}})
        );
        for kind in [
            "section",
            "setting",
            "appearance",
            "import",
            "advanced",
            "overview",
            "toggleHidden",
            "close",
        ] {
            let a = Action {
                kind: kind.into(),
                id: if kind == "close" { "a" } else { "browser" }.into(),
                ..Default::default()
            };
            assert_eq!(
                s.authorize(Role::Settings, &a).is_ok(),
                matches!(kind, "toggleHidden" | "close")
            );
        }
        s.selected = "other".into();
        assert_eq!(s.internal(), None);
    }

    #[test]
    fn settings_design_actions_cannot_load_drafts_or_select_layout_ids() {
        let mut state = snapshot();
        state.mode = "settings".into();
        state.settings = json!({"page":"design"});
        let mut action = Action {
            kind: "layout".into(),
            ..Action::default()
        };
        for id in ["vertical", "horizontal", "compact", "classic", "custom", ""] {
            action.id = id.into();
            assert!(state.authorize(Role::Settings, &action).is_err());
            assert!(state.authorize(Role::Shell, &action).is_err());
        }
        for kind in ["importDraft", "previewCurrent", "palette"] {
            action.kind = kind.into();
            assert!(state.authorize(Role::Settings, &action).is_err());
        }
        for kind in [
            "draft",
            "preview",
            "import",
            "export",
            "reset",
            "rollback",
            "clearPalette",
            "review",
        ] {
            action.kind = kind.into();
            assert!(state.authorize(Role::Settings, &action).is_ok());
            assert!(state.authorize(Role::Shell, &action).is_err());
            state.settings = json!({});
            assert!(state.authorize(Role::Settings, &action).is_err());
            state.settings = json!({"page":"design"});
        }
    }

    #[test]
    fn the_launcher_accepts_only_a_mode_and_rgb_channels() {
        let colors =
            json!({"dark":true,"accent":[10,255,13],"surface":[0,0,0],"text":[240,240,240]});
        assert!(serde_json::from_value::<LauncherColors>(colors.clone()).is_ok());
        for bad in [
            json!("red"),
            json!([0, 0, 300]),
            json!([0, 1]),
            json!([1, 2, 3, 4]),
        ] {
            let mut input = colors.clone();
            input["surface"] = bad;
            assert!(serde_json::from_value::<LauncherColors>(input).is_err());
        }
        let mut extra = colors;
        extra["css"] = json!(".custom {display: none}");
        assert!(serde_json::from_value::<LauncherColors>(extra).is_err());
    }

    #[test]
    fn the_shell_cannot_supply_a_path_to_the_os_picker() {
        let s = snapshot();
        let a = Action {
            kind: "directory".into(),
            value: "/untrusted".into(),
            ..Action::default()
        };
        assert!(s.authorize(Role::Shell, &a).is_ok());
        assert!(a.event(&s).get("value").is_none());
        assert!(s.authorize(Role::Directory, &a).is_err());
    }

    #[test]
    fn native_address_uses_a_readable_foreground_for_the_theme() {
        let mut g = Geometry::default();
        for (rgb, dark) in [
            ([250, 249, 247], false),
            ([7, 8, 11], true),
            ([0, 255, 0], false),
            ([0, 0, 255], true),
        ] {
            g.address_color = Some(rgb);
            assert_eq!(g.dark_address(), dark);
        }
    }

    #[test]
    fn both_tab_orientations_work_but_an_address_over_a_page_does_not() {
        let rect = |x, y, width, height| BoxRect {
            x,
            y,
            width,
            height,
        };
        let mut g = Geometry {
            viewport: rect(0., 0., 1000., 700.),
            content: rect(0., 90., 1000., 610.),
            address: rect(100., 48., 550., 34.),
            tabs: rect(0., 0., 900., 40.),
            settings: rect(950., 48., 32., 32.),
            ..Default::default()
        };
        let empty = WindowControls {
            left: 0.,
            right: 0.,
            height: 0.,
        };
        assert!(g.valid(1000., 700., empty));
        let mut collapsed = g.clone();
        collapsed.tabs = BoxRect::default();
        collapsed.settings = BoxRect::default();
        assert!(!collapsed.valid(1000., 700., empty));
        collapsed.tabs_hidden = true;
        assert!(!collapsed.valid(1000., 700., empty));
        collapsed.tab_toggle = Some(rect(12., 48., 32., 32.));
        assert!(collapsed.valid(1000., 700., empty));
        collapsed.tab_toggle = Some(rect(100., 48., 32., 32.));
        assert!(!collapsed.valid(1000., 700., empty));
        let mac = WindowControls {
            left: 80.,
            right: 0.,
            height: 48.,
        };
        let pc = WindowControls {
            left: 0.,
            right: 172.,
            height: 48.,
        };
        assert!(!g.valid(1000., 700., mac));
        assert!(!g.valid(1000., 700., pc));
        g.tabs = rect(120., 0., 680., 40.);
        for frame in [mac, pc] {
            assert!(g.valid(1000., 700., frame));
            g.separate = true;
            assert!(!g.valid(1000., 700., frame));
            g.separate = false;
            g.controls = vec![rect(0., 10., 32., 32.), rect(959., 10., 32., 32.)];
            assert!(!g.valid(1000., 700., frame));
            g.controls = vec![rect(680., 48., 38., 38.)];
            assert!(g.valid(1000., 700., frame));
            g.controls = vec![rect(624., 48., 42., 38.)];
            assert!(!g.valid(1000., 700., frame));
            g.controls = vec![rect(0., 82., 1000., 30.)];
            assert!(!g.valid(1000., 700., frame));
            g.controls.clear();
        }
        g.tabs = rect(0., 0., 180., 700.);
        assert!(!g.valid(1000., 700., empty));
        g.address.x = 200.;
        g.content = rect(180., 90., 820., 610.);
        assert!(g.valid(1000., 700., empty));
        g.address.y = 102.;
        assert!(!g.valid(1000., 700., empty));
        g.address.y = 48.;
        assert!(!g.valid(740., 700., empty));
        g.content.width = 0.;
        assert!(!g.valid(1000., 700., empty));
    }
}
