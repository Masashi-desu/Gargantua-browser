//! Session and native surface lifetimes are independent. Pixels and input never cross the mailbox.
use super::*;

impl Context<'_> {
    /// Called by the trusted coordinator after process loss, once the native
    /// broker has stopped outstanding work and cleaned up its staging files.
    /// A single CEF host can fail while every other profile stays live.
    pub(super) fn recover(&mut self, owner: Option<Uuid>) -> Result<Value> {
        if let Some(id) = owner {
            self.db.zone(id)?;
        } else if !self.active.surfaces.is_empty() {
            return Err(Fault::new(
                "Busy",
                "An active host cannot recover the whole store.",
            ));
        }
        self.active
            .consents
            .retain(|_, entry| owner.is_some_and(|id| id != entry.profile));
        self.active
            .surfaces
            .retain(|_, entry| owner.is_some_and(|id| id != entry.profile_id));
        self.active
            .switches
            .retain(|_, entry| owner.is_some_and(|id| id != entry.profile));
        let mut interrupted = 0;
        let filter = owner.map_or(Filter::All, Filter::Profile);
        for mut item in self.db.list::<Value>(Downloads, filter)? {
            if !matches!(
                item["state"].as_str(),
                Some("pending" | "downloading" | "paused")
            ) {
                continue;
            }
            item["updatedAt"] = json!(now_ms());
            item["state"] = json!("failed");
            item["failureDescription"] = json!("Download interrupted by browser restart");
            self.db.put(Downloads, &item)?;
            interrupted += 1;
        }
        Ok(json!({"interruptedDownloads":interrupted}))
    }

    pub(super) fn session(&mut self, method: &str, p: &Value) -> Result<Value> {
        let id = decode::<Uuid>(&p["tabId"])?;
        let tab = self.tab(id)?;
        if method == "session.bind" {
            if p["profileId"] != json!(tab.profile) || p["engineId"] != tab.engine {
                return Err(Fault::denied());
            }
            let profile = self.profile(tab.profile)?;
            self.require_engine(
                &tab.engine,
                &profile,
                tab.url
                    .as_deref()
                    .is_some_and(|u| domain::is_dashboard(u, profile.id)),
            )?;
            self.active.next_generation += 1;
            let surface = Surface {
                session_id: Uuid::new_v4(),
                generation: self.active.next_generation,
                surface_generation: 1,
                attached: true,
                event_sequence: 0,
                tab_id: id,
                profile_id: tab.profile,
                engine_id: tab.engine,
                navigation_id: None,
                completed: false,
                committed: false,
            };
            self.active.consents.remove(&id);
            self.active.surfaces.insert(id, surface.clone());
            return encode(surface);
        }
        let mut s = self
            .active
            .surfaces
            .get(&id)
            .cloned()
            .ok_or_else(Fault::stale)?;
        if s.session_id != decode::<Uuid>(&p["sessionId"])?
            || p["generation"] != s.generation
            || p.get("profileId")
                .is_some_and(|pid| pid != &json!(s.profile_id))
            || p.get("engineId").is_some_and(|eid| eid != &s.engine_id)
            || tab.engine != s.engine_id
            || tab.profile != s.profile_id
        {
            return Err(Fault::stale());
        }
        if p["surfaceGeneration"] != s.surface_generation {
            return Err(Fault::stale());
        }
        let result = match method {
            "session.media.request" | "session.media.resolve" | "session.media.consume" => {
                return self.media(method, p, &s, &tab);
            }
            "session.close" => {
                self.active.consents.remove(&id);
                self.active.surfaces.remove(&id);
                return ok();
            }
            "surface.acquire" | "surface.detach" => {
                self.active.consents.remove(&id);
                s.surface_generation += 1;
                s.attached = method == "surface.acquire";
                encode(&s)?
            }
            "session.begin" => {
                let seq = decode::<u64>(&p["eventSequence"])?;
                if seq > MAX_SAFE_INTEGER || seq <= s.event_sequence {
                    return Err(Fault::stale());
                }
                let navigation = decode::<Uuid>(&p["navigationId"])?;
                if navigation.is_nil()
                    || self
                        .active
                        .surfaces
                        .values()
                        .any(|other| other.navigation_id == Some(navigation))
                    || self.db.get::<Visit>(History, navigation)?.is_some()
                {
                    return Err(Fault::stale());
                }
                s.event_sequence = seq;
                s.navigation_id = Some(navigation);
                s.completed = false;
                s.committed = false;
                self.active.consents.remove(&id);
                self.active.switches.retain(|_, plan| plan.tab != id);
                encode(&s)?
            }
            "session.event" => {
                let seq = decode::<u64>(&p["eventSequence"])?;
                let navigation = decode::<Uuid>(&p["navigationId"])?;
                if seq > MAX_SAFE_INTEGER
                    || seq <= s.event_sequence
                    || s.navigation_id != Some(navigation)
                {
                    return Err(Fault::stale());
                }
                // A renderer cannot promote a late title/URL reply to a new
                // committed document after a crash. It needs a fresh begin.
                if s.completed && !s.committed {
                    return Err(Fault::stale());
                }
                s.event_sequence = seq;
                let mut event = p.clone();
                // An engine can only describe its own page. Core allocates the history row.
                event["historyEntry"] = Value::Null;
                event["sharedResources"] = Value::Null;
                event["at"] = Value::Null;
                if event["replaySafety"].is_null() {
                    event["replaySafety"] = json!(Replay::RequiresUserConfirmation)
                }
                if event["loadingState"] == "complete" {
                    // A title or favicon callback may arrive after history.clear.
                    // It can update a live tab but must not recreate an erased visit.
                    if event["historyPolicy"] == "suppress" {
                        event["transition"] = Value::Null;
                    } else if s.completed {
                        event["transition"] = self
                            .db
                            .get::<Visit>(History, navigation)?
                            .map_or(Ok(Value::Null), |v| encode(v.transition))?;
                    } else if event["transition"].is_null() {
                        event["transition"] = json!("link");
                    }
                    s.completed = true;
                }
                s.committed = matches!(
                    event["loadingState"].as_str(),
                    Some("interactive" | "complete")
                );
                if matches!(event["loadingState"].as_str(), Some("failed" | "crashed")) {
                    s.completed = true;
                }
                if !s.committed {
                    self.active.consents.remove(&id);
                }
                self.navigate(&event)?
            }
            _ => return Err(unknown()),
        };
        self.active.surfaces.insert(id, s);
        Ok(result)
    }
}
