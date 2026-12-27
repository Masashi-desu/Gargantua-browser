use gargantua_contracts::*;
use serde_json::{Value, json};
use std::collections::{HashMap, HashSet};
use uuid::Uuid;

/// A wildcard only covers the operations supported by this protocol version.
pub fn known_scope(scope: &str) -> bool {
    matches!(
        scope,
        "audit.read"
            | "tabs.read"
            | "tabs.control"
            | "page.read"
            | "page.control"
            | "page.screenshot"
            | "profiles.read"
            | "profiles.control"
            | "history.read"
            | "history.write"
            | "bookmarks.read"
            | "bookmarks.write"
            | "launcher.read"
            | "launcher.write"
            | "downloads.control"
            | "data.read"
            | "data.write"
            | "workspace.read"
            | "workspace.write"
            | "terminal.execute"
            | "network.external"
            | "developer-tools.control"
            | "agent.operate"
            | "media.camera"
            | "media.microphone"
    )
}

/// Scope is the intersection of actor, profile, operation, resource and time.
/// A denial from *any* applicable grant wins over all successful matches.
pub fn evaluate(
    subject: &Value,
    profile: Option<Uuid>,
    scope: &str,
    resource: &Value,
    grants: &[Grant],
    at: f64,
) -> Value {
    if !known_scope(scope) {
        return json!({"denied":{"_0":{"noMatchingGrant":{}}}});
    }
    let mut allows = Vec::new();
    for g in grants {
        if g.subject != *subject
            || (g.profile.is_some() && g.profile != profile)
            || (g.scope != "*" && g.scope != scope)
            || g.expires_at.is_some_and(|v| v <= at)
        {
            continue;
        }
        let applies = g.resource == json!({"application":{}})
            || if let Some(granted) = g.resource.get("profile") {
                profile.is_some_and(|id| granted["_0"] == json!(id))
            } else {
                g.resource == *resource
            };
        if !applies {
            continue;
        }
        if g.decision == Decision::Deny {
            return json!({"denied":{"_0":{"explicitlyDenied":{"_0":g.id}}}});
        }
        allows.push(g.id);
    }
    if allows.is_empty() {
        json!({"denied":{"_0":{"noMatchingGrant":{}}}})
    } else {
        json!({"allowed":{"matchingGrantIDs":allows}})
    }
}

pub fn validate_bookmarks(items: &[Bookmark]) -> Result<()> {
    let nodes: HashMap<_, _> = items.iter().map(|item| (item.id, item)).collect();
    let mut verified = HashSet::new();
    for start in items {
        let mut node = start;
        let mut path = HashSet::new();
        while let Some(id) = node.parent {
            if verified.contains(&node.id) {
                break;
            }
            if !path.insert(node.id) {
                return Err(Fault::reference("Bookmark folders cannot contain a cycle."));
            }
            let parent = nodes
                .get(&id)
                .ok_or(Fault::reference("Bookmark parent is missing."))?;
            if parent.profile != node.profile || parent.root != node.root || parent.url.is_some() {
                return Err(Fault::reference(
                    "Expected a folder in the same profile and root.",
                ));
            }
            node = parent;
        }
        verified.extend(path);
    }
    Ok(())
}
pub fn check_engine(desc: &Engine, private: bool, dashboard: bool) -> Result<()> {
    let has = |k: &str| desc.capabilities.contains(k);
    let storage = if private || dashboard {
        "storage.ephemeral"
    } else {
        "storage.profile-persistent"
    };
    if !(has("surface.native") || has("surface.offscreen"))
        || !has(storage)
        || (dashboard && !(has("dashboard.render") && has("dashboard.api")))
    {
        return Err(Fault::unavailable());
    }
    Ok(())
}

pub fn check_record_key(raw: &str) -> Result<()> {
    if raw.is_empty()
        || raw.len() > 128
        || !raw
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'.' | b'-' | b'_'))
    {
        return Err(Fault::invalid("Invalid namespace."));
    }
    Ok(())
}
