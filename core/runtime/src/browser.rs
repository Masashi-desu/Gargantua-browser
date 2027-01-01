use super::*;

impl Context<'_> {
    pub(super) fn browser(&mut self, method: &str, p: &Value) -> Result<Value> {
        let v = &p["value"];
        match method {
            "profile.get" => self.get(Profiles, p),
            "profile.list" => encode(self.db.list::<Profile>(Profiles, Filter::All)?),
            "profile.create" | "profile.add" | "profile.save" | "profile.update" => {
                let profile = if method == "profile.create" {
                    let at = time(p);
                    let engine = string(&p["engineId"])?;
                    let profile: Profile = decode(&json!({
                        "id":Uuid::new_v4(),"name":string(&p["name"])?.trim(),"preferredEngine":engine,
                        "isEphemeral":p["isEphemeral"]==true,"createdAt":at,"updatedAt":at
                    }))?;
                    self.check_configured_engine(engine, &profile, false)?;
                    profile
                } else if method == "profile.update" && !p["original"].is_null() {
                    self.apply_profile_edit(decode(&p["original"])?, decode(v)?)?
                } else {
                    decode::<Profile>(v)?
                };
                if profile.name.trim().is_empty() || profile.name.len() > 1024 {
                    return Err(Fault::invalid("Invalid profile name."));
                }
                domain::check_record_key(&profile.preferred_engine)?;
                if method == "profile.add"
                    && self.db.get::<Profile>(Profiles, profile.id)?.is_some()
                {
                    return Err(duplicate("profile", profile.id));
                }
                if method == "profile.update" {
                    self.db.zone(profile.id)?;
                }
                self.db.put(Profiles, &profile)?;
                encode(profile)
            }
            "profile.delete" => self.delete_profile(decode(&p["id"])?),
            "window.get" => self.get(Windows, p),
            "window.list" => encode(
                self.db
                    .list::<Window>(Windows, Filter::Profile(decode(&p["profileId"])?))?,
            ),
            "window.create" => encode(self.create_window(
                decode(&p["profileId"])?,
                decode(&p["placement"])?,
                time(p),
            )?),
            "window.save" | "window.update" => {
                let w = decode::<Window>(v)?;
                if method == "window.update" {
                    domain::validate_window(&w, &self.db.list(Tabs, Filter::Window(w.id))?)?;
                }
                self.db.put(Windows, &w)?;
                ok()
            }
            "window.delete" | "window.remove" => {
                let id = decode(&p["id"])?;
                let w = self.window(id)?;
                if method == "window.remove"
                    && (!w.tabs.is_empty()
                        || !self.db.list::<Tab>(Tabs, Filter::Window(id))?.is_empty())
                {
                    return Err(Fault::reference("Window still owns tabs."));
                }
                for id in w.tabs {
                    self.invalidate(id);
                }
                self.remove(Windows, p)
            }
            "tab.get" => self.get(Tabs, p),
            "tab.list" => encode(
                self.db
                    .list::<Tab>(Tabs, Filter::Window(decode(&p["windowId"])?))?,
            ),
            "tab.open" => self.open_tab(p),
            "tab.select" | "tab.close" | "tab.reorder" => {
                let tab = self.tab(decode(&p["tabId"])?)?;
                domain::check_revision(&tab, decode(&p["expectedRevision"])?)?;
                let mut w = self.window(tab.window)?;
                if method == "tab.reorder" {
                    domain::reorder(
                        &mut w,
                        &tab,
                        decode(&p["beforeTabId"])?,
                        &decode::<Vec<Uuid>>(&p["expectedOrder"])?,
                        time(p),
                    )?;
                } else if method == "tab.close" {
                    domain::close(&mut w, &tab, time(p))?;
                    self.invalidate(tab.id);
                    self.db.delete(Tabs, tab.id)?;
                } else {
                    if let Some(prior) = w.selected
                        && prior != tab.id
                    {
                        self.active.consents.remove(&prior);
                    }
                    w.selected = Some(tab.id);
                    w.updated_at = time(p)
                }
                domain::validate_window(&w, &self.db.list(Tabs, Filter::Window(w.id))?)?;
                self.db.put(Windows, &w)?;
                encode(w)
            }
            "tab.save" | "tab.delete" | "navigation.save" => {
                // Atomic import APIs for clients supplying an existing tab and its owner.
                let w = decode::<Option<Window>>(&p["window"])?;
                if let Some(w) = &w {
                    self.db.put(Windows, w)?;
                }
                if method == "tab.delete" {
                    let id = decode(&p["id"])?;
                    if let Some(w) = &w
                        && self.tab(id)?.window != w.id
                    {
                        return Err(Fault::denied());
                    }
                    self.db.delete(Tabs, id)?;
                    self.invalidate(id);
                } else {
                    let tab = decode::<Tab>(v)?;
                    if let Some(w) = &w
                        && tab.window != w.id
                    {
                        return Err(Fault::denied());
                    }
                    self.db.put(Tabs, &tab)?;
                    if let Some(visit) = decode::<Option<Visit>>(&p["historyEntry"])? {
                        self.put_visit(&tab, &visit)?;
                    }
                }
                if let Some(w) = w {
                    domain::validate_window(&w, &self.db.list(Tabs, Filter::Window(w.id))?)?;
                }
                ok()
            }
            "navigation.apply" => self.navigate(p),
            "switch.prepare" => self.prepare_switch(p),
            "switch.commit" => self.commit_switch(p),
            "switch.commitLive" => {
                // Replace the live binding and publish the loaded document in
                // the same transaction. A failed target leaves the source live.
                let tab = decode::<Tab>(&self.commit_switch(p)?)?;
                if p["url"] != json!(tab.url) {
                    return Err(Fault::stale());
                }
                let mut event = self.session(
                    "session.bind",
                    &json!({
                        "profileId":tab.profile,"engineId":tab.engine,"tabId":tab.id
                    }),
                )?;
                event["navigationId"] = p["navigationId"].clone();
                event["eventSequence"] = json!(1);
                self.session("session.begin", &event)?;
                event["eventSequence"] = json!(2);
                event["url"] = p["url"].clone();
                event["title"] = p["title"].clone();
                event["loadingState"] = json!("complete");
                event["replaySafety"] = p["replaySafety"].clone();
                event["historyPolicy"] = json!("suppress");
                self.session("session.event", &event)?;
                encode(self.active.surfaces.get(&tab.id).ok_or_else(Fault::stale)?)
            }
            "switch.cancel" => {
                let id: Uuid = decode(&p["id"])?;
                self.active.switches.remove(&id);
                ok()
            }
            _ => Err(unknown()),
        }
    }

    // Cloud imports can commit while a settings sheet is open or between
    // a host's read and write. Only apply the user's edits, in this transaction.
    fn apply_profile_edit(&self, original: Profile, draft: Profile) -> Result<Profile> {
        let mut current = self.profile(draft.id)?;
        if original.id != draft.id
            || original.is_ephemeral != current.is_ephemeral
            || draft.is_ephemeral != current.is_ephemeral
        {
            return Err(Fault::denied());
        }
        if draft.name != original.name {
            current.name = draft.name;
        }
        if draft.preferred_engine != original.preferred_engine {
            current.preferred_engine = draft.preferred_engine;
        }
        // Avatar and theme each form one unit. Never combine an image with
        // the type or data of another avatar.
        for field in ["avatar", "theme"] {
            if draft.appearance[field] != original.appearance[field] {
                let appearance = current
                    .appearance
                    .as_object_mut()
                    .ok_or_else(Fault::denied)?;
                appearance.insert(field.into(), draft.appearance[field].clone());
            }
        }
        if let Some(new) = draft.other.get("browserSettings")
            && original.other.get("browserSettings") != Some(new)
        {
            let old = original
                .other
                .get("browserSettings")
                .unwrap_or(&Value::Null);
            let settings = current
                .other
                .entry("browserSettings".into())
                .or_insert_with(|| new.clone());
            let settings = settings.as_object_mut().ok_or_else(Fault::denied)?;
            for engine in ["webKit", "chrome"] {
                let Some(options) = new[engine].as_object() else {
                    continue;
                };
                let dest = settings
                    .entry(engine)
                    .or_insert_with(|| new[engine].clone())
                    .as_object_mut()
                    .ok_or_else(Fault::denied)?;
                for (key, value) in options {
                    if old[engine][key] != *value {
                        dest.insert(key.clone(), value.clone());
                    }
                }
            }
        }
        for (key, value) in draft.settings {
            if original.settings.get(&key) != Some(&value) {
                current.settings.insert(key, value);
            }
        }
        current.updated_at = draft.updated_at;
        Ok(current)
    }

    fn delete_profile(&mut self, id: Uuid) -> Result<Value> {
        self.db.zone(id)?;
        for mut ext in self.db.list::<Value>(Extensions, Filter::All)? {
            if let Some(bindings) = ext["profileBindings"].as_array_mut() {
                let original = bindings.len();
                bindings.retain(|b| b["profileID"] != json!(id));
                if bindings.len() != original {
                    self.db.put(Extensions, &ext)?;
                }
            }
        }
        for grant in self.db.list::<Grant>(Permissions, Filter::All)? {
            if grant.resource["profile"]["_0"] == json!(id) {
                self.db.delete(Permissions, grant.id)?;
            }
        }
        if matches!(self.db.setting::<Policy>(EXTERNAL)?.default_profile,DefaultProfile::ExplicitlySelected{id:default_id} if default_id==id)
        {
            self.set_policy(&Policy::default())?;
        }
        self.active.switches.retain(|_, s| s.profile != id);
        self.active.surfaces.retain(|_, s| s.profile_id != id);
        self.active.consents.retain(|_, c| c.profile != id);
        self.active
            .choices
            .retain_mut(|choice| choice.remove_profile(id));
        harness::forget_profile(self.db, id)?;
        self.db.delete(Profiles, id)?;
        ok()
    }
    fn invalidate(&mut self, id: Uuid) {
        self.active.consents.remove(&id);
        self.active.surfaces.remove(&id);
        self.active.switches.retain(|_, s| s.tab != id);
    }
    fn create_window(&self, profile: Uuid, placement: Option<Value>, at: f64) -> Result<Window> {
        self.db.zone(profile)?;
        let window = Window {
            id: Uuid::new_v4(),
            profile,
            placement,
            created_at: at,
            updated_at: at,
            tabs: Vec::new(),
            selected: None,
        };
        self.db.put(Windows, &window)?;
        Ok(window)
    }
    fn open_tab(&mut self, p: &Value) -> Result<Value> {
        let at = time(p);
        let mut w = if let Some(id) = decode::<Option<Uuid>>(&p["windowId"])? {
            let w = self.window(id)?;
            if decode::<Option<Uuid>>(&p["profileId"])?.is_some_and(|id| id != w.profile) {
                return Err(Fault::denied());
            }
            w
        } else {
            let profile = decode(&p["profileId"])?;
            match self
                .db
                .list::<Window>(Windows, Filter::Profile(profile))?
                .pop()
            {
                Some(w) => w,
                None => self.create_window(profile, None, at)?,
            }
        };
        let profile = self.profile(w.profile)?;
        let url: Option<String> = decode(&p["url"])?;
        if let Some(raw) = &url {
            domain::profile_url(raw, profile.id)?;
        }
        let engine = p["engineId"].as_str().unwrap_or(&profile.preferred_engine);
        domain::check_record_key(engine)?;
        if p["requireAvailable"] == true {
            self.require_engine(
                engine,
                &profile,
                url.as_deref()
                    .is_some_and(|u| domain::is_dashboard(u, profile.id)),
            )?;
        }
        let id = Uuid::new_v4();
        let tab = Tab {
            id,
            profile: w.profile,
            window: w.id,
            engine: engine.into(),
            url,
            title: String::new(),
            loading_state: Loading::Idle,
            is_pinned: false,
            is_muted: false,
            shared_resources: Vec::new(),
            replay_safety: Some(Replay::SafeGet),
            created_at: at,
            updated_at: at,
            revision: 1,
        };
        w.tabs.push(id);
        if p["select"] != false || w.selected.is_none() {
            if let Some(prior) = w.selected {
                self.active.consents.remove(&prior);
            }
            w.selected = Some(id)
        }
        w.updated_at = at;
        self.db.put(Tabs, &tab)?;
        self.db.put(Windows, &w)?;
        encode(tab)
    }
    fn put_visit(&self, tab: &Tab, visit: &Visit) -> Result<()> {
        if visit.profile != tab.profile || visit.tab.is_some_and(|id| id != tab.id) {
            return Err(Fault::reference(
                "History entry belongs to another tab or profile.",
            ));
        }
        if let Some(previous) = self.db.get::<Visit>(History, visit.id)?
            && previous.tab != visit.tab
        {
            return Err(Fault::denied());
        }
        self.db.put(History, visit)
    }
    pub(super) fn navigate(&mut self, p: &Value) -> Result<Value> {
        let mut tab = self.tab(decode(&p["tabId"])?)?;
        domain::check_revision(&tab, decode(&p["expectedRevision"])?)?;
        if decode::<Option<Uuid>>(&p["profileId"])?.is_some_and(|id| id != tab.profile)
            || p["engineId"].as_str().is_some_and(|id| id != tab.engine)
        {
            return Err(Fault::stale());
        }
        let url = string(&p["url"])?;
        domain::profile_url(url, tab.profile)?;
        let title = p["title"].as_str().unwrap_or_default();
        if title.len() > 65536 {
            return Err(Fault::invalid("Page title too long."));
        }
        let loading = decode(&p["loadingState"])?;
        let at = time(p);
        let visit = if let Some(v) = decode::<Option<Visit>>(&p["historyEntry"])? {
            Some(v)
        } else if loading == Loading::Complete
            && !p["transition"].is_null()
            && domain::web_url(url).is_ok()
        {
            let id = decode::<Option<Uuid>>(&p["navigationId"])?.unwrap_or_else(Uuid::new_v4);
            let prior = self.db.get::<Visit>(History, id)?;
            let visited_at = prior.as_ref().map_or(at, |v| v.visited_at);
            let mut replay_safety =
                decode::<Option<Replay>>(&p["replaySafety"])?.unwrap_or_default();
            // A late callback may change a title but cannot turn an unsafe
            // navigation into a shareable visit.
            if let Some(previous) = prior
                && previous.replay_safety != Some(Replay::SafeGet)
            {
                replay_safety = previous.replay_safety.unwrap_or_default();
            }
            Some(Visit {
                id,
                tab: Some(tab.id),
                profile: tab.profile,
                url: url.into(),
                title: title.into(),
                visited_at,
                transition: decode(&p["transition"])?,
                replay_safety: Some(replay_safety),
            })
        } else {
            None
        };
        tab.url = Some(url.into());
        tab.title = title.into();
        tab.loading_state = loading;
        if !p["sharedResources"].is_null() {
            tab.shared_resources = decode(&p["sharedResources"])?
        }
        if let Some(safety) = visit.as_ref().and_then(|v| v.replay_safety) {
            tab.replay_safety = Some(safety);
        } else if !p["replaySafety"].is_null() {
            tab.replay_safety = decode(&p["replaySafety"])?;
        }
        tab.updated_at = at;
        tab.revision += 1;
        self.db.put(Tabs, &tab)?;
        if let Some(visit) = visit {
            self.put_visit(&tab, &visit)?;
        }
        self.active.switches.retain(|_, s| s.tab != tab.id);
        encode(tab)
    }
    fn no_download(&self, tab: &Tab) -> Result<()> {
        if self
            .db
            .list::<Value>(Downloads, Filter::Profile(tab.profile))?
            .iter()
            .any(|d| {
                d["tabID"] == json!(tab.id)
                    && matches!(
                        d["state"].as_str(),
                        Some("pending" | "downloading" | "paused")
                    )
            })
        {
            return Err(Fault::new(
                "Busy",
                "Finish or cancel this tab's active download before switching.",
            ));
        }
        Ok(())
    }
    fn prepare_switch(&mut self, p: &Value) -> Result<Value> {
        let tab = self.tab(decode(&p["tabId"])?)?;
        domain::check_revision(&tab, decode(&p["expectedRevision"])?)?;
        self.no_download(&tab)?;
        let target = string(&p["targetEngineId"])?;
        let plan = domain::plan(&tab, Uuid::new_v4(), target.into(), time(p))?;
        self.check_configured_engine(
            target,
            &self.profile(tab.profile)?,
            domain::is_dashboard(&plan.url, tab.profile),
        )?;
        self.active.switches.retain(|_, s| s.tab != tab.id);
        self.active.switches.insert(plan.id, plan.clone());
        encode(plan)
    }
    fn commit_switch(&mut self, p: &Value) -> Result<Value> {
        let mut supplied = decode::<SwitchPlan>(&p["plan"])?;
        let id = supplied.id;
        let plan = self
            .active
            .switches
            .remove(&id)
            .ok_or_else(|| stale_plan(id))?;
        // Foundation represents Date relative to 2001. Ignore conversion noise smaller than a microsecond.
        if (supplied.tab_revision - plan.tab_revision).abs() < 0.001 {
            supplied.tab_revision = plan.tab_revision;
        }
        if (supplied.created_at - plan.created_at).abs() < 0.001 {
            supplied.created_at = plan.created_at;
        }
        if supplied != plan {
            return Err(stale_plan(id));
        }
        let expected = &p["expectedDashboard"];
        if !expected.is_null() {
            let dashboard = self
                .db
                .get::<Value>(Dashboards, string(&expected["dashboardID"])?)?
                .ok_or_else(|| stale_plan(id))?;
            if expected["profileID"] != json!(plan.profile)
                || dashboard["profileID"] != expected["profileID"]
                || dashboard["assetRevision"] != expected["assetRevision"]
            {
                return Err(stale_plan(id));
            }
        }
        let mut tab = self.tab(plan.tab)?;
        self.no_download(&tab)?;
        self.check_configured_engine(
            &plan.target,
            &self.profile(tab.profile)?,
            domain::is_dashboard(&plan.url, tab.profile),
        )?;
        domain::commit(&mut tab, &plan, time(p))?;
        self.db.put(Tabs, &tab)?;
        self.invalidate(tab.id);
        encode(tab)
    }
}
