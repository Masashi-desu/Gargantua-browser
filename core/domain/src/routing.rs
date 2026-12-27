use gargantua_contracts::*;
use serde_json::{Value, json};
use std::collections::BTreeSet;
use url::Url;
use uuid::Uuid;

pub fn web_url(input: &str) -> Result<Url> {
    if input.len() > MAX_URL
        || input.trim() != input
        || input.contains('\\')
        || input.chars().any(char::is_control)
    {
        return Err(Fault::invalid("Expected a bounded HTTP(S) URL."));
    }
    let url = Url::parse(input).map_err(|_| Fault::invalid("Malformed URL."))?;
    // The engine receives the serialized form. Percent encoding and IDNA can
    // increase its size beyond the limit enforced on subsequent callbacks.
    if url.as_str().len() > MAX_URL {
        return Err(Fault::invalid("The serialized URL is too long."));
    }
    // A nested URL in the query must not supply the outer URL's missing "//".
    let authority = input
        .split_once(':')
        .and_then(|(_, rest)| rest.strip_prefix("//"))
        .and_then(|rest| rest.split(['/', '?', '#']).next());
    if !matches!(url.scheme(), "http" | "https")
        || url.host().is_none()
        || !url.username().is_empty()
        || url.password().is_some()
        || authority.is_none_or(|a| a.is_empty() || a.contains('@'))
    {
        return Err(Fault::invalid(
            "Expected an absolute HTTP(S) URL without credentials.",
        ));
    }
    Ok(url)
}
/// Address-bar text is the only input that may turn into a search. Renderer events,
/// handoff records and external opens must already be valid URLs.
pub fn address(input: &str) -> Result<String> {
    let input = input.trim();
    if input.is_empty() || input.len() > MAX_URL || input.chars().any(char::is_control) {
        return Err(Fault::invalid(
            "The address or search is empty, too long or malformed.",
        ));
    }
    let first = input.split(['/', '?', '#']).next().unwrap_or_default();
    if input.contains("://") {
        return Ok(web_url(input)?.into());
    }
    let bare_host = first.split(':').next().unwrap_or_default();
    let host_like = bare_host.contains('.')
        || bare_host.eq_ignore_ascii_case("localhost")
        || first.starts_with('[');
    if host_like && !first.contains(char::is_whitespace) {
        let url = web_url(&format!("https://{input}"))?;
        return Ok(url.into());
    }
    if first.contains(':') && !first.contains(char::is_whitespace) {
        return Err(Fault::invalid("Unsupported scheme."));
    }
    let mut url = web_url("https://www.google.com/search")?;
    url.query_pairs_mut().append_pair("q", input);
    if url.as_str().len() > MAX_URL {
        return Err(Fault::invalid("Search query too long."));
    }
    Ok(url.into())
}

pub fn is_dashboard(url: &str, profile: Uuid) -> bool {
    url == DASHBOARD || url == format!("gargantua-dashboard://{profile}/index.html")
}

pub fn profile_url(url: &str, profile: Uuid) -> Result<()> {
    if is_dashboard(url, profile) {
        return Ok(());
    }
    navigable(url)
}

pub fn navigable(s: &str) -> Result<()> {
    if s == DASHBOARD
        || s == "about:blank"
        || s == "gargantua://settings"
        || s.strip_prefix("gargantua://settings/").is_some_and(|v| {
            matches!(
                v,
                "profile"
                    | "design"
                    | "browser"
                    | "permissions"
                    | "launcher"
                    | "bookmarks"
                    | "activity"
                    | "database"
                    | "workspace"
                    | "extensions"
                    | "routing"
                    | "automation"
                    | "sync"
            )
        })
    {
        return Ok(());
    }
    web_url(s).map(|_| ())
}
pub fn matches(pattern: &Pattern, raw: &str) -> bool {
    let Ok(url) = Url::parse(raw) else {
        return false;
    };
    let actual = url.host_str().unwrap_or("");
    match pattern {
        Pattern::Exact { url } => raw == url,
        Pattern::Origin { scheme, host, port } => {
            url.scheme().eq_ignore_ascii_case(scheme)
                && actual.eq_ignore_ascii_case(host)
                && url.port_or_known_default()
                    == port.or_else(|| match url.scheme() {
                        "https" => Some(443),
                        "http" => Some(80),
                        _ => None,
                    })
        }
        Pattern::Host {
            host,
            include_subdomains,
        } => {
            let name = host.to_ascii_lowercase();
            !name.is_empty()
                && (actual.eq_ignore_ascii_case(&name)
                    || *include_subdomains
                        && actual.strip_suffix(&name).is_some_and(|s| s.ends_with('.')))
        }
        Pattern::PathPrefix { host, path } => {
            actual.eq_ignore_ascii_case(host) && url.path().starts_with(path)
        }
        Pattern::Scheme { scheme } => url.scheme().eq_ignore_ascii_case(scheme),
    }
}

pub fn selected_engine<'a>(
    current_profile: Uuid,
    target_profile: Uuid,
    current: &'a str,
    preferred: &'a str,
    rule: Option<&'a str>,
) -> &'a str {
    rule.unwrap_or(if current_profile == target_profile {
        current
    } else {
        preferred
    })
}

/// An external request and a location-bar edit deliberately have different defaults.
pub fn route(
    raw: &str,
    current: Option<Uuid>,
    profiles: &[Profile],
    rules: &[Rule],
    policy: &Policy,
) -> Value {
    let mut ordered = profiles.iter().collect::<Vec<_>>();
    ordered.sort_by(|a, b| a.created_at.total_cmp(&b.created_at).then(a.id.cmp(&b.id)));
    let ids: Vec<_> = ordered.iter().map(|p| p.id).collect();
    let available: BTreeSet<_> = ids.iter().copied().collect();
    let mut matching: Vec<_> = rules
        .iter()
        .filter(|r| {
            policy.url_rule_handling == RuleHandling::ExplicitlyEnabled
                && r.is_enabled
                && r.was_explicitly_approved
                && r.profile.is_none_or(|p| available.contains(&p))
                && current.is_none_or(|p| available.contains(&p))
                && matches(&r.pattern, raw)
        })
        .collect();
    matching.sort_by(|a, b| {
        b.priority
            .cmp(&a.priority)
            .then_with(|| a.created_at.total_cmp(&b.created_at))
            .then(a.id.cmp(&b.id))
    });
    if let Some(&first) = matching.first() {
        matching.retain(|r| r.priority == first.priority);
        let outcomes: BTreeSet<_> = matching
            .iter()
            .map(|r| (r.profile.or(current), r.engine.as_deref()))
            .collect();
        if outcomes.len() > 1 {
            let variants: BTreeSet<_> = matching
                .iter()
                .filter_map(|r| r.engine.as_deref())
                .collect();
            let engine = if variants.len() == 1 {
                variants.first().copied()
            } else {
                None
            };
            return if current.is_some() {
                json!({"conflictingRules":{"availableProfileIDs":ids,"suggestedEngineID":engine}})
            } else {
                json!({"requiresUserSelection":{"availableProfileIDs":ids,"suggestedEngineID":engine}})
            };
        }
        if let Some(id) = first.profile.or(current) {
            return json!({"resolved":{"profileID":id,"engineID":first.engine,"matchedRuleID":first.id,"reason":"explicitURLRule"}});
        }
        return json!({"requiresUserSelection":{"availableProfileIDs":ids,"suggestedEngineID":first.engine,"matchedRuleID":first.id}});
    }
    if let Some(id) = current {
        return json!({"resolved":{"profileID":id}});
    }
    if let DefaultProfile::ExplicitlySelected { id } = policy.default_profile
        && available.contains(&id)
    {
        return json!({"resolved":{"profileID":id,"reason":"explicitDefault"}});
    }
    json!({"requiresUserSelection":{"availableProfileIDs":ids}})
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn require_a_real_authority_and_bound_the_serialized_address() {
        for bad in [
            "https:example.test/?next=https://second.test/",
            "http:/example.test/https://second.test/",
            "https://example.test/a\u{1f}b",
        ] {
            assert!(web_url(bad).is_err(), "{bad}");
            assert!(address(bad).is_err(), "{bad}");
        }
        let base = "https://example.test/";
        let expanded = format!("{base}{}", "猫".repeat(1000));
        assert!(expanded.len() < MAX_URL);
        assert!(web_url(&expanded).is_err());
        assert!(address(&expanded).is_err());
        let exact = format!("{base}{}", "a".repeat(MAX_URL - base.len()));
        assert_eq!(address(&exact).unwrap(), exact);
        assert_eq!(
            address("HTTPS://EXAMPLE.test/?next=https://second.test/").unwrap(),
            "https://example.test/?next=https://second.test/"
        );
    }

    #[test]
    fn network_boundary() {
        for bad in [
            "javascript:alert(0)",
            "file:///tmp/x",
            "https://a:b@host/",
            "https://@example.org",
            "https:\\example.org/a",
            "https:///x",
            "http://ns\nname.org",
            "http:foo",
        ] {
            assert!(web_url(bad).is_err(), "{bad}");
        }
        assert!(web_url("https://example.com/a?q=@x").is_ok());
        let hosts = Pattern::Host {
            host: "EXAMPLE.com".into(),
            include_subdomains: true,
        };
        assert!(matches(&hosts, "https://m.example.com/"));
        assert!(!matches(&hosts, "https://notexample.com/"));
        assert!(!matches(&hosts, "https://example.com.other/"));
    }
}
