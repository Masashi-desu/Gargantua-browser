//! Only a complete, understandable, one-time decision can be presented.
use serde_json::Value;

const LIMIT: usize = 16 * 1024;

fn safe(text: &str) -> bool {
    text.len() <= LIMIT
        && !text.chars().any(|c| {
            c.is_control() && !matches!(c, '\n' | '\t')
                || matches!(c, '\u{202a}'..='\u{202e}' | '\u{2066}'..='\u{2069}')
        })
}

/// Codex sends the patch on the fileChange item, not the approval request.
pub(super) fn patch(item: &Value) -> Option<String> {
    let mut lines = Vec::new();
    let mut size = 0;
    for change in item["changes"].as_array()? {
        let kind = &change["kind"];
        let action = match kind["type"].as_str()? {
            "add" => "追加",
            "update" => "変更",
            "delete" => "削除",
            _ => return None,
        };
        let path = change["path"].as_str().filter(|path| !path.is_empty())?;
        let new_path = kind["move_path"].as_str().unwrap_or("");
        let diff = change["diff"].as_str()?;
        size += path.len() + new_path.len() + diff.len() + 16;
        if size > LIMIT {
            return None;
        }
        let mut line = format!("{action}  {path}");
        if !new_path.is_empty() {
            line.push_str(&format!(" → {new_path}"));
        }
        if !diff.is_empty() {
            line.push('\n');
            line.push_str(diff);
        }
        lines.push(line);
    }
    (!lines.is_empty()).then(|| lines.join("\n\n"))
}

pub(super) fn describe(command: bool, params: &Value, changes: Option<&str>) -> Option<String> {
    let mut lines = Vec::new();
    if command {
        let title = match params
            .get("kind")
            .and_then(Value::as_str)
            .unwrap_or("command")
        {
            "command" | "humanCommand" => "コマンドを実行",
            "writeStdin" => "実行中のコマンドに入力",
            _ => return None,
        };
        let what = params["command"].as_str().filter(|s| !s.trim().is_empty());
        let network = &params["networkApprovalContext"];
        if let Some(what) = what {
            if what.len() > LIMIT {
                return None;
            }
            lines.push(format!("{title}\n{what}"));
        }
        if !network.is_null() {
            let protocol = network["protocol"].as_str()?;
            let host = network["host"].as_str().filter(|s| !s.trim().is_empty())?;
            lines.push(format!("接続先  {host}（{protocol}）"));
        }
        if lines.is_empty() {
            return None;
        }
        if let Some(cwd) = params["cwd"].as_str() {
            lines.push(format!("作業場所  {cwd}"));
        }
    } else {
        // grantRoot can request a longer-lived permission, which has no
        // equivalent in the one-time approval controls.
        if !params["grantRoot"].is_null() {
            return None;
        }
        lines.push(format!("ファイルの変更を許可\n{}", changes?));
    }
    if let Some(reason) = params["reason"].as_str().filter(|s| !s.is_empty()) {
        lines.push(format!("理由  {reason}"));
    }
    let details = lines.join("\n");
    safe(&details).then_some(details)
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn only_complete_one_time_changes_can_be_approved() {
        let patch = patch(
            &json!({"changes":[{"kind":{"type":"update","move_path":"b.txt"},
                                        "path":"a.txt","diff":"-original\n+updated"}]}),
        )
        .unwrap();
        let detail = describe(false, &json!({}), Some(&patch)).unwrap();
        assert!(detail.contains("a.txt → b.txt") && detail.contains("+updated"));
        assert!(describe(false, &json!({}), None).is_none());
        assert!(describe(false, &json!({"grantRoot":"/work"}), Some(&patch)).is_none());
        assert!(describe(true, &json!({"command":"x".repeat(LIMIT)}), None).is_none());
        assert!(describe(true, &json!({"command":"a\u{202e}b"}), None).is_none());
        let network = json!({"networkApprovalContext":{"host":"example.test","protocol":"https"}});
        assert!(
            describe(true, &network, None)
                .unwrap()
                .contains("example.test")
        );
    }
}
