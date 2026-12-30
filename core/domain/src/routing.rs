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

/// Local paths are instructions to the native shell. They are never engine URLs.
#[derive(Debug, PartialEq, serde::Serialize)]
#[serde(rename_all = "camelCase")]
pub enum NativeAddress {
    Url(String),
    LocalPath(String),
}

/// Web-only input, including dashboard search fields. Do not
/// disclose a path to the search provider if the caller cannot display it.
pub fn address(input: &str) -> Result<String> {
    match native_address(input)? {
        NativeAddress::Url(url) => Ok(url),
        NativeAddress::LocalPath(_) => Err(Fault::invalid("Use the native address bar.")),
    }
}

pub fn native_address(input: &str) -> Result<NativeAddress> {
    let input = input.trim();
    if input.is_empty() || input.len() > MAX_URL || input.chars().any(char::is_control) {
        return Err(Fault::invalid(
            "The address or search is empty, too long or malformed.",
        ));
    }
    // Finder/Explorer and terminals may copy a path with surrounding quotes.
    // Keep quotes in ordinary searches and preserve literal %, # and ? in paths.
    let path = input
        .strip_prefix('"')
        .and_then(|s| s.strip_suffix('"'))
        .or_else(|| input.strip_prefix('\'').and_then(|s| s.strip_suffix('\'')))
        .unwrap_or(input);
    if let Some(path) = local_path(path)? {
        return Ok(NativeAddress::LocalPath(path));
    }
    web_address(input).map(NativeAddress::Url)
}

fn local_path(input: &str) -> Result<Option<String>> {
    let invalid = || Fault::invalid("Expected a local path on this device.");
    let relative = matches!(input, "~" | "." | "..")
        || ["~/", "./", "../"].iter().any(|s| input.starts_with(s));
    let windows_relative = ["~\\", ".\\", "..\\"].iter().any(|s| input.starts_with(s));
    if relative || (cfg!(windows) && windows_relative) {
        if cfg!(windows) && input.contains(':') {
            return Err(invalid());
        }
        return Ok(Some(input.to_owned()));
    }
    let path = if input
        .get(..5)
        .is_some_and(|s| s.eq_ignore_ascii_case("file:"))
    {
        let rest = &input[5..];
        if !rest.starts_with('/') || rest.contains('\\') {
            return Err(invalid());
        }
        // Check before URL normalization can collapse a leading double slash.
        if let Some(authority) = rest.strip_prefix("//") {
            let (host, path) = authority.split_once('/').ok_or_else(invalid)?;
            if (!host.is_empty() && !host.eq_ignore_ascii_case("localhost"))
                || path.starts_with('/')
            {
                return Err(invalid());
            }
        }
        let url = Url::parse(input).map_err(|_| invalid())?;
        if url.host_str().is_some()
            || url.path().starts_with("//")
            || url.query().is_some()
            || url.fragment().is_some()
            || (cfg!(windows) && !url.path().trim_start_matches('/').contains('/'))
        {
            return Err(invalid());
        }
        // Decode exactly once. Encoded separators must not change path structure.
        for escape in url.path().split('%').skip(1) {
            let hex = escape.get(..2).ok_or_else(invalid)?;
            if !hex.bytes().all(|b| b.is_ascii_hexdigit())
                || hex.eq_ignore_ascii_case("2f")
                || (cfg!(windows) && hex.eq_ignore_ascii_case("5c"))
            {
                return Err(invalid());
            }
        }
        url.to_file_path()
            .map_err(|_| invalid())?
            .into_os_string()
            .into_string()
            .map_err(|_| invalid())?
    } else if input.starts_with(['/', '\\']) || windows_relative || drive_path(input) {
        input.to_owned()
    } else {
        return Ok(None);
    };
    // Exclude UNC, device paths and paths specific to another OS. A typo or
    // unsupported path must never fall through to search.
    let local = if cfg!(windows) {
        drive_path(&path) && !path[2..].contains(':')
    } else {
        path.starts_with('/') && !path.starts_with("//")
    };
    if !local || path.chars().any(char::is_control) {
        return Err(invalid());
    }
    Ok(Some(path))
}

fn drive_path(input: &str) -> bool {
    matches!(
        input.as_bytes(),
        [b'a'..=b'z' | b'A'..=b'Z', b':', b'/' | b'\\', ..]
    )
}

fn web_address(input: &str) -> Result<String> {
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
                    | "files"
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
    fn only_the_native_address_bar_can_resolve_paths() {
        for path in ["~", "~/資料 A", ".", "../a#b", "./a%20b"] {
            for input in [
                path.to_owned(),
                format!("  \"{path}\"  "),
                format!("'{path}'"),
            ] {
                assert_eq!(
                    native_address(&input).unwrap(),
                    NativeAddress::LocalPath(path.into())
                );
                assert!(address(&input).is_err());
            }
        }
        for bad in [
            "file:relative",
            "file://server/share",
            "file:////server/share",
            "file://localhost//server/share",
            "file://user@localhost/etc",
            "file:///tmp/a?b",
            "file:///tmp/a#b",
            "file:///tmp/%00",
            "file:///tmp/%0a",
            "file:///tmp/%ff",
            "file:///tmp/%2fetc",
            "file:///tmp/%zz",
            "file:///tmp/%",
            "//server/share",
            r"\\server\share",
            r"\\?\C:\Windows",
            "javascript:alert(1)",
        ] {
            assert!(native_address(bad).is_err(), "{bad}");
            assert!(address(bad).is_err(), "{bad}");
        }
        for (text, expected) in [
            ("example.org/a", "https://example.org/a"),
            ("http://localhost:8000/", "http://localhost:8000/"),
            ("a/b c", "https://www.google.com/search?q=a%2Fb+c"),
            ("a ~ b", "https://www.google.com/search?q=a+%7E+b"),
            (
                "\"exact phrase\"",
                "https://www.google.com/search?q=%22exact+phrase%22",
            ),
        ] {
            assert_eq!(
                native_address(text).unwrap(),
                NativeAddress::Url(expected.into())
            );
            assert_eq!(address(text).unwrap(), expected);
        }
    }

    #[test]
    fn file_urls_decode_once_and_native_paths_are_literal() {
        #[cfg(unix)]
        let (root, path, encoded) = ("/", "/tmp/猫 #?%20", "/tmp/%E7%8C%AB%20%23%3F%2520");
        #[cfg(windows)]
        let (root, path, encoded) = (r"C:\", r"C:\tmp\猫 #%20", "/C:/tmp/%E7%8C%AB%20%23%2520");
        assert_eq!(
            native_address(root).unwrap(),
            NativeAddress::LocalPath(root.into())
        );
        for input in [
            path.into(),
            format!("file://{encoded}"),
            format!("FILE://localhost{encoded}"),
        ] {
            assert_eq!(
                native_address(&input).unwrap(),
                NativeAddress::LocalPath(path.into())
            );
            assert!(address(&input).is_err());
            assert!(web_url(&input).is_err());
            assert!(navigable(&input).is_err());
            assert!(profile_url(&input, Uuid::new_v4()).is_err());
        }
        for input in [r"C:\Users\Name\New Folder", "C:/Users/Name/test.txt"] {
            assert_eq!(native_address(input).is_ok(), cfg!(windows));
            assert!(address(input).is_err());
        }
        #[cfg(windows)]
        for input in [
            r"C:\file:stream",
            r"~\C:\file",
            "file:///C:",
            "file:///C:/%5cfile",
        ] {
            assert!(native_address(input).is_err(), "{input}");
        }
    }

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
