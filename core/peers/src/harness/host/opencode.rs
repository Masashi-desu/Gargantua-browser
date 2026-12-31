//! The model menu is the installed OpenCode CLI's catalog. A connection is
//! never a separate harness, project namespace or chat history.
use super::{LlmProvider, Preferences, model_id, models::Model};
use serde_json::json;
use std::{
    collections::{BTreeMap, BTreeSet},
    env,
    path::PathBuf,
    process::Command,
};

// These have dedicated terms and key issuance links. Other connections
// must be advertised by the installed CLI before we can register a key.
pub(super) const SERVICES: [&str; 3] = ["groq", "openrouter", "google"];

pub(super) fn service_id(id: &str) -> bool {
    (1..=128).contains(&id.len())
        && id.as_bytes()[0].is_ascii_alphanumeric()
        && id
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || b"-_.".contains(&b))
        && !id.contains("..")
        && !id.ends_with('.')
}

pub(super) fn valid_key(id: &str, key: &str) -> bool {
    if key.is_empty() || key.len() > 4096 || !key.bytes().all(|b| b.is_ascii_graphic()) {
        return false;
    }
    let plain = |b: u8| b.is_ascii_alphanumeric() || b"-_".contains(&b);
    match id {
        "groq" | "openrouter" => {
            (20..=256).contains(&key.len())
                && key.starts_with(if id == "groq" { "gsk_" } else { "sk-or-v1-" })
                && key.bytes().all(plain)
        }
        // AI Studio issues authorization keys as well as standard API keys.
        "google" => {
            key.len() >= 20
                && (key.starts_with("AIza") || key.starts_with("AQ."))
                && key.bytes().all(|b| plain(b) || b".=".contains(&b))
        }
        // Do not accidentally forward one of the guided keys to a different integration.
        _ => !["gsk_", "sk-or-v1-", "AIza", "AQ."]
            .iter()
            .any(|prefix| key.starts_with(prefix)),
    }
}

pub(super) fn config_dir() -> Option<PathBuf> {
    env::var_os("XDG_CONFIG_HOME")
        .map(PathBuf::from)
        .filter(|p| p.is_absolute())
        .or_else(|| env::home_dir().map(|p| p.join(".config")))
        .map(|p| p.join("opencode"))
}

fn split(id: &str) -> Option<(&str, &str)> {
    let (service, model) = id.split_once('/')?;
    (model_id(id) && !model.is_empty() && !model.ends_with('/') && !id.contains(":/"))
        .then_some((service, model))
}

pub(super) fn llm_provider(id: &str) -> LlmProvider {
    let name = match id {
        "groq" => "Groq",
        "openrouter" => "OpenRouter",
        "opencode" => "OpenCode",
        "opencode-go" => "OpenCode Go",
        "anthropic" => "Anthropic",
        "google" => "Google",
        "openai" => "OpenAI",
        other => other,
    };
    LlmProvider {
        id: id.into(),
        name: name.into(),
    }
}

// Keep the route tag in the label even when OpenCode gives variants the
// same display name. Pricing is not part of route selection.
pub(super) fn display_name(model: &str, title: Option<&str>) -> String {
    let (publisher, leaf) = model.rsplit_once('/').unwrap_or(("", model));
    let (base, tag) = leaf
        .split_once(':')
        .map_or((leaf, None), |(id, tag)| (id, Some(tag)));
    let name = title.unwrap_or(match (publisher, base) {
        ("openai", "gpt-oss-120b") => "GPT-OSS 120B",
        ("openai", "gpt-oss-20b") => "GPT-OSS 20B",
        ("google", "gemma-4-31b-it") => "Gemma 4 31B",
        ("google", "gemma-4-26b-a4b-it") => "Gemma 4 26B A4B",
        _ => base,
    });
    if let Some(tag) = tag
        && !name.ends_with(&format!(":{tag}"))
        && !name.ends_with(&format!("({tag})"))
    {
        return format!("{name}:{tag}");
    }
    name.to_owned()
}

pub(super) fn catalog(available: &str) -> Vec<Model> {
    let mut seen = BTreeSet::new();
    let mut names = BTreeMap::new();
    let routes: Vec<_> = available
        .lines()
        .map(str::trim)
        .filter_map(|id| {
            let (provider, model) = split(id)?;
            if !seen.insert(id) {
                return None;
            }
            let name = display_name(model, None);
            *names.entry((provider, name.clone())).or_insert(0) += 1;
            Some((id, provider, model, name))
        })
        .collect();
    // A publisher prefix is useful only for a collision inside one service.
    // Check before filtering hidden choices to keep labels stable.
    routes
        .into_iter()
        .map(|(id, provider, model, name)| {
            let namespace = if names[&(provider, name.clone())] > 1 {
                model.rsplit_once('/').map(|(ns, _)| ns.into())
            } else {
                None
            };
            Model {
                id: id.into(),
                name,
                llm_provider: Some(llm_provider(provider)),
                namespace,
                ..Default::default()
            }
        })
        .collect()
}

pub(super) fn valid(settings: &Preferences) -> bool {
    // Preferences can be loaded before OpenCode is running. Selection checks
    // the variant against the current model before the first ACP prompt.
    settings.visibility.keys().all(|id| split(id).is_some())
        && settings
            .model
            .as_deref()
            .is_none_or(|id| split(id).is_some())
        && settings.effort.as_deref().is_none_or(service_id)
}

pub(super) fn environment(cmd: &mut Command) {
    // Use the user's existing OpenCode accounts, models and sessions. Keep
    // ACP on private stdio and ignore project-local overrides of providers.
    for name in [
        "XDG_DATA_HOME",
        "XDG_CONFIG_HOME",
        "XDG_STATE_HOME",
        "XDG_CACHE_HOME",
    ] {
        if let Some(value) = env::var_os(name).filter(|v| std::path::Path::new(v).is_absolute()) {
            cmd.env(name, value);
        }
    }
    if let Some(value) = env::var_os("OPENCODE_DISABLE_FREE_MODELS") {
        cmd.env("OPENCODE_DISABLE_FREE_MODELS", value);
    }
    let config = json!({
        "update":"disable", "share":"disabled", "automations":false,
        "agents":{"title":{"disabled":true},"summary":{"disabled":true}},
        "compaction":{"background":false},
        "policies":[
            {"action":"experimental.permission.save","resource":"*","effect":"deny"},
            {"action":"experimental.server.pair","resource":"*","effect":"deny"},
            {"action":"mcp.use","resource":"*","effect":"deny"},
            {"action":"plugin.use","resource":"*","effect":"deny"},
            {"action":"websearch.use","resource":"*","effect":"deny"}
        ],
        "permissions":[
            {"action":"shell","resource":"*","effect":"ask"},
            {"action":"edit","resource":"*","effect":"ask"},
            {"action":"external_directory","resource":"*","effect":"ask"},
            {"action":"read","resource":"*.env","effect":"deny"},
            {"action":"read","resource":"**/.local/share/opencode/**","effect":"deny"},
            {"action":"read","resource":"**/.config/opencode/**","effect":"deny"},
            {"action":"subagent","resource":"*","effect":"deny"},
            {"action":"generate_image","resource":"*","effect":"deny"},
            {"action":"websearch","resource":"*","effect":"deny"}
        ]
    });
    cmd.env("OPENCODE_DISABLE_PROJECT_CONFIG", "1")
        .env("OPENCODE_DISABLE_CLAUDE_CODE", "1")
        .env("OPENCODE_DISABLE_AUTOUPDATE", "1")
        .env("OPENCODE_DISABLE_TELEMETRY", "1")
        .env("OPENCODE_CONFIG_CONTENT", config.to_string());
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn credentials_are_bound_to_the_intended_connection() {
        for (service, key) in [
            ("groq", "gsk_offline_fixture_marker"),
            ("openrouter", "sk-or-v1-offline_fixture_marker"),
            ("google", "AIza_offline_fixture_marker"),
            ("google", "AQ.offline.fixture_marker-123="),
        ] {
            assert!(valid_key(service, key));
            assert!(!valid_key("other", key));
            assert!(!valid_key(service, &format!("{key}\n")));
            for other in SERVICES {
                assert_eq!(service == other, valid_key(other, key));
            }
        }
        assert!(valid_key("google", &format!("AQ.{}", "x".repeat(300))));
        assert!(!valid_key("google", "AQ.short"));
        assert!(valid_key("example", "test:abc/xyz="));
        assert!(!valid_key("example", &"x".repeat(4097)));
        for id in ["", "--other", "a..b", "host.", "a/b", "a b", "a\nb", "a:b"] {
            assert!(!service_id(id));
        }
        assert!(service_id("example.ai"));
    }

    #[test]
    fn routes_with_the_same_model_keep_distinct_selection_and_visibility() {
        use super::super::{Provider, Reply};
        let models = catalog("groq/openai/gpt-oss-20b\nopenrouter/openai/gpt-oss-20b");
        let mut menu = Reply::default();
        let mut prefs = Preferences::default();
        prefs.menu(&models, &mut menu);
        assert_eq!(menu.models[0].name, menu.models[1].name);
        for choice in &menu.models {
            assert!(choice.valid(Provider::Opencode));
            assert!(!choice.valid(Provider::Grok));
            assert_eq!(
                prefs
                    .select(&models, Some(&choice.id), true)
                    .unwrap()
                    .unwrap()
                    .model,
                choice.id
            );
        }
        menu.models[0].llm_provider = menu.models[1].llm_provider.clone();
        assert!(!menu.models[0].valid(Provider::Opencode));
        prefs.visibility.insert(models[0].id.clone(), false);
        prefs.menu(&models, &mut menu);
        assert_eq!(menu.models.len(), 1);
        assert_eq!(menu.models[0].id, models[1].id);
        assert_eq!(
            menu.models[0].llm_provider.as_ref().unwrap().name,
            "OpenRouter"
        );
    }

    #[test]
    fn id_only_catalog_keeps_both_variants_without_inventing_capabilities() {
        let models =
            catalog("openrouter/google/gemma-4-31b-it\nopenrouter/google/gemma-4-31b-it:free");
        assert_eq!(models[0].name, "Gemma 4 31B");
        assert_eq!(models[1].name, "Gemma 4 31B:free");
        assert!(models.iter().all(|m| m.efforts.is_empty()));
    }

    #[test]
    fn only_ambiguous_choices_need_a_publisher_label() {
        let models =
            catalog("company/alpha/v1\ncompany/beta/v1\ncompany/alpha/v2\nsecond/alpha/v1");
        assert_eq!(models[0].name, "v1");
        assert_eq!(models[0].namespace.as_deref(), Some("alpha"));
        assert_eq!(models[1].namespace.as_deref(), Some("beta"));
        assert!(models[2].namespace.is_none());
        assert!(models[3].namespace.is_none());
    }

    #[test]
    fn actual_cli_entries_share_one_picker_without_a_price_assumption() {
        let models = catalog(
            "opencode/test-free\ngroq/openai/gpt-oss-20b\nopenrouter/~deepseek/deepseek-latest\ncustom/local-2027\ncustom/local-2027\nnot a model\nhttps://invalid\n../../escape\na/\n",
        );
        assert_eq!(models.len(), 4);
        assert!(models.iter().all(|m| !m.is_default));
        assert_eq!(models[1].name, "GPT-OSS 20B");
        assert_eq!(models[1].llm_provider.as_ref().unwrap().name, "Groq");
        assert!(models[1].namespace.is_none());
        assert_eq!(models[2].id, "openrouter/~deepseek/deepseek-latest");
        assert!(models[2].namespace.is_none());
        assert_eq!(models[2].name, "deepseek-latest");
        assert_eq!(models[3].name, "local-2027");
        assert_eq!(models[3].llm_provider.as_ref().unwrap().id, "custom");
        assert!(models[3].namespace.is_none());
        assert!(models[3].efforts.is_empty());
        let many = (0..850)
            .map(|i| format!("provider/m{i}\n"))
            .collect::<String>();
        assert_eq!(catalog(&many).len(), 850);
    }
}
