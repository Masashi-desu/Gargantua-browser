//! Exercise the installed CLI protocol against two disposable profiles.
use gargantua_ui::Profile;
use serde_json::{Value, json};
use std::fs;
use std::io::Write;
use std::path::Path;
use std::process::{Command, Stdio};
use uuid::Uuid;

fn editor(home: &Path, id: Uuid) -> Command {
    let mut cmd = Command::new(env!("CARGO_BIN_EXE_gargantua-design"));
    cmd.current_dir(home)
        .env("GARGANTUA_HOME", home)
        .args(["--profile", &id.to_string()]);
    cmd
}

#[test]
fn editable_source_and_zip_roundtrip_need_separate_profile_consent() {
    let home = tempfile::tempdir().unwrap();
    let root = home.path();
    let source = Uuid::new_v4();
    let other = Uuid::new_v4();
    let run = |id, args: &[&str]| {
        let output = editor(root, id).args(args).output().unwrap();
        assert!(
            output.status.success(),
            "{}",
            String::from_utf8_lossy(&output.stderr)
        );
        serde_json::from_slice::<Value>(&output.stdout).unwrap()
    };
    let refused = |id, args: &[&str]| {
        let out = editor(root, id).args(args).output().unwrap();
        assert!(!out.status.success() && out.stdout.is_empty());
    };
    refused(source, &["draft"]);
    let a = Profile::create(root, source).unwrap();
    let b = Profile::create(root, other).unwrap();
    let draft = run(source, &["draft"]);
    let dir = Path::new(draft["directory"].as_str().unwrap());
    let base = draft["revision"]["id"].as_str().unwrap();
    for role in ["agent", "directory", "settings", "shell"] {
        let path = dir.join(role).join("layout.html");
        let original = fs::read_to_string(&path).unwrap();
        fs::write(path, format!("<div class=\"group\">{original}</div>")).unwrap();
    }
    let settings = dir.join("settings/layout.html");
    let layout = fs::read_to_string(&settings).unwrap().replace(
        r#"<div data-ui="pageContent"></div>"#,
        r#"<article data-ui="pageContent"></article>"#,
    );
    assert!(layout.contains("<article"));
    fs::write(&settings, &layout).unwrap();
    let page_css = r#"[data-page="bookmarks"] [data-group="bookmarks"] { border-radius: 6px; }"#;
    fs::write(dir.join("settings/style.css"), page_css).unwrap();
    let css = dir.join("agent/style.css");
    fs::write(&css, "@import 'https://example.invalid';").unwrap();
    refused(source, &["preview", base]);
    assert!(a.pending().unwrap().is_none());
    fs::write(&css, ".group { color: #334455; }").unwrap();
    let p = run(source, &["preview", base]);
    let token = p["token"].as_str().unwrap();
    refused(other, &["apply", token]);
    assert_eq!(
        run(source, &["apply", token])["status"],
        "awaitingUserConfirmation"
    );
    assert_eq!(run(source, &["get"])["revision"]["current"], "default");
    a.confirm(token, p["hash"].as_str().unwrap()).unwrap();
    refused(source, &["apply", token]);
    refused(source, &["preview", base]);
    refused(source, &["export", "作品.css"]);
    run(source, &["export", "作品.zip"]);
    refused(source, &["export", "作品.zip"]);
    let archive = zip::ZipArchive::new(fs::File::open(root.join("作品.zip")).unwrap()).unwrap();
    let source_files = run(source, &["get"])["files"].as_object().unwrap().clone();
    assert_eq!(archive.len(), 9);
    assert_eq!(archive.len(), source_files.len());
    assert!(
        archive
            .file_names()
            .all(|name| source_files.contains_key(name))
    );
    assert_eq!(source_files["settings/layout.html"], layout);
    assert_eq!(source_files["settings/style.css"], page_css);
    drop(archive);
    let imported = run(other, &["import", "default", "作品.zip"]);
    assert_eq!(imported["hash"], p["hash"]);
    assert_eq!(run(other, &["get"])["revision"]["current"], "default");
    let token = imported["token"].as_str().unwrap();
    run(other, &["apply", token]);
    b.confirm(token, imported["hash"].as_str().unwrap())
        .unwrap();
    assert_eq!(
        run(other, &["get"])["files"],
        run(source, &["get"])["files"]
    );
    let reset = run(other, &["reset", &b.revision().unwrap().id]);
    run(other, &["cancel", reset["token"].as_str().unwrap()]);
    assert_eq!(a.current().unwrap().1, b.current().unwrap().1);
}

#[test]
fn mcp_stdio_is_read_only_by_default_and_never_activates_a_design() {
    let dir = tempfile::tempdir().unwrap();
    let id = Uuid::new_v4();
    let profile = Profile::create(dir.path(), id).unwrap();
    for write in [false, true] {
        let mut cmd = editor(dir.path(), id);
        cmd.arg("mcp");
        if write {
            cmd.arg("--write");
        }
        let mut child = cmd
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .spawn()
            .unwrap();
        let mut input = child.stdin.take().unwrap();
        for request in [
            json!({"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18"}}),
            json!({"jsonrpc":"2.0","method":"notifications/initialized"}),
            json!({"jsonrpc":"2.0","id":2,"method":"tools/list"}),
            json!({"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"gargantua_design_preview","arguments":{"revision":"default","files":{"settings/style.css":"main { display: grid; }"}}}}),
        ] {
            writeln!(input, "{request}").unwrap();
        }
        drop(input);
        let output = child.wait_with_output().unwrap();
        assert!(output.status.success());
        let replies: Vec<Value> = String::from_utf8(output.stdout)
            .unwrap()
            .lines()
            .map(|s| serde_json::from_str(s).unwrap())
            .collect();
        assert_eq!(replies.len(), 3);
        assert_eq!(replies[0]["result"]["protocolVersion"], "2025-06-18");
        assert_eq!(
            replies[1]["result"]["tools"].as_array().unwrap().len(),
            if write { 4 } else { 1 }
        );
        assert_eq!(replies[2]["result"]["isError"] == true, !write);
        assert_eq!(profile.pending().unwrap().is_some(), write);
        assert_eq!(profile.revision().unwrap().current, "default");
    }
}

#[test]
fn writable_mcp_can_stage_all_four_screens_and_cancel_a_requested_review() {
    use std::io::{BufRead, BufReader};
    let dir = tempfile::tempdir().unwrap();
    let id = Uuid::new_v4();
    let profile = Profile::create(dir.path(), id).unwrap();
    let mut child = editor(dir.path(), id)
        .args(["mcp", "--write"])
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .spawn()
        .unwrap();
    let mut input = child.stdin.take().unwrap();
    let mut output = BufReader::new(child.stdout.take().unwrap());
    {
        let mut sequence = 0;
        let mut request = |method: &str, params: Value| {
            sequence += 1;
            let msg = json!({"jsonrpc":"2.0", "id":sequence, "method":method, "params":params});
            writeln!(input, "{msg}").unwrap();
            if method == "initialize" {
                writeln!(
                    input,
                    "{}",
                    json!({"jsonrpc":"2.0","method":"notifications/initialized"})
                )
                .unwrap();
            }
            let mut line = String::new();
            assert!(output.read_line(&mut line).unwrap() > 0);
            let reply: Value = serde_json::from_str(&line).unwrap();
            assert_eq!(reply["id"], sequence);
            let result = &reply["result"];
            assert!(result.is_object(), "{reply}");
            result.clone()
        };
        let init = request("initialize", json!({"protocolVersion":"2025-11-25"}));
        assert_eq!(init["serverInfo"]["name"], "gargantua-design");
        let mut tool = |name: &str, args: Value| {
            let r = request(
                "tools/call",
                json!({"name":format!("gargantua_design_{name}"),"arguments":args}),
            );
            let text = r["content"][0]["text"].as_str().unwrap();
            if r["isError"] == true {
                Err(text.to_owned())
            } else {
                Ok(serde_json::from_str::<Value>(text).unwrap())
            }
        };
        let current = tool("get", json!({})).unwrap();
        let revision = &current["revision"]["id"];
        assert!(
            current["parts"]
                .as_array()
                .unwrap()
                .contains(&json!("themePicker"))
        );
        assert!(
            current["components"]["settings"]
                .as_array()
                .unwrap()
                .contains(&json!("pageContent"))
        );
        for key in [
            "data-page",
            "data-control",
            "data-group",
            "data-profile-row",
        ] {
            assert!(current["states"].as_array().unwrap().contains(&json!(key)));
        }
        let files = json!({
            "shell/style.css":"main { display: flex; }",
            "settings/style.css":"[data-page=bookmarks] [data-part=row] { gap: 10px; }",
            "agent/style.css":"[data-part=text] { line-height: 1.8; }",
            "directory/style.css":"[data-part=entry] { padding: 8px; }"
        });
        let preview = tool("preview", json!({"revision":revision, "files":files})).unwrap();
        let token = json!({"token":preview["token"]});
        for bad in [
            json!({"../outside.css":"div { color: red; }"}),
            json!({"settings/layout.html":"<script>bad()</script>"}),
            json!({"agent/style.css":"section { background: url(example.png); }"}),
        ] {
            assert!(tool("preview", json!({"revision":revision,"files":bad})).is_err());
        }
        let staged = profile.load(preview["hash"].as_str().unwrap()).unwrap();
        for (name, src) in staged.files() {
            if let Some(expected) = files.get(&name) {
                assert_eq!(src, expected.as_str().unwrap());
            }
        }
        let result = tool("apply", token.clone()).unwrap();
        assert_eq!(result["status"], "awaitingUserConfirmation");
        assert!(profile.pending().unwrap().unwrap().requested);
        assert_eq!(tool("get", json!({})).unwrap(), current);
        assert_eq!(
            tool("cancel", token.clone()).unwrap()["status"],
            "cancelled"
        );
        assert!(tool("apply", token).is_err());
        assert!(profile.pending().unwrap().is_none());
    }
    drop(input);
    assert!(child.wait().unwrap().success());
    assert_eq!(profile.revision().unwrap().current, "default");
}
