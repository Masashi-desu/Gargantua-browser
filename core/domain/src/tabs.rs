use gargantua_contracts::*;
use std::collections::HashSet;
use uuid::Uuid;

pub fn validate_window(window: &Window, tabs: &[Tab]) -> Result<()> {
    let ids: HashSet<_> = window.tabs.iter().copied().collect();
    if ids.len() != window.tabs.len()
        || window.selected.is_some_and(|id| !ids.contains(&id))
        || ids.len() != tabs.len()
        || tabs
            .iter()
            .any(|t| t.window != window.id || t.profile != window.profile || !ids.contains(&t.id))
    {
        return Err(Fault::reference(
            "Inconsistent tab selection, order or profile.",
        ));
    }
    Ok(())
}
pub fn check_revision(tab: &Tab, revision: Option<u64>) -> Result<()> {
    if revision.is_some_and(|value| value != tab.revision) {
        Err(Fault::conflict(tab.revision))
    } else {
        Ok(())
    }
}
pub fn close(window: &mut Window, tab: &Tab, at: f64) -> Result<()> {
    if window.id != tab.window || window.profile != tab.profile || !window.tabs.contains(&tab.id) {
        return Err(Fault::reference("Window does not own the tab."));
    }
    window.tabs.retain(|item| *item != tab.id);
    if window.selected == Some(tab.id) {
        window.selected = window.tabs.last().copied()
    }
    window.updated_at = at;
    Ok(())
}
pub fn plan(tab: &Tab, id: Uuid, target: String, at: f64) -> Result<SwitchPlan> {
    if tab.engine == target {
        return Err(Fault::new("EngineAlreadyActive", "Engine is already active.").entity(target));
    }
    let url = tab
        .url
        .as_deref()
        .ok_or_else(|| Fault::new("TabHasNoURL", "The tab has no URL.").entity(tab.id))?;
    let safety = tab.replay_safety.unwrap_or_default();
    if safety != Replay::SafeGet
        || (!crate::is_dashboard(url, tab.profile) && crate::web_url(url).is_err())
    {
        let reason = if safety == Replay::RequiresUserConfirmation {
            "requiresUserConfirmation"
        } else {
            "prohibited"
        };
        return Err(Fault::new("UnsafeNavigationReplay", reason).entity(tab.id));
    }
    Ok(SwitchPlan {
        id,
        tab: tab.id,
        profile: tab.profile,
        source: tab.engine.clone(),
        target,
        url: url.into(),
        shared_resources: tab.shared_resources.clone(),
        replay_safety: safety,
        tab_revision: tab.updated_at,
        expected_revision: tab.revision,
        created_at: at,
    })
}
pub fn commit(tab: &mut Tab, plan: &SwitchPlan, at: f64) -> Result<()> {
    if tab.profile != plan.profile
        || tab.id != plan.tab
        || tab.url.as_ref() != Some(&plan.url)
        || tab.revision != plan.expected_revision
        || tab.engine != plan.source
        || tab.replay_safety != Some(Replay::SafeGet)
    {
        return Err(
            Fault::new("StaleEngineSwitch", "The switch is no longer current.").entity(plan.id),
        );
    }
    tab.engine = plan.target.clone();
    tab.loading_state = Loading::Complete;
    tab.updated_at = at;
    tab.revision += 1;
    Ok(())
}
