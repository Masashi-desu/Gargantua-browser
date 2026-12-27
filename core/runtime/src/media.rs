//! A media request is bound to the committed main document and the selected
//! native surface. Prompt IDs are not grants. Grants expire and are consumed
//! exactly once immediately before the native permission callback.
use super::*;
use std::{
    collections::BTreeSet,
    time::{Duration, Instant},
};

#[derive(Clone)]
pub(super) struct Consent {
    pub(super) profile: Uuid,
    session: Uuid,
    surface: u64,
    navigation: Uuid,
    origin: String,
    scopes: BTreeSet<String>,
    stage: Stage,
    deadline: Instant,
}

#[derive(Clone, Copy, PartialEq)]
enum Stage {
    Prompt(Uuid),
    Granted(Uuid),
}

fn origin(raw: &str) -> Result<String> {
    let url = domain::web_url(raw)?;
    if url.scheme() != "https" {
        return Err(Fault::denied());
    }
    Ok(url.origin().ascii_serialization())
}

impl Context<'_> {
    fn media_log(
        &self,
        tab: &Tab,
        action: &str,
        scopes: &BTreeSet<String>,
        allowed: bool,
    ) -> Result<()> {
        self.db.put(
            Audit,
            &json!({
                "id":Uuid::new_v4(), "timestamp":now_ms(), "profileID":tab.profile,
                "actor":{"user":{"_0":"local-owner"}}, "action":action,
                "resource":{"kind":"tab","identifier":tab.id},
                "outcome": if allowed {"succeeded"} else {"denied"},
                "metadata":{"scopes":scopes},
            }),
        )
    }
    pub(super) fn media(
        &mut self,
        method: &str,
        p: &Value,
        s: &Surface,
        tab: &Tab,
    ) -> Result<Value> {
        let now = Instant::now();
        let navigation = s.navigation_id.ok_or_else(Fault::stale)?;
        if !s.attached
            || !s.committed
            || p["navigationId"] != json!(navigation)
            || !matches!(tab.loading_state, Loading::Interactive | Loading::Complete)
            || self.window(tab.window)?.selected != Some(tab.id)
        {
            return Err(Fault::stale());
        }
        let source = origin(tab.url.as_deref().ok_or_else(Fault::stale)?)?;
        let scopes = decode::<BTreeSet<String>>(&p["scopes"])?;
        if source != origin(string(&p["origin"])?)?
            || scopes.is_empty()
            || scopes
                .iter()
                .any(|scope| !matches!(scope.as_str(), "media.camera" | "media.microphone"))
        {
            return Err(Fault::denied());
        }

        let grants = self.db.list::<Grant>(Permissions, Filter::All)?;
        let denied = scopes.iter().any(|scope| {
            let decision = domain::evaluate(
                &json!({"user":{"_0":"local-owner"}}),
                Some(tab.profile),
                scope,
                &json!({"host":{"_0":source}}),
                &grants,
                now_ms() as f64,
            );
            !decision["denied"]["_0"]["explicitlyDenied"].is_null()
        });
        self.active.consents.retain(|_, v| v.deadline > now);
        if denied {
            self.active.consents.remove(&tab.id);
            self.media_log(tab, method, &scopes, false)?;
            return Ok(json!({"denied":true}));
        }
        if method == "session.media.request" {
            if self.active.consents.contains_key(&tab.id) {
                return Err(Fault::new(
                    "Busy",
                    "A media permission request is already pending.",
                ));
            }
            let prompt = Uuid::new_v4();
            self.active.consents.insert(
                tab.id,
                Consent {
                    profile: tab.profile,
                    session: s.session_id,
                    surface: s.surface_generation,
                    navigation,
                    origin: source.clone(),
                    scopes,
                    stage: Stage::Prompt(prompt),
                    deadline: now + Duration::from_secs(30),
                },
            );
            return Ok(json!({"promptId":prompt,"origin":source}));
        }

        let consent = self
            .active
            .consents
            .remove(&tab.id)
            .ok_or_else(Fault::stale)?;
        if consent.profile != tab.profile
            || consent.session != s.session_id
            || consent.surface != s.surface_generation
            || consent.navigation != navigation
            || consent.origin != source
            || consent.scopes != scopes
        {
            return Err(Fault::stale());
        }
        match method {
            "session.media.resolve" => {
                if consent.stage != Stage::Prompt(decode(&p["promptId"])?) {
                    return Err(Fault::stale());
                }
                let approved = p["approved"] == true;
                self.media_log(tab, method, &scopes, approved)?;
                if !approved {
                    return Ok(json!({"denied":true}));
                }
                let reference = Uuid::new_v4();
                self.active.consents.insert(
                    tab.id,
                    Consent {
                        deadline: now + Duration::from_secs(3),
                        stage: Stage::Granted(reference),
                        ..consent
                    },
                );
                Ok(json!({"grantRef":reference}))
            }
            "session.media.consume" => {
                if consent.stage != Stage::Granted(decode(&p["grantRef"])?) {
                    return Err(Fault::stale());
                }
                self.media_log(tab, method, &scopes, true)?;
                Ok(json!({"allowed":true}))
            }
            _ => Err(unknown()),
        }
    }
}
