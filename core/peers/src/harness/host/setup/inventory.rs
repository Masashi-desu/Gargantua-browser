//! Read OpenCode's v2 integration and model catalogs. The one-shot "models"
//! command supplies IDs only; "auth list" omits unconnected integrations.
//! Like --standalone, keep the CLI's private server on loopback, authenticated
//! with a per-process password and leased solely through its stdin.
use super::*;
use crate::harness::ModelChoice;
use serde::de::DeserializeOwned;
use std::collections::{BTreeMap, BTreeSet};
use std::io::{BufRead, BufReader};
use std::net::{Ipv4Addr, SocketAddrV4};
use std::process::Child;
use std::sync::mpsc;
use uuid::Uuid;
use zeroize::Zeroizing;

#[derive(Debug, Serialize)]
#[serde(rename_all = "camelCase")]
pub(super) struct Integration {
    pub id: String,
    pub name: String,
    pub accepts_key: bool,
    pub cli_login: bool,
}

// Only deserialize the fields we present. No headers, endpoint settings,
// account labels, form values or authentication methods enter the bridge.
#[derive(Deserialize)]
struct Entry {
    #[serde(flatten)]
    account: keys::AccountInfo,
    name: String,
    methods: Vec<Method>,
}
#[derive(Deserialize)]
struct Method {
    #[serde(rename = "type")]
    kind: String,
    #[serde(default)]
    form: Vec<serde::de::IgnoredAny>,
}

#[derive(Deserialize)]
struct ModelInfo {
    #[serde(rename = "providerID")]
    provider: String,
    id: String,
    name: String,
    #[serde(default)]
    variants: Vec<Variant>,
}

#[derive(Deserialize)]
struct Variant {
    id: String,
}

fn label(s: &str) -> bool {
    !s.trim().is_empty()
        && s.len() <= 160
        && !s.chars().any(|c| {
            c.is_control() || matches!(c, '\u{202a}'..='\u{202e}' | '\u{2066}'..='\u{2069}')
        })
}

fn integrations(entries: Vec<Entry>) -> Vec<Integration> {
    let mut seen = BTreeSet::new();
    let mut results: Vec<_> = entries
        .into_iter()
        .filter_map(|row| {
            let id = row.account.id;
            if !opencode::service_id(&id) || !seen.insert(id.clone()) {
                return None;
            }
            let mut name = opencode::llm_provider(&id).name;
            if name == id && label(&row.name) {
                name = row.name;
            }
            Some(Integration {
                id,
                name,
                accepts_key: row
                    .methods
                    .iter()
                    .any(|m| m.kind == "key" && m.form.is_empty()),
                cli_login: row.methods.iter().any(|m| {
                    matches!(m.kind.as_str(), "oauth" | "command" | "external")
                        || m.kind == "key" && !m.form.is_empty()
                }),
            })
        })
        .collect();
    results.sort_by_cached_key(|r| r.name.to_lowercase());
    results
}

fn variants(items: Vec<Variant>) -> Vec<ModelChoice> {
    let mut seen = BTreeSet::new();
    items
        .into_iter()
        .filter_map(|v| {
            let id = v.id;
            if !opencode::service_id(&id) || id == "default" || !seen.insert(id.clone()) {
                return None;
            }
            let title = match id.as_str() {
                "none" => "オフ",
                "thinking" => "オン",
                "minimal" => "最小",
                "low" => "低",
                "medium" => "中",
                "high" => "高",
                "xhigh" => "非常に高い",
                "max" => "最大",
                other => other,
            };
            Some(ModelChoice {
                name: title.into(),
                id,
                ..Default::default()
            })
        })
        .take(64)
        .collect()
}

fn models(items: Vec<ModelInfo>, integrations: &[Integration]) -> Vec<Model> {
    let providers: BTreeMap<_, _> = integrations
        .iter()
        .map(|p| (p.id.as_str(), p.name.as_str()))
        .collect();
    let mut details = BTreeMap::new();
    let mut ids = String::new();
    let mut names = BTreeMap::new();
    for mut item in items {
        let route = format!("{}/{}", item.provider, item.id);
        if !opencode::service_id(&item.provider) || !crate::harness::model_id(&route) {
            continue;
        }
        if details.contains_key(&route) {
            continue;
        }
        ids.push_str(&route);
        ids.push('\n');
        let title = (label(&item.name) && !item.name.contains('/')).then_some(item.name.as_str());
        item.name = opencode::display_name(&item.id, title);
        *names
            .entry((item.provider.clone(), item.name.clone()))
            .or_insert(0) += 1;
        details.insert(route, item);
    }
    let mut models = opencode::catalog(&ids);
    for model in &mut models {
        let Some(info) = details.remove(&model.id) else {
            continue;
        };
        if let Some(source) = &mut model.llm_provider
            && let Some(name) = providers.get(info.provider.as_str())
        {
            source.name = (*name).to_owned();
        }
        if names[&(info.provider, info.name.clone())] == 1 {
            model.name = info.name;
        }
        model.efforts = variants(info.variants);
    }
    models
}

struct PrivateCatalog {
    child: Child,
    url: String,
    password: Zeroizing<String>,
}

impl Drop for PrivateCatalog {
    fn drop(&mut self) {
        drop(self.child.stdin.take());
        // Give OpenCode a chance to close its database. Also bound a faulty
        // launcher's lifetime if the initial handshake never completed.
        for _ in 0..20 {
            if matches!(self.child.try_wait(), Ok(Some(_))) {
                return;
            }
            thread::sleep(Duration::from_millis(15));
        }
        #[cfg(unix)]
        {
            use rustix::process::{Pid, Signal, kill_process_group};
            let _ = kill_process_group(Pid::from_child(&self.child), Signal::KILL);
        }
        let _ = self.child.kill();
        let _ = self.child.wait();
    }
}

fn loopback(line: &[u8]) -> Option<String> {
    #[derive(Deserialize)]
    struct Bound {
        url: String,
    }
    let url = serde_json::from_slice::<Bound>(line).ok()?.url;
    let addr = url.strip_prefix("http://")?.parse::<SocketAddrV4>().ok()?;
    (addr.ip() == &Ipv4Addr::LOCALHOST && addr.port() != 0).then(|| format!("http://{addr}"))
}

impl PrivateCatalog {
    fn start(status: &Status, cancelled: &dyn Fn() -> bool) -> Result<Self> {
        if cancelled() {
            return Err(Problem::Cancelled);
        }
        let mut cmd =
            status.command(&["serve", "--stdio", "--hostname", "127.0.0.1", "--port", "0"])?;
        let password = Zeroizing::new(Uuid::new_v4().to_string());
        cmd.env("OPENCODE_PASSWORD", password.as_str())
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .stderr(Stdio::null());
        #[cfg(unix)]
        {
            use std::os::unix::process::CommandExt;
            cmd.process_group(0);
        }
        let mut catalog = Self {
            child: cmd.spawn().map_err(|_| Problem::Failed)?,
            password,
            url: String::new(),
        };
        let stdout = catalog.child.stdout.take().ok_or(Problem::Failed)?;
        let (tx, rx) = mpsc::channel();
        thread::spawn(move || {
            let mut line = Vec::new();
            let mut reader = BufReader::new(stdout);
            if reader
                .by_ref()
                .take(256)
                .read_until(b'\n', &mut line)
                .is_ok()
            {
                let _ = tx.send(loopback(&line));
            }
            let _ = std::io::copy(&mut reader, &mut std::io::sink());
        });
        let limit = Instant::now() + Duration::from_secs(3);
        loop {
            if cancelled() {
                return Err(Problem::Cancelled);
            }
            match rx.recv_timeout(Duration::from_millis(50)) {
                Ok(Some(url)) => {
                    catalog.url = url;
                    return Ok(catalog);
                }
                Err(mpsc::RecvTimeoutError::Timeout) if Instant::now() < limit => {}
                _ => return Err(Problem::Unsupported),
            }
        }
    }

    fn query<T: DeserializeOwned>(
        &mut self,
        status: &Status,
        operation: &'static str,
        cancelled: &dyn Fn() -> bool,
    ) -> Result<Vec<T>> {
        #[derive(Deserialize)]
        struct Rows<T> {
            data: Vec<T>,
        }
        if self
            .child
            .try_wait()
            .map_err(|_| Problem::Failed)?
            .is_some()
        {
            return Err(Problem::Unsupported);
        }
        let mut cmd = status.command(&["api", operation, "--server", &self.url])?;
        cmd.env("OPENCODE_PASSWORD", self.password.as_str());
        let (ok, bytes) = execute(cmd, 5, 16 * 1024 * 1024, cancelled)?;
        if !ok {
            return Err(Problem::Unsupported);
        }
        serde_json::from_slice::<Rows<T>>(&Zeroizing::new(bytes))
            .map(|r| r.data)
            .map_err(|_| Problem::Unsupported)
    }
}

#[derive(Clone, Copy)]
pub(super) enum Request<'a> {
    Settings,
    Chat,
    Register(&'a str),
}

impl Status {
    fn apply_entries(&mut self, entries: Vec<Entry>) {
        self.read_accounts(entries.iter().map(|entry| &entry.account));
        self.integrations = integrations(entries);
    }

    pub(super) fn inventory(
        &mut self,
        request: Request<'_>,
        cancelled: &dyn Fn() -> bool,
    ) -> Result<Vec<Model>> {
        let mut catalog = PrivateCatalog::start(self, cancelled)?;
        // A cold location can return an empty snapshot and then just its
        // built-ins while provider plugins are still activating.
        let deadline = Instant::now() + Duration::from_secs(4);
        let mut checked_missing = false;
        loop {
            let entries = catalog.query::<Entry>(self, "integration.list", cancelled)?;
            if !entries.is_empty() {
                let missing = matches!(request, Request::Register(id)
                    if !entries.iter().any(|entry| entry.account.id == id));
                if !missing || checked_missing {
                    self.apply_entries(entries);
                    break;
                }
                checked_missing = true;
            }
            if Instant::now() >= deadline {
                return Err(Problem::Timeout);
            }
            thread::sleep(Duration::from_millis(50));
        }
        if matches!(request, Request::Register(_)) {
            return Ok(Vec::new());
        }
        let items = catalog.query(self, "model.list", cancelled)?;
        // Check for newly ready integrations after model discovery. The chat
        // path does not expose connection controls or need this extra query.
        if matches!(request, Request::Settings)
            && let Ok(entries) = catalog.query::<Entry>(self, "integration.list", cancelled)
            && entries.len() >= self.integrations.len()
        {
            self.apply_entries(entries);
        }
        if cancelled() {
            return Err(Problem::Cancelled);
        }
        Ok(models(items, &self.integrations))
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn only_the_local_cli_address_is_accepted() {
        assert_eq!(
            loopback(br#"{"url":"http://127.0.0.1:41234"}"#).as_deref(),
            Some("http://127.0.0.1:41234")
        );
        for url in [
            "http://127.0.0.1:0",
            "http://localhost:456",
            "http://127.0.0.1:50/path",
            "http://127.0.0.1:456@host",
            "http://192.0.2.1:443",
            "file:///tmp/a",
        ] {
            assert!(loopback(&serde_json::to_vec(&json!({"url":url})).unwrap()).is_none());
        }
    }

    #[test]
    fn the_catalog_exposes_only_supported_login_options() {
        let entries = serde_json::from_value(json!([
            {"id":"cloud", "name":"Cloud", "connections":[], "methods":[{"type":"key","form":[{"title":"private"}]}]},
            {"id":"another.ai", "name":"Another", "connections":[], "methods":[{"type":"key"},{"type":"oauth"}],"token":"private"},
            {"id":"google", "name":"label from plugin", "connections":[], "methods":[{"type":"key"}]},
            {"id":"cloud", "name":"duplicate", "connections":[], "methods":[{"type":"key"}]},
            {"id":"--other","name":"invalid","connections":[], "methods":[{"type":"key"}]}
        ])).unwrap();
        assert_eq!(
            serde_json::to_value(integrations(entries)).unwrap(),
            json!([
                {"id":"another.ai","name":"Another","acceptsKey":true,"cliLogin":true},
                {"id":"cloud","name":"Cloud","acceptsKey":false,"cliLogin":true},
                {"id":"google","name":"Google","acceptsKey":true,"cliLogin":false}
            ])
        );
    }

    #[test]
    fn route_tags_keep_identical_titles_selectable_without_assuming_price_or_effort() {
        let entries = serde_json::from_value(json!([
            {"providerID":"openrouter","id":"test/v1","name":"Example","variants":[{"id":"high"}]},
            {"providerID":"openrouter","id":"test/v1:free","name":"Example"},
            {"providerID":"openrouter","id":"test/v1:fast","name":"Example:fast"},
            {"providerID":"custom","id":"test/v1:local","name":"Example (local)"}
        ]))
        .unwrap();
        let result = models(entries, &[]);
        assert_eq!(
            result.iter().map(|m| m.name.as_str()).collect::<Vec<_>>(),
            ["Example", "Example:free", "Example:fast", "Example (local)"]
        );
        assert_eq!(result[0].efforts[0].id, "high");
        assert!(result.iter().skip(1).all(|m| m.efforts.is_empty()));
        assert!(result.iter().all(|m| !m.hidden && !m.is_default));
    }

    #[test]
    fn models_use_live_variants_and_hide_raw_connection_data() {
        let entries = serde_json::from_value(json!([
            {"providerID":"google","id":"gemini-example","name":"Gemini Example","headers":{"X":"private"},
             "variants":[{"id":"default"},{"id":"minimal"},{"id":"high"},{"id":"high"},{"id":"../bad"}]},
            {"providerID":"example","id":"org/local","name":"Local","variants":[{"id":"extended"}]},
            {"providerID":"example","id":"org/local","name":"Duplicate"},
            {"providerID":"example","id":"../bad","name":"private"}
        ])).unwrap();
        let result = models(
            entries,
            &[Integration {
                id: "example".into(),
                name: "Example".into(),
                accepts_key: true,
                cli_login: false,
            }],
        );
        assert_eq!(result.len(), 2);
        assert_eq!(result[0].name, "Gemini Example");
        assert_eq!(
            result[0]
                .efforts
                .iter()
                .map(|e| e.id.as_str())
                .collect::<Vec<_>>(),
            ["minimal", "high"]
        );
        assert_eq!(result[1].id, "example/org/local");
        assert_eq!(result[1].llm_provider.as_ref().unwrap().name, "Example");
        assert_eq!(result[1].efforts[0].id, "extended");
        assert!(!serde_json::to_string(&result).unwrap().contains("private"));
    }
}
