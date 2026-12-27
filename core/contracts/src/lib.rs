//! Wire values shared by the in-process and child-process transports.
//! Entity payloads use the same ID fields across hosts. Command keys use lower camel case.
#![forbid(unsafe_code)]

mod model;
pub use model::*;
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use uuid::Uuid;

pub const VERSION: u32 = 1;
pub const MAX_FRAME: usize = 32 * 1024 * 1024;
pub const MAX_URL: usize = 8192;
pub const MAX_SAFE_INTEGER: u64 = 9_007_199_254_740_991;
pub const WEBKIT: &str = "org.gargantua.engine.webkit";
pub const CHROMIUM: &str = "org.gargantua.engine.chromium";
pub const GECKO: &str = "org.gargantua.engine.gecko";
pub const DASHBOARD: &str = "gargantua://dashboard";

pub type Result<T> = std::result::Result<T, Fault>;
#[derive(Debug, Clone, Serialize, PartialEq)]
#[serde(rename_all = "camelCase")]
pub struct Fault {
    pub kind: &'static str,
    pub message: &'static str,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub entity: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub current_revision: Option<u64>,
}

impl Fault {
    pub const fn new(kind: &'static str, message: &'static str) -> Self {
        Self {
            kind,
            message,
            entity: None,
            current_revision: None,
        }
    }
    pub fn entity(mut self, id: impl ToString) -> Self {
        self.entity = Some(id.to_string());
        self
    }
    pub fn conflict(revision: u64) -> Self {
        Self {
            current_revision: Some(revision),
            ..Self::new("Conflict", "The target changed. Refresh and try again.")
        }
    }
    pub fn invalid(message: &'static str) -> Self {
        Self::new("InvalidRequest", message)
    }
    pub fn reference(message: &'static str) -> Self {
        Self::new("InvalidReference", message)
    }
    pub fn stale() -> Self {
        Self::new(
            "StaleContext",
            "This session or document is no longer current.",
        )
    }
    pub fn denied() -> Self {
        Self::new("Denied", "The requested operation is not permitted.")
    }
    pub fn unavailable() -> Self {
        Self::new(
            "Unavailable",
            "The requested engine or feature is unavailable.",
        )
    }
    pub fn expired() -> Self {
        Self::new("DeadlineExceeded", "The request deadline has elapsed.")
    }
    pub fn code(&self) -> i32 {
        match self.kind {
            "ParseError" => -32700,
            "InvalidRequest" => -32602,
            "MethodNotFound" => -32601,
            "Incompatible" => -32001,
            "Denied" => -32003,
            "Conflict" => -32009,
            "Busy" => -32029,
            "DeadlineExceeded" => -32008,
            "Unavailable" => -32004,
            _ => -32000,
        }
    }
}
impl std::fmt::Display for Fault {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(f, "{} ({})", self.message, self.kind)
    }
}
impl std::error::Error for Fault {}
impl From<serde_json::Error> for Fault {
    fn from(_: serde_json::Error) -> Self {
        Self::invalid("The request has an invalid field or type.")
    }
}

#[derive(Clone, Debug, Deserialize, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct Metadata {
    pub protocol_version: u32,
    pub request_id: Uuid,
    pub trace_id: Uuid,
    pub deadline_unix_ms: u64,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub idempotency_key: Option<Uuid>,
}
#[derive(Debug, Clone, Deserialize, Serialize)]
pub struct Request {
    pub jsonrpc: String,
    pub id: Uuid,
    pub method: String,
    pub params: Value,
    pub meta: Metadata,
}
impl Request {
    pub fn validate(&self, now: u64) -> Result<()> {
        if self.jsonrpc != "2.0"
            || self.id != self.meta.request_id
            || self.id.is_nil()
            || self.method.len() > 96
            || !self.params.is_object()
            || self.meta.trace_id.is_nil()
            || self.meta.idempotency_key.is_some_and(|k| k.is_nil())
        {
            return Err(Fault::invalid("Invalid JSON-RPC envelope."));
        }
        if self.meta.protocol_version != VERSION {
            return Err(Fault::new("Incompatible", "Unsupported protocol version."));
        }
        if self.meta.deadline_unix_ms <= now {
            return Err(Fault::expired());
        }
        if self.meta.deadline_unix_ms > MAX_SAFE_INTEGER {
            return Err(Fault::invalid("Invalid deadline."));
        }
        Ok(())
    }
}
pub fn failure(id: Option<Uuid>, fault: &Fault) -> Value {
    let mut data = json!(fault);
    data["requestId"] = json!(id);
    data["retryable"] = json!(matches!(fault.kind, "Busy" | "RootBusy"));
    json!({"jsonrpc":"2.0","id":id,"error":{"code":fault.code(),"message":fault.message,"data":data}})
}
pub fn success(id: Uuid, result: Value) -> Value {
    json!({"jsonrpc":"2.0","id":id,"result":result})
}
