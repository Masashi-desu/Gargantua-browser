//! Native key management is local to the PC. Read only connection metadata.
//! The installed OpenCode is the authority for accounts and the model list.
use super::super::Lease;
use super::*;
use crate::harness::Issue;
use zeroize::Zeroizing;

fn credential(service: &str) -> String {
    format!("cred_gargantua_{service}")
}

// integration.list contains the same connection records as auth list.
// Project both responses onto this small subset and discard raw account labels.
#[derive(Deserialize)]
pub(super) struct AccountInfo {
    pub id: String,
    connections: Vec<Connection>,
}

#[derive(Deserialize)]
struct Connection {
    #[serde(rename = "type")]
    kind: String,
    id: Option<String>,
    method: Option<String>,
    label: Option<String>,
}

impl Status {
    pub(super) fn read_accounts<'a>(&mut self, accounts: impl Iterator<Item = &'a AccountInfo>) {
        self.connections.clear();
        for entry in accounts {
            if !opencode::service_id(&entry.id) || entry.connections.is_empty() {
                continue;
            }
            let expected = credential(&entry.id);
            let own = entry.connections.iter().any(|c| {
                c.kind == "credential"
                    && c.method.as_deref() == Some("key")
                    && c.id.as_ref() == Some(&expected)
                    && c.label.as_deref() == Some("Gargantua")
            });
            self.connections
                .insert(entry.id.clone(), if own { "managed" } else { "external" });
        }
    }

    fn auth_list(&mut self, cancelled: &dyn Fn() -> bool) -> Result<()> {
        let command = self.command(&["auth", "list", "--standalone", "--format", "json"])?;
        let (ok, output) = execute(command, 10, 512 * 1024, cancelled)?;
        if !ok {
            return Err(Problem::Unsupported);
        }
        let accounts: Vec<AccountInfo> =
            serde_json::from_slice(&Zeroizing::new(output)).map_err(|_| Problem::Unsupported)?;
        self.read_accounts(accounts.iter());
        Ok(())
    }

    fn import_key(&self, service: &str, secret: &str, cancelled: &dyn Fn() -> bool) -> Result<()> {
        #[derive(Serialize)]
        struct Entry<'a> {
            id: String,
            #[serde(rename = "integrationID")]
            provider: &'a str,
            active: bool,
            label: &'static str,
            value: Key<'a>,
        }
        #[derive(Serialize)]
        struct Key<'a> {
            r#type: &'static str,
            key: &'a str,
        }
        let data = Zeroizing::new(
            serde_json::to_vec(&[Entry {
                id: credential(service),
                provider: service,
                active: true,
                label: "Gargantua",
                value: Key {
                    r#type: "key",
                    key: secret,
                },
            }])
            .map_err(|_| Problem::Failed)?,
        );
        let command = self.command(&["auth", "import", "--standalone"])?;
        if !execute_with_input(command, 30, 0, cancelled, Some(&data))?.0 {
            return Err(Problem::Failed);
        }
        Ok(())
    }

    pub(super) fn check_connections(
        &mut self,
        operation: Setup,
        cancelled: &dyn Fn() -> bool,
    ) -> Result<()> {
        let change = match operation {
            Setup::Prompt {
                service,
                path,
                prompt,
            } => {
                self.can_register(&service, &path, cancelled)?;
                let key = Zeroizing::new(prompt(&service, &path).ok_or(Problem::Cancelled)?);
                let secret = key.trim();
                if !opencode::valid_key(&service, secret) {
                    return Err(Problem::InvalidKey);
                }
                // Another client may have connected while the native dialog was open.
                self.auth_list(cancelled)?;
                if self.connections.contains_key(&service) {
                    return Err(Problem::Failed);
                }
                self.import_key(&service, secret, cancelled)?;
                Some((service, true))
            }
            Setup::Register {
                service,
                secret,
                path,
            } => {
                self.can_register(&service, &path, cancelled)?;
                self.import_key(&service, &secret, cancelled)?;
                Some((service, true))
            }
            Setup::Remove { service, path } => {
                // Removal remains possible without any model metadata.
                self.auth_list(cancelled)?;
                if self.path.as_ref() != Some(&path)
                    || self.connections.get(&service) != Some(&"managed")
                {
                    return Err(Problem::Unsupported);
                }
                let mut command = self.command(&["auth", "logout"])?;
                command.args([service.as_str(), &credential(&service), "--standalone"]);
                if !execute(command, 30, 0, cancelled)?.0 {
                    return Err(Problem::Failed);
                }
                Some((service, false))
            }
            Setup::Check | Setup::Install | Setup::Update => None,
            _ => return Err(Problem::Unsupported),
        };

        // One fresh snapshot supplies both the model choices and ownership.
        // Do not reuse the list captured before a credential change.
        self.integrations.clear();
        self.connections.clear();
        let models = self.available_models(inventory::Request::Settings, cancelled);
        if self.integrations.is_empty() {
            self.auth_list(cancelled)?;
        }
        if let Some((service, expected)) = change
            && (self.connections.get(&service) == Some(&"managed")) != expected
        {
            return Err(Problem::Failed);
        }
        self.account.models = Some(models?);
        Ok(())
    }

    fn can_register(
        &mut self,
        service: &str,
        path: &std::path::Path,
        cancelled: &dyn Fn() -> bool,
    ) -> Result<()> {
        if self.path.as_deref() != Some(path) {
            return Err(Problem::Failed);
        }
        // Verify the live method before asking for a key. Only built-in
        // forms can be used on a CLI without the catalog API.
        match self.inventory(inventory::Request::Register(service), cancelled) {
            Ok(_)
                if self
                    .integrations
                    .iter()
                    .any(|row| row.id == service && row.accepts_key) => {}
            Err(Problem::Unsupported) if opencode::SERVICES.contains(&service) => {
                self.auth_list(cancelled)?
            }
            Err(error) => return Err(error),
            Ok(_) => return Err(Problem::Unsupported),
        }
        if self.connections.contains_key(service) {
            return Err(Problem::Failed);
        }
        Ok(())
    }

    fn available_models(
        &mut self,
        request: inventory::Request<'_>,
        cancelled: &dyn Fn() -> bool,
    ) -> Result<Vec<Model>> {
        let models = match self.inventory(request, cancelled) {
            Ok(models) if !models.is_empty() => models,
            Err(Problem::Cancelled) => return Err(Problem::Cancelled),
            _ => self.model_ids(cancelled)?,
        };
        if models.is_empty() {
            return Err(Problem::NoModels);
        }
        if models.len() > self.provider.model_limit() {
            return Err(Problem::Unsupported);
        }
        Ok(models)
    }

    // A CLI with no usable metadata API can still supply the original ID list.
    fn model_ids(&self, cancelled: &dyn Fn() -> bool) -> Result<Vec<Model>> {
        let cmd = self.command(&["models", "--standalone"])?;
        let (ok, data) = execute(cmd, 10, 1024 * 1024, cancelled)?;
        if !ok {
            return Err(Problem::Unsupported);
        }
        let text = std::str::from_utf8(&data).map_err(|_| Problem::Unsupported)?;
        Ok(opencode::catalog(text))
    }
}

pub(in crate::harness::host) fn opencode_models(
    path: Option<&std::path::Path>,
    lease: &Lease,
) -> super::super::Result<Vec<Model>> {
    let mut status = Status::new(
        Provider::Opencode,
        &Options {
            enabled: true,
            executable: path.map(PathBuf::from),
            ..Options::default()
        },
    );
    if status.path.is_none() {
        return Err(Issue::NotInstalled);
    }
    // Peer requests have a 7 second reply budget. Local clients can wait
    // for a cold CLI start without misreporting it as an unsupported version.
    let deadline = Instant::now() + Duration::from_secs(if lease.peer.is_some() { 5 } else { 10 });
    let expired = || Instant::now() >= deadline || !lease.live();
    let result = status
        .inspect_version(false, &expired)
        .and_then(|_| status.available_models(inventory::Request::Chat, &expired));
    lease.check()?;
    result.map_err(discovery_issue)
}

fn discovery_issue(problem: Problem) -> Issue {
    match problem {
        Problem::NoModels => Issue::InvalidModel,
        Problem::Unsupported => Issue::Unsupported,
        Problem::Missing => Issue::NotInstalled,
        Problem::Busy | Problem::Timeout | Problem::Cancelled => Issue::Busy,
        _ => Issue::Unavailable,
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn slow_discovery_does_not_prompt_for_an_upgrade() {
        for error in [Problem::Timeout, Problem::Cancelled] {
            assert_eq!(discovery_issue(error), Issue::Busy);
        }
        assert_eq!(discovery_issue(Problem::Unsupported), Issue::Unsupported);
        assert_eq!(discovery_issue(Problem::NoModels), Issue::InvalidModel);
    }
}
