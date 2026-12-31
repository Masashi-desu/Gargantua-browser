//! Project the CLI catalogs onto the small set of options the
//! browser can actually apply. Peers see the visible choices without local credentials or preferences.
use super::{Issue, LlmProvider, ModelChoice, Provider, Reply, Result, catalog::short, model_id};
use serde::{Deserialize, Serialize};
use serde_json::Value;
use std::collections::{BTreeMap, BTreeSet};

pub(super) const LIMIT: usize = 512;

#[derive(Clone, Default, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(default, rename_all = "camelCase", deny_unknown_fields)]
pub struct Preferences {
    pub model: Option<String>,
    pub effort: Option<String>,
    pub service_tier: Option<String>,
    pub summary: Option<String>,
    pub web_search: Option<String>,
    pub context_window: Option<u64>,
    pub rules: Option<String>,
    pub mode: Option<String>,
    pub visibility: BTreeMap<String, bool>,
    pub custom: Vec<String>,
}

impl Preferences {
    pub fn valid(&self, provider: Provider) -> bool {
        (provider.uses_opencode() || self.mode.is_none())
            && self.visibility.len() <= provider.model_limit()
            && self.visibility.keys().all(|s| model_id(s))
            && self.custom.len() <= 64
            && self.custom.iter().all(|s| model_id(s))
            && self.custom.iter().collect::<BTreeSet<_>>().len() == self.custom.len()
            && self
                .model
                .as_deref()
                .is_none_or(|id| model_id(id) && self.visibility.get(id) != Some(&false))
            && self
                .effort
                .as_deref()
                .is_none_or(|e| self.model.is_some() && model_id(e))
            && match provider {
                Provider::Opencode => {
                    self.rules.is_none()
                        && self.context_window.is_none()
                        && self.service_tier.is_none()
                        && self.web_search.is_none()
                        && self.summary.is_none()
                        && self.custom.is_empty()
                        && matches!(self.mode.as_deref(), None | Some("plan" | "build"))
                        && super::opencode::valid(self)
                }
                Provider::Codex => {
                    self.rules.is_none()
                        && self.context_window.is_none()
                        && self
                            .service_tier
                            .as_deref()
                            .is_none_or(|e| self.model.is_some() && model_id(e))
                        && matches!(
                            self.summary.as_deref(),
                            None | Some("none" | "auto" | "concise" | "detailed")
                        )
                        && matches!(
                            self.web_search.as_deref(),
                            None | Some("disabled" | "cached" | "live")
                        )
                }
                Provider::Grok => {
                    self.service_tier.is_none()
                        && self.summary.is_none()
                        && self.web_search.is_none()
                        && self
                            .context_window
                            .is_none_or(|n| self.model.is_some() && n > 0 && n <= i32::MAX as u64)
                        && self
                            .rules
                            .as_deref()
                            .is_none_or(|s| s.len() <= 8192 && !s.contains('\0'))
                }
            }
    }

    fn visible(&self, id: &str, hidden: bool) -> bool {
        self.visibility.get(id).copied().unwrap_or(!hidden)
    }

    pub(super) fn menu(&self, models: &[Model], reply: &mut Reply) {
        reply.models = models
            .iter()
            .filter(|m| self.visible(&m.id, m.hidden))
            .map(|m| ModelChoice {
                id: m.id.clone(),
                name: m.name.clone(),
                llm_provider: m.llm_provider.clone(),
                namespace: m.namespace.clone(),
            })
            .collect();
        for id in &self.custom {
            if self.visible(id, false) && !models.iter().any(|m| &m.id == id) {
                reply.models.push(ModelChoice {
                    id: id.clone(),
                    name: id.clone(),
                    ..Default::default()
                });
            }
        }
        reply.default_model = self
            .model
            .clone()
            .filter(|id| reply.models.iter().any(|m| &m.id == id));
    }

    /// Defaults apply only at creation. An explicit selection on an existing
    /// conversation is checked again, even if the client has a stale menu.
    pub(super) fn select(
        &self,
        models: &[Model],
        requested: Option<&str>,
        new: bool,
    ) -> Result<Option<Selection>> {
        let Some(id) = requested.or(self.model.as_deref().filter(|_| new)) else {
            return Ok(None);
        };
        let item = models.iter().find(|m| m.id == id);
        if !self.visible(id, item.is_some_and(|m| m.hidden))
            || (item.is_none() && !self.custom.iter().any(|s| s == id))
        {
            return Err(Issue::InvalidModel);
        }
        let mut result = Selection {
            model: id.to_owned(),
            ..Default::default()
        };
        if self.model.as_deref() == Some(id) {
            if self
                .effort
                .as_deref()
                .is_some_and(|s| !item.is_some_and(|m| m.efforts.iter().any(|e| e.id == s)))
                || self
                    .service_tier
                    .as_deref()
                    .is_some_and(|s| !item.is_some_and(|m| m.tiers.iter().any(|t| t.id == s)))
                || self
                    .context_window
                    .is_some_and(|n| !item.is_some_and(|m| m.windows.contains(&n)))
            {
                return Err(Issue::InvalidModel);
            }
            result.effort.clone_from(&self.effort);
            result.tier.clone_from(&self.service_tier);
            result.window = self.context_window;
        }
        Ok(Some(result))
    }
}

#[derive(Default, Debug)]
pub(super) struct Selection {
    pub model: String,
    pub effort: Option<String>,
    pub tier: Option<String>,
    pub window: Option<u64>,
}

#[derive(Debug, Default, Serialize)]
#[serde(rename_all = "camelCase")]
pub(super) struct Model {
    pub id: String,
    pub name: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub llm_provider: Option<LlmProvider>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub namespace: Option<String>,
    pub hidden: bool,
    pub is_default: bool,
    pub efforts: Vec<ModelChoice>,
    pub tiers: Vec<ModelChoice>,
    pub context: Option<u64>,
    pub windows: Vec<u64>,
}

fn label(value: &Value, fallback: &str) -> String {
    let text = short(value.as_str().unwrap_or_default(), 96);
    if text.is_empty() || text.chars().any(char::is_control) {
        fallback.to_string()
    } else {
        text
    }
}

fn choices(value: &Value, key: &str, title: &str) -> Vec<ModelChoice> {
    let mut seen = BTreeSet::new();
    value
        .as_array()
        .into_iter()
        .flatten()
        .filter_map(|row| {
            let id = row[key]
                .as_str()
                .or(row.as_str())
                .filter(|id| model_id(id) && seen.insert(*id))?;
            Some(ModelChoice {
                id: id.into(),
                name: label(&row[title], id),
                ..Default::default()
            })
        })
        .take(16)
        .collect()
}

pub(super) fn codex_model(row: &Value) -> Option<Model> {
    let id = row["model"]
        .as_str()
        .or(row["id"].as_str())
        .filter(|s| model_id(s))?;
    Some(Model {
        id: id.into(),
        name: label(&row["displayName"], id),
        is_default: row["isDefault"] == true,
        hidden: row["hidden"] == true,
        efforts: choices(&row["supportedReasoningEfforts"], "reasoningEffort", "name"),
        tiers: choices(&row["serviceTiers"], "id", "name"),
        ..Default::default()
    })
}

pub(super) fn grok_models(state: &Value) -> Option<Vec<Model>> {
    let rows = state["availableModels"].as_array()?;
    let mut seen = BTreeSet::new();
    let mut result = vec![];
    for row in rows {
        let Some(id) = row["modelId"]
            .as_str()
            .filter(|s| model_id(s) && seen.insert(*s))
        else {
            continue;
        };
        let meta = &row["_meta"];
        let mut efforts = choices(&meta["reasoningEfforts"], "id", "label");
        // Grok's session_config.rs advertises these selectors for older
        // models with the capability flag but no per-model menu.
        if efforts.is_empty() && meta["supportsReasoningEffort"] == true {
            efforts = ["minimal", "low", "medium", "high", "xhigh"]
                .map(|s| ModelChoice {
                    id: s.into(),
                    name: s.into(),
                    ..Default::default()
                })
                .to_vec();
        }
        let mut windows: Vec<_> = meta["contextWindows"]
            .as_array()
            .into_iter()
            .flatten()
            .filter_map(Value::as_u64)
            .filter(|&n| n > 0 && n <= i32::MAX as u64)
            .take(16)
            .collect();
        windows.sort_unstable();
        windows.dedup();
        result.push(Model {
            id: id.into(),
            name: label(&row["name"], id),
            is_default: state["currentModelId"].as_str() == Some(id),
            context: meta["totalContextTokens"]
                .as_u64()
                .filter(|&n| n > 0 && n <= i32::MAX as u64),
            windows,
            efforts,
            ..Default::default()
        });
        if result.len() == LIMIT {
            break;
        }
    }
    Some(result)
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn previously_installed_providers_follow_cli_defaults() {
        let prefs: Preferences = serde_json::from_value(json!({})).unwrap();
        assert!(prefs.valid(Provider::Codex) && prefs.valid(Provider::Grok));
        assert!(prefs.select(&[], None, true).unwrap().is_none());
        let codex = codex_model(&json!({
            "id":"preset","model":"standard","displayName":"Standard",
            "supportedReasoningEfforts":[{"reasoningEffort":"high"}],
            "serviceTiers":[{"id":"priority","name":"Fast"}]
        }))
        .unwrap();
        let mut prefs = Preferences {
            model: Some("standard".into()),
            effort: Some("high".into()),
            service_tier: Some("priority".into()),
            ..Default::default()
        };
        let models = [codex];
        assert!(prefs.valid(Provider::Codex) && !prefs.valid(Provider::Grok));
        assert!(prefs.select(&models, None, false).unwrap().is_none());
        let first = prefs.select(&models, None, true).unwrap().unwrap();
        assert_eq!(first.model, "standard");
        assert_eq!(first.tier.as_deref(), Some("priority"));
        prefs.service_tier = Some("obsolete".into());
        assert!(matches!(
            prefs.select(&models, None, true),
            Err(Issue::InvalidModel)
        ));
    }

    #[test]
    fn grok_options_and_context_come_from_the_selected_model() {
        let rows = grok_models(&json!({"currentModelId":"local", "availableModels":[
            {"modelId":"local","_meta":{"supportsReasoningEffort":true,
                "contextWindows":[200000,0,100000,200000,-1],
                "reasoningEfforts":[{"id":"deep","value":"high","label":"Deep"}]}},
            {"modelId":"local"},{"modelId":"no-effort"},{"modelId":"bad id"}
        ]}))
        .unwrap();
        assert_eq!(rows.len(), 2);
        assert!(rows[0].is_default);
        assert_eq!(rows[0].windows, [100000, 200000]);
        assert!(rows[1].efforts.is_empty());
        let mut prefs = Preferences {
            model: Some("local".into()),
            context_window: Some(100000),
            effort: Some("deep".into()),
            rules: Some("Japanese".into()),
            ..Default::default()
        };
        assert!(prefs.valid(Provider::Grok) && !prefs.valid(Provider::Codex));
        let other = prefs
            .select(&rows, Some("no-effort"), true)
            .unwrap()
            .unwrap();
        assert!(other.effort.is_none() && other.window.is_none());
        assert_eq!(
            prefs
                .select(&rows, None, true)
                .unwrap()
                .unwrap()
                .effort
                .as_deref(),
            Some("deep")
        );
        prefs.context_window = Some(150000);
        assert!(matches!(
            prefs.select(&rows, None, true),
            Err(Issue::InvalidModel)
        ));
    }

    #[test]
    fn a_peer_can_only_request_visible_ids_in_the_pc_menu() {
        let rows = [
            codex_model(&json!({"model":"standard","displayName":"\n"})).unwrap(),
            codex_model(&json!({"model":"private","hidden":true})).unwrap(),
        ];
        let mut prefs = Preferences {
            custom: vec!["local/model:v1".into(), "standard".into()],
            ..Default::default()
        };
        let mut menu = Reply::default();
        prefs.menu(&rows, &mut menu);
        assert_eq!(menu.models.len(), 2);
        assert_eq!(menu.models[0].name, "standard");
        assert!(prefs.select(&rows, Some("private"), false).is_err());
        assert!(prefs.select(&rows, Some("local/model:v1"), false).is_ok());
        prefs.visibility.insert("local/model:v1".into(), false);
        assert!(prefs.select(&rows, Some("local/model:v1"), false).is_err());
        prefs.custom.push("local/model:v1".into());
        assert!(!prefs.valid(Provider::Codex));
        assert!(serde_json::from_value::<Preferences>(json!({"yoloMode":true})).is_err());
    }
}
