//! Only element names, classes and named component slots cross the boundary.
//! Never hand the original markup to a webview HTML parser.
use crate::{Result, Role};
use quick_xml::{
    Reader,
    events::{BytesStart, Event},
};
use serde::Serialize;
use std::collections::HashSet;

#[derive(Serialize, Debug)]
pub(crate) struct Element {
    tag: String,
    class: String,
    slot: String,
    children: Vec<Element>,
}

impl Role {
    pub fn components(self) -> &'static [&'static str] {
        match self {
            Self::Shell => &[
                "tabCollection",
                "toggleTabs",
                "openTab",
                "newTab",
                "back",
                "forward",
                "reload",
                "address",
                "engine",
                "agent",
                "directory",
                "settings",
                "content",
                "profile",
                "status",
            ],
            Self::Agent => &[
                "conversations",
                "thread",
                "composer",
                "agentTools",
                "provider",
                "model",
                "activity",
            ],
            Self::Directory => &[
                "breadcrumbs",
                "entries",
                "parent",
                "location",
                "filter",
                "summary",
                "filePreview",
            ],
            Self::Settings => &[
                "profile",
                "palette",
                "designs",
                "preferences",
                "sections",
                "recovery",
                "about",
                "pageNavigation",
                "pageTitle",
                "pageSummary",
                "pageFilter",
                "pageContent",
            ],
        }
    }

    pub fn required(self) -> &'static [&'static str] {
        match self {
            Self::Shell => &["tabCollection", "address", "content", "settings"],
            Self::Agent => &["thread", "composer"],
            Self::Directory => &["entries", "breadcrumbs"],
            Self::Settings => &["designs", "palette", "recovery"],
        }
    }
}

fn node(start: &BytesStart<'_>, role: Role, seen: &mut HashSet<String>) -> Result<Element> {
    let tag = start.name().as_ref().to_owned();
    if !matches!(
        tag.as_str(),
        "div" | "main" | "nav" | "aside" | "section" | "header" | "footer" | "article" | "span"
    ) {
        return Err(format!("使用できない要素です <{tag}>"));
    }
    let mut node = Element {
        tag,
        class: String::new(),
        slot: String::new(),
        children: vec![],
    };
    for attr in start.attributes() {
        let attr = attr.map_err(|e| e.to_string())?;
        let v = attr.value.as_ref();
        match attr.key.as_ref() {
            "class"
                if v.len() <= 256
                    && v.bytes()
                        .all(|b| b.is_ascii_alphanumeric() || b" _-".contains(&b)) =>
            {
                node.class = v.to_owned()
            }
            "data-ui" if role.components().contains(&v) && seen.insert(v.to_owned()) => {
                node.slot = v.to_owned()
            }
            _ => return Err("未対応の属性、部品名、または重複した部品です".into()),
        }
    }
    Ok(node)
}

pub(crate) fn parse(input: &str, role: Role) -> Result<Vec<Element>> {
    let mut reader = Reader::from_str(input);
    reader.config_mut().expand_empty_elements = true;
    let mut stack = vec![Element {
        tag: String::new(),
        class: String::new(),
        slot: String::new(),
        children: vec![],
    }];
    let mut seen = HashSet::new();
    let mut count = 0;
    loop {
        let position = reader.buffer_position() as usize;
        let event = reader.read_event().map_err(|e| e.to_string())?;
        match event {
            Event::Eof => break,
            Event::Comment(_) => {}
            Event::Text(text) if text.as_bytes().iter().all(u8::is_ascii_whitespace) => {}
            Event::Start(s) => {
                count += 1;
                if count > 128 || stack.len() > 16 || !stack.last().unwrap().slot.is_empty() {
                    return Err("部品の内側の要素、または入れ子が多すぎる構造です".into());
                }
                stack.push(node(&s, role, &mut seen).map_err(|e| {
                    format!(
                        "{}行目 {e}",
                        input.as_bytes()[..position]
                            .iter()
                            .filter(|c| **c == b'\n')
                            .count()
                            + 1
                    )
                })?);
            }
            Event::End(_) if stack.len() > 1 => {
                let child = stack.pop().unwrap();
                stack.last_mut().unwrap().children.push(child);
            }
            _ => return Err("レイアウトにはグループ要素と部品の配置だけを指定できます".into()),
        }
    }
    if stack.len() != 1 {
        return Err("タグが閉じられていません".into());
    }
    if let Some(name) = role.required().iter().find(|name| !seen.contains(**name)) {
        return Err(format!("必須部品 {name} がありません"));
    }
    Ok(stack.pop().unwrap().children)
}
