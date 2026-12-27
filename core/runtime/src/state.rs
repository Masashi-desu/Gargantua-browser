use super::*;
use std::{
    collections::HashSet,
    time::{Duration, Instant},
};

/// An unresolved address stays in memory and never enters a tab or receipt.
/// Selection messages only carry IDs. A second request cannot replace the URL
/// of a prompt which the user is already reviewing.
#[derive(Clone)]
pub(super) struct Choice {
    id: Uuid,
    pub(super) receiver: Uuid,
    url: String,
    origin: String,
    allowed: Vec<Uuid>,
    expiry: Instant,
}
impl Choice {
    pub(super) fn remove_profile(&mut self, profile: Uuid) -> bool {
        self.allowed.retain(|target| *target != profile);
        self.receiver != profile && !self.allowed.is_empty()
    }

    fn prompt(&self) -> Value {
        json!({"id":self.id,"origin":self.origin,"availableProfileIDs":self.allowed})
    }
}

fn ordered(db: &View<'_>, table: Collection, field: &str) -> Result<Vec<Value>> {
    let mut items = db.list::<Value>(table, Filter::All)?;
    items.sort_by(|a, b| {
        let a_order = a["sortOrder"].as_i64().unwrap_or_default();
        let b_order = b["sortOrder"].as_i64().unwrap_or_default();
        a_order
            .cmp(&b_order)
            .then_with(|| {
                a[field]
                    .as_f64()
                    .unwrap_or_default()
                    .total_cmp(&b[field].as_f64().unwrap_or_default())
            })
            .then_with(|| a["id"].as_str().cmp(&b["id"].as_str()))
    });
    Ok(items)
}

impl Context<'_> {
    pub(super) fn state(&mut self, method: &str, p: &Value) -> Result<Value> {
        match method {
            "state.seed" => self.seed(&p["value"]),
            "state.window" => self.window_state(decode(&p["profileId"])?, limit(p)),
            "state.snapshot" => {
                // UI can request just the tab strip without transferring history or grants.
                let engines = self
                    .active
                    .engines
                    .iter()
                    .flat_map(BTreeMap::values)
                    .collect::<Vec<_>>();
                let mut snapshot = json!({"revision":self.active.revision,"engines":engines,
                    "profiles":ordered(self.db,Profiles,"createdAt")?,
                    "windows":ordered(self.db,Windows,"createdAt")?,
                    "tabs":ordered(self.db,Tabs,"createdAt")?});
                if p["summary"] != true {
                    let mut history =
                        self.db
                            .list_limit::<Value>(History, Filter::All, Some(limit(p)))?;
                    history.reverse();
                    snapshot["history"] = Value::Array(history);
                    snapshot["launcherItems"] =
                        Value::Array(ordered(self.db, Launcher, "createdAt")?);
                    snapshot["bookmarks"] = Value::Array(ordered(self.db, Bookmarks, "createdAt")?);
                    snapshot["downloads"] = Value::Array(ordered(self.db, Downloads, "createdAt")?);
                    snapshot["permissions"] =
                        Value::Array(ordered(self.db, Permissions, "createdAt")?);
                    snapshot["urlRules"] = Value::Array(self.db.list(Rules, Filter::All)?);
                    snapshot["dashboards"] =
                        Value::Array(ordered(self.db, Dashboards, "createdAt")?);
                    snapshot["extensions"] = Value::Array(ordered(self.db, Extensions, "id")?);
                    snapshot["externalOpenPolicy"] = encode(self.db.setting::<Policy>(EXTERNAL)?)?;
                }
                Ok(snapshot)
            }
            "state.changes" => {
                let since: u64 = decode(&p["since"])?;
                let changes = self
                    .active
                    .changes
                    .iter()
                    .filter(|v| v["revision"].as_u64().is_some_and(|r| r > since))
                    .collect::<Vec<_>>();
                if since > self.active.revision
                    || changes.len() as u64 != self.active.revision - since
                {
                    return Err(Fault::new(
                        "ResyncRequired",
                        "Refresh the snapshot and subscribe again.",
                    ));
                }
                Ok(json!({"revision":self.active.revision,"changes":changes}))
            }
            "engine.get" => encode(self.engine(string(&p["id"])?)),
            "engine.register" | "engine.registerAll" => {
                let descriptors = if method == "engine.register" {
                    vec![decode(&p["value"])?]
                } else {
                    decode::<Vec<Engine>>(&p["values"])?
                };
                let mut engines = if method == "engine.registerAll" {
                    BTreeMap::new()
                } else {
                    self.active.engines.clone().unwrap_or_default()
                };
                let mut seen = HashSet::new();
                for engine in descriptors {
                    domain::check_record_key(&engine.id)?;
                    if engine.version.is_empty()
                        || engine.version.len() > 256
                        || engine.display_name.is_empty()
                        || engine.display_name.len() > 1024
                        || engine.capabilities.len() > 256
                        || !seen.insert(engine.id.clone())
                    {
                        return Err(Fault::invalid("Invalid or duplicate engine descriptor."));
                    }
                    engines.insert(engine.id.clone(), engine);
                }
                // Same identifier, different build or capabilities means a different
                // provider. Revoke old sessions, grants and both ends of pending switches.
                let unchanged = |id: &str| {
                    engines.contains_key(id)
                        && engines.get(id)
                            == self.active.engines.as_ref().and_then(|old| old.get(id))
                };
                self.active.surfaces.retain(|_, s| unchanged(&s.engine_id));
                self.active
                    .consents
                    .retain(|tab, _| self.active.surfaces.contains_key(tab));
                self.active
                    .switches
                    .retain(|_, s| unchanged(&s.source) && unchanged(&s.target));
                self.active.engines = Some(engines);
                ok()
            }
            _ => Err(unknown()),
        }
    }
    /// A native window can discover other profiles by name. The rest of its
    /// projection is scoped in SQL, including the limit on recent visits.
    fn window_state(&self, profile: Uuid, limit: usize) -> Result<Value> {
        let own = self.profile(profile)?;
        let mut profiles = self.db.list::<Profile>(Profiles, Filter::All)?;
        profiles.sort_by(|a, b| a.created_at.total_cmp(&b.created_at).then(a.id.cmp(&b.id)));
        let profiles: Vec<_> = profiles
            .iter()
            .map(|p| {
                json!({
                    "id":p.id, "name":p.name, "isEphemeral":p.is_ephemeral
                })
            })
            .collect();
        let scoped = Filter::Profile(profile);
        let windows = self.db.list::<Window>(Windows, scoped)?;
        let mut tabs = self.db.list::<Tab>(Tabs, scoped)?;
        let order: BTreeMap<_, _> = windows
            .iter()
            .flat_map(|w| w.tabs.iter())
            .enumerate()
            .map(|(i, id)| (*id, i))
            .collect();
        tabs.sort_by_key(|tab| order.get(&tab.id).copied());
        let mut bookmarks = self.db.list::<Bookmark>(Bookmarks, scoped)?;
        bookmarks.sort_by_key(|b| (b.sort_order, b.id));
        let mut history = self.db.list_limit::<Visit>(History, scoped, Some(limit))?;
        history.reverse();
        let mut downloads = self
            .db
            .list_limit::<Value>(Downloads, scoped, Some(limit))?;
        downloads.reverse();
        Ok(json!({
            "revision":self.active.revision, "profile":own, "profiles":profiles,
            "windows":windows, "tabs":tabs, "bookmarks":bookmarks, "history":history,
            "launcherItems":self.db.list::<Value>(Launcher,scoped)?,
            "downloads":downloads, "urlRules":self.db.list::<Rule>(Rules, scoped)?
        }))
    }
    fn seed(&mut self, s: &Value) -> Result<Value> {
        if self.active.revision != 0 || self.active.engines.is_some() {
            return Err(Fault::conflict(self.active.revision));
        }
        let mut dashboard_profiles = HashSet::new();
        for (field, kind, table) in [
            ("profiles", "profile", Profiles),
            ("windows", "window", Windows),
            ("tabs", "tab", Tabs),
            ("history", "history entry", History),
            ("bookmarks", "bookmark", Bookmarks),
            ("launcherItems", "favorite", Launcher),
            ("downloads", "download", Downloads),
            ("permissions", "permission grant", Permissions),
            ("urlRules", "URL rule", Rules),
            ("dashboards", "dashboard", Dashboards),
            ("extensions", "extension", Extensions),
        ] {
            if table == Launcher && s.get(field).is_none() {
                continue;
            }
            let mut ids = HashSet::new();
            for v in s[field]
                .as_array()
                .ok_or_else(|| Fault::invalid("Missing snapshot collection."))?
            {
                let id = string(&v["id"])?;
                if !ids.insert(id) {
                    return Err(duplicate(kind, id));
                }
                match table {
                    Profiles => self.db.put(table, &decode::<Profile>(v)?)?,
                    Windows => self.db.put(table, &decode::<Window>(v)?)?,
                    Tabs => self.db.put(table, &decode::<Tab>(v)?)?,
                    History => self.db.put(table, &decode::<Visit>(v)?)?,
                    Bookmarks => self.db.put(table, &decode::<Bookmark>(v)?)?,
                    Permissions => self.put_grant(&decode(v)?)?,
                    Rules => self.db.put(table, &decode::<Rule>(v)?)?,
                    Extensions => self.put_extension(v)?,
                    Dashboards => {
                        if !dashboard_profiles.insert(string(&v["profileID"])?) {
                            return Err(Fault::reference("Duplicate dashboard."));
                        }
                        self.db.put(table, v)?;
                    }
                    _ => self.db.put(table, v)?,
                }
            }
        }
        for w in self.db.list::<Window>(Windows, Filter::All)? {
            domain::validate_window(&w, &self.db.list(Tabs, Filter::Window(w.id))?)?;
        }
        domain::validate_bookmarks(&self.db.list(Bookmarks, Filter::All)?)?;
        for engine in decode::<Vec<Engine>>(&s["engines"])? {
            if self
                .active
                .engines
                .get_or_insert_default()
                .insert(engine.id.clone(), engine.clone())
                .is_some()
            {
                return Err(duplicate("engine", engine.id));
            }
        }
        self.set_policy(&decode(&s["externalOpenPolicy"])?)?;
        ok()
    }
    pub(super) fn set_policy(&self, policy: &Policy) -> Result<()> {
        if let DefaultProfile::ExplicitlySelected { id } = policy.default_profile
            && self.db.zone(id)? == Zone::Private
        {
            return Err(Fault::denied());
        }
        self.db.set_setting(EXTERNAL, policy)
    }
    pub(super) fn policy(&mut self, method: &str, p: &Value) -> Result<Value> {
        match method {
            "policy.get" => encode(self.db.setting::<Policy>(EXTERNAL)?),
            "policy.save" => {
                self.set_policy(&decode(&p["value"])?)?;
                ok()
            }
            "route.open" | "route.request" => {
                let url = string(&p["url"])?;
                let origin = domain::web_url(url)?.origin().ascii_serialization();
                let receiver: Uuid = decode(&p["receiverId"])?;
                if self.db.zone(receiver)? != Zone::Durable {
                    return Err(Fault::denied());
                }
                if let Some(current) = decode::<Option<Uuid>>(&p["currentProfileId"])?
                    && current != receiver
                {
                    return Err(Fault::denied());
                }
                let decision = self.policy("route.resolve", p)?;
                if decision["resolved"].is_object() {
                    if method == "route.open" {
                        // Resolve and create the external tab in one transaction.
                        // No intermediate URL is given to a different renderer.
                        let target = &decision["resolved"];
                        let tab = self.browser(
                            "tab.open",
                            &json!({"url":url, "profileId":target["profileID"],
                                    "engineId":target["engineID"], "requireAvailable":true}),
                        )?;
                        return Ok(json!({"tab":tab}));
                    }
                    return Ok(decision);
                }
                let variants = if decision["requiresUserSelection"].is_object() {
                    &decision["requiresUserSelection"]
                } else {
                    &decision["conflictingRules"]
                };
                let choices = &mut self.active.choices;
                choices.retain(|c| c.expiry > Instant::now());
                if choices.len() >= 32 {
                    return Err(Fault::new("Busy", "Too many waiting addresses."));
                }
                let choice = Choice {
                    id: Uuid::new_v4(),
                    receiver,
                    origin,
                    url: url.to_owned(),
                    allowed: decode(&variants["availableProfileIDs"])?,
                    expiry: Instant::now() + Duration::from_secs(120),
                };
                let result = json!({"pending":choice.prompt()});
                choices.push_back(choice);
                Ok(result)
            }
            "route.pending" | "route.cancel" | "route.choose" => {
                let receiver: Uuid = decode(&p["receiverId"])?;
                self.db.zone(receiver)?;
                let choices = &mut self.active.choices;
                choices.retain(|c| c.expiry > Instant::now());
                let Some(index) = choices.iter().position(|c| c.receiver == receiver) else {
                    return if method == "route.pending" {
                        ok()
                    } else {
                        Err(Fault::stale())
                    };
                };
                let choice = &choices[index];
                if method == "route.pending" {
                    return Ok(choice.prompt());
                }
                if choice.id != decode::<Uuid>(&p["id"])? {
                    return Err(Fault::stale());
                }
                if method == "route.cancel" {
                    choices.remove(index);
                    return ok();
                }
                let target: Uuid = decode(&p["profileId"])?;
                if !choice.allowed.contains(&target) || self.db.zone(target)? != Zone::Durable {
                    return Err(Fault::denied());
                }
                let url = choice.url.clone();
                choices.remove(index);
                let tab = self.browser(
                    "tab.open",
                    &json!({"url":url, "profileId":target,
                    "requireAvailable":true, "engineId":p["engineId"]}),
                )?;
                Ok(json!({"tab":tab}))
            }
            "route.resolve" => {
                let url = string(&p["url"])?;
                domain::navigable(url)?;
                let current: Option<Uuid> = decode(&p["currentProfileId"])?;
                let mut profiles = self.db.list::<Profile>(Profiles, Filter::All)?;
                let private = if let Some(id) = current {
                    self.db.zone(id)? == Zone::Private
                } else {
                    false
                };
                profiles.retain(|v| {
                    if private {
                        Some(v.id) == current
                    } else {
                        !v.is_ephemeral
                    }
                });
                let rules = self.db.list::<Rule>(Rules, Filter::All)?;
                let policy = self.db.setting::<Policy>(EXTERNAL)?;
                Ok(domain::route(url, current, &profiles, &rules, &policy))
            }
            "route.pattern" => encode(domain::matches(&decode(&p["pattern"])?, string(&p["url"])?)),
            "route.engine" => encode(domain::selected_engine(
                decode(&p["currentProfileId"])?,
                decode(&p["targetProfileId"])?,
                string(&p["current"])?,
                string(&p["preferred"])?,
                p["rule"].as_str(),
            )),
            "policy.evaluate" => {
                let grants = self.db.list::<Grant>(Permissions, Filter::All)?;
                Ok(domain::evaluate(
                    &p["subject"],
                    decode(&p["profileId"])?,
                    string(&p["scope"])?,
                    &p["resource"],
                    &grants,
                    now_ms() as f64,
                ))
            }
            _ => Err(unknown()),
        }
    }
}
