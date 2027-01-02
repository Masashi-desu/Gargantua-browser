//! Settings owns only the color declarations it generated in palette.css.
use crate::{Design, Result, store::DEFAULT_PALETTE};

const COLOR_MARK: &str = "\n/* Gargantua: 配色 */\n";
// Older profiles may have saved more CSS after the color block. Only
// recognize the boundary. Never interpret or rewrite the following rules.
const LEGACY_BOUNDARY: &str = "\n/* Gargantua: タブとウインドウ */\n";

// Settings saves the entire template before its generated overrides. Both
// previous versions must match exactly, including comments and whitespace.
const PREVIOUS_PALETTE: &str = r#"/* 4画面の共通色です。各画面の style.css でも上書きできます。 */
:root {
  --accent: #17665e;
  --surface: #f2f4f4;
  --text: #1c2a31;
}

:root[data-theme="dark"] {
  --accent: #77d4c1;
  --surface: #171b20;
  --text: #e9eef1;
}
"#;

fn previous_palette_with_brand_accents() -> String {
    PREVIOUS_PALETTE
        .replace("#17665e", "#8b441b")
        .replace("#77d4c1", "#efbf94")
}

pub(crate) fn valid_colors(value: &str) -> bool {
    let mut count = 0;
    for color in value.split_whitespace() {
        if color.len() != 7
            || !color.starts_with('#')
            || !color[1..].bytes().all(|b| b.is_ascii_hexdigit())
        {
            return false;
        }
        count += 1;
    }
    matches!(count, 3 | 6)
}

fn color_rules(colors: &[&str]) -> String {
    let rule = |selector: &str, colors: &[&str]| {
        format!(
            "{selector} {{\n  --accent: {};\n  --surface: {};\n  --text: {};\n}}\n",
            colors[0], colors[1], colors[2]
        )
    };
    match colors.len() {
        3 => rule(":root", colors),
        6 => {
            rule(":root[data-theme=\"light\"]", colors)
                + &rule(":root[data-theme=\"dark\"]", &colors[3..])
        }
        _ => unreachable!("validated color count"),
    }
}

// Keep hand edits intact. Only an exact match for our three- or six-color
// output can be replaced or removed by the settings panel.
fn around_colors(source: &str) -> Option<(&str, &str)> {
    let (before, tail) = source.rsplit_once(COLOR_MARK)?;
    let (rules, after) = tail.split_at(tail.find(LEGACY_BOUNDARY).unwrap_or(tail.len()));
    let colors = rules
        .split_whitespace()
        .filter_map(|s| s.strip_suffix(';'))
        .filter(|s| s.starts_with('#'))
        .collect::<Vec<_>>();
    if !valid_colors(&colors.join(" ")) || color_rules(&colors) != rules {
        return None;
    }
    // Only rebase an untouched template when replacing or clearing its overrides.
    if after.is_empty()
        && before != DEFAULT_PALETTE
        && (before == PREVIOUS_PALETTE || before == previous_palette_with_brand_accents())
    {
        return Some((DEFAULT_PALETTE, ""));
    }
    Some((before, after))
}

// An ordinary color change in Settings should not prompt for every switch.
// Only ignore the exact generated block on top of the original palette.
pub(crate) fn custom_settings(design: &Design) -> bool {
    let standard = Design::default();
    design.screen(crate::Role::Settings) != standard.screen(crate::Role::Settings)
        || (design.palette != standard.palette
            && !matches!(around_colors(&design.palette), Some((before, "")) if before == standard.palette))
}

pub(crate) fn has_colors(design: &Design) -> bool {
    around_colors(&design.palette).is_some()
}

pub(crate) fn recolor(design: &mut Design, colors: Option<&str>) -> Result<()> {
    let (before, after) = around_colors(&design.palette).unwrap_or((&design.palette, ""));
    let value = match colors {
        None => format!("{before}{after}"),
        Some(value) if valid_colors(value) => {
            let rules = color_rules(&value.split_whitespace().collect::<Vec<_>>());
            format!("{before}{COLOR_MARK}{rules}{after}")
        }
        Some(_) => return Err("配色を確認してください".into()),
    };
    design.replace("palette.css", value)
}

#[cfg(test)]
mod tests {
    use super::*;

    const LIGHT: &str = "#112233 #fafafa #080808";
    const BOTH: &str = "#224466 #f9f9f9 #010101 #b5dfff #161616 #fefefe";

    #[test]
    fn previous_standard_colors_keep_their_overrides_until_cleared() {
        let mut design = Design::default();
        let rules = color_rules(&BOTH.split_whitespace().collect::<Vec<_>>());
        for previous in [PREVIOUS_PALETTE, &previous_palette_with_brand_accents()] {
            design.palette = format!("{previous}{COLOR_MARK}{rules}");
            assert!(!custom_settings(&design));
            recolor(&mut design, Some(BOTH)).unwrap();
            assert_eq!(
                design.palette,
                format!("{DEFAULT_PALETTE}{COLOR_MARK}{rules}")
            );
            recolor(&mut design, None).unwrap();
            assert_eq!(design, Design::default());
        }

        let edited = format!("{PREVIOUS_PALETTE}button {{ padding: 4px; }}");
        design.palette = format!("{edited}{COLOR_MARK}{rules}");
        assert!(custom_settings(&design));
        recolor(&mut design, None).unwrap();
        assert_eq!(design.palette, edited);
    }

    #[test]
    fn generated_colors_do_not_count_as_a_custom_settings_layout() {
        let mut design = Design::default();
        assert!(!custom_settings(&design));
        recolor(&mut design, Some(BOTH)).unwrap();
        assert!(!custom_settings(&design));
        design.palette.push_str("button { color: red; }");
        assert!(custom_settings(&design));
        let mut layout = Design::default();
        layout
            .replace("settings/style.css", ".workspace { gap: 8px; }".into())
            .unwrap();
        assert!(custom_settings(&layout));
    }

    #[test]
    fn recoloring_preserves_the_entire_custom_design() {
        let mut design = Design::default();
        let html = design
            .screen(crate::Role::Shell)
            .html
            .replace("workspace", "workspace custom");
        design.replace("shell/layout.html", html).unwrap();
        design
            .replace(
                "shell/style.css",
                include_str!("../examples/horizontal.css").into(),
            )
            .unwrap();
        design
            .palette
            .push_str("\n@media (max-width: 820px) { main {gap: 2px;} }");
        let original = design.clone();
        assert!(!has_colors(&design));
        recolor(&mut design, Some(LIGHT)).unwrap();
        recolor(&mut design, Some(BOTH)).unwrap();
        assert!(has_colors(&design));
        assert_eq!(design.palette.matches(COLOR_MARK).count(), 1);
        assert!(!design.palette.contains("#112233"));
        assert!(design.palette.contains("#b5dfff"));
        assert!(design.palette.contains("#224466"));
        let before = design.clone();
        assert!(recolor(&mut design, Some("#aaa #bbb")).is_err());
        assert_eq!(before, design);
        recolor(&mut design, Some(BOTH)).unwrap();
        assert_eq!(before, design);
        design.validate().unwrap();
        recolor(&mut design, None).unwrap();
        assert_eq!(original, design);
    }

    #[test]
    fn old_profiles_keep_their_css_verbatim_when_changing_or_clearing_colors() {
        let mut design = Design::default();
        let original = design.palette.clone();
        let old = include_str!("../examples/compact.css").replace("46% minmax", "37% minmax");
        let tail = format!("{LEGACY_BOUNDARY}{old}\n/* user edit */\nmain {{ gap: 3px; }}");
        for colors in [LIGHT, BOTH] {
            design.palette.clone_from(&original);
            recolor(&mut design, Some(colors)).unwrap();
            design.palette.push_str(&tail);
            assert!(has_colors(&design));
            recolor(&mut design, Some(BOTH)).unwrap();
            assert_eq!(design.palette.matches(COLOR_MARK).count(), 1);
            assert!(design.palette.ends_with(&tail));
            recolor(&mut design, None).unwrap();
            assert_eq!(design.palette, format!("{original}{tail}"));
            assert!(!has_colors(&design));
        }
    }

    #[test]
    fn hand_edited_color_blocks_remain_user_owned() {
        let mut design = Design::default();
        recolor(&mut design, Some(BOTH)).unwrap();
        design.palette = design.palette.replace("#224466", "var(--brand)");
        let before = design.clone();
        assert!(!has_colors(&design));
        recolor(&mut design, Some(LIGHT)).unwrap();
        recolor(&mut design, None).unwrap();
        assert_eq!(design, before);
    }

    #[test]
    fn example_stylesheets_are_ordinary_imports_and_round_trip_with_both_palettes() {
        let dir = tempfile::tempdir().unwrap();
        let examples = std::path::Path::new(env!("CARGO_MANIFEST_DIR")).join("examples");
        for path in std::fs::read_dir(examples).unwrap() {
            let path = path.unwrap().path();
            if path.extension().is_none_or(|ext| ext != "css") {
                continue;
            }
            let mut design = Design::import(&path).unwrap();
            let source = design.clone();
            recolor(&mut design, Some(BOTH)).unwrap();
            assert!(design.palette.starts_with(&source.palette));
            for name in ["pair.css", "pair.zip"] {
                let file = dir.path().join(name);
                design.export(&file).unwrap();
                assert_eq!(Design::import(&file).unwrap(), design);
            }
            recolor(&mut design, None).unwrap();
            assert_eq!(design, source);
        }
    }
}
