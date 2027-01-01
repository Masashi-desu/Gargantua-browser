//! A deliberately small subset of CSS. The same checker runs on disk reads,
//! ZIP import, editor commands and activation. No external resources, generated
//! text, scriptable properties, animation or new at-rules.
use crate::Result;
use cssparser::{ParseError, Parser, Token};

const PROPERTIES: &str = "
    display visibility opacity box-sizing order direction
    width height min-width max-width min-height max-height
    inline-size block-size min-inline-size min-block-size max-inline-size max-block-size
    overflow overflow-x overflow-y overflow-wrap text-overflow white-space word-break
    flex flex-flow flex-direction flex-grow flex-shrink flex-wrap flex-basis
    gap column-gap row-gap align-items align-content align-self
    justify-items justify-self justify-content place-content place-items place-self
    grid grid-template grid-template-columns grid-template-rows grid-template-areas
    grid-auto-columns grid-auto-rows grid-auto-flow grid-area grid-column grid-row
    grid-column-start grid-column-end grid-row-start grid-row-end
    margin margin-block margin-inline margin-left margin-right margin-top margin-bottom
    margin-inline-start margin-inline-end margin-block-start margin-block-end
    padding padding-block padding-inline padding-left padding-right padding-top padding-bottom
    padding-inline-start padding-inline-end padding-block-start padding-block-end
    color color-scheme accent-color caret-color background background-color background-image
    background-position background-repeat background-size
    border border-width border-radius border-color border-style border-left border-right
    border-top border-bottom border-inline border-block border-inline-end border-inline-start
    border-block-end border-block-start outline outline-color outline-offset outline-width
    outline-style box-shadow text-shadow
    font font-family font-size font-weight font-style font-variant-numeric line-height
    text-align text-decoration text-decoration-color text-transform letter-spacing word-spacing
    list-style-type vertical-align aspect-ratio object-fit scrollbar-color scrollbar-width
";

const FUNCTIONS: &str = "
    var calc clamp min max repeat fit-content minmax
    rgb rgba hsl hsla hwb lab lch oklab oklch color color-mix light-dark
    linear-gradient radial-gradient conic-gradient repeating-linear-gradient
    repeating-radial-gradient repeating-conic-gradient
    is where not nth-child nth-last-child nth-of-type
";

#[derive(Clone, Copy, PartialEq)]
enum Context {
    Rules,
    Property,
    Colon,
    Value,
    Inner,
}

type Checked = std::result::Result<(), ParseError<&'static str>>;

fn check<'i>(p: &mut Parser<'i>, mut state: Context, depth: usize) -> Checked {
    use Context::*;
    if depth > 12 {
        return Err(ParseError::custom("入れ子が深すぎます"));
    }
    let mut media = false;
    let mut prelude = false;
    while !p.is_exhausted() {
        let token = p.next()?.clone();
        if state == Property {
            match token {
                Token::Ident(ref name)
                    if name.starts_with("--")
                        || PROPERTIES
                            .split_ascii_whitespace()
                            .any(|v| v.eq_ignore_ascii_case(name)) =>
                {
                    state = Colon
                }
                Token::Semicolon => {}
                _ => return Err(ParseError::custom("未対応のCSSプロパティです")),
            }
            continue;
        }
        if state == Colon {
            if token != Token::Colon {
                return Err(ParseError::custom("CSSのプロパティ名の後に : が必要です"));
            }
            state = Value;
            continue;
        }
        match token {
            Token::AtKeyword(ref name)
                if state == Rules && !prelude && name.eq_ignore_ascii_case("media") =>
            {
                media = true
            }
            Token::CurlyBracketBlock if state == Rules && prelude => {
                p.parse_nested_block(|nested| {
                    check(nested, if media { Rules } else { Property }, depth + 1)
                })?;
                media = false;
                prelude = false;
                continue;
            }
            Token::Semicolon if state == Value => state = Property,
            Token::SquareBracketBlock | Token::ParenthesisBlock | Token::Function(_) => {
                if let Token::Function(ref f) = token
                    && !FUNCTIONS
                        .split_ascii_whitespace()
                        .any(|v| v.eq_ignore_ascii_case(f))
                {
                    return Err(ParseError::custom("外部参照または未対応のCSS関数です"));
                }
                p.parse_nested_block(|nested| check(nested, Inner, depth + 1))?;
            }
            Token::Ident(_)
            | Token::Hash(_)
            | Token::IDHash(_)
            | Token::Colon
            | Token::Number { .. }
            | Token::Percentage { .. }
            | Token::Dimension { .. }
            | Token::Comma
            | Token::QuotedString(_)
            | Token::IncludeMatch
            | Token::DashMatch
            | Token::PrefixMatch
            | Token::SuffixMatch
            | Token::SubstringMatch
            | Token::Delim('.' | '*' | '/' | '+' | '-' | '~' | '>' | '=' | '%' | '|') => {}
            _ => {
                return Err(ParseError::custom(
                    "外部参照、優先指定、または未対応のCSS構文です",
                ));
            }
        }
        if state == Rules {
            prelude = true
        }
    }
    if prelude || state == Colon {
        return Err(ParseError::custom("CSSの宣言が完了していません"));
    }
    Ok(())
}

pub(crate) fn validate(text: &str) -> Result<()> {
    if text
        .bytes()
        .any(|b| b == b'\\' || (b.is_ascii_control() && !b.is_ascii_whitespace()))
    {
        return Err("CSSのエスケープ文字、制御文字は使用できません".into());
    }
    // CSS allows implicit closing at EOF. Require matching delimiters here
    // so an unfinished edit cannot consume the following rules.
    let mut bytes = text.bytes().peekable();
    let mut stack = Vec::new();
    let mut quote = None;
    let mut comment = false;
    while let Some(b) = bytes.next() {
        if comment {
            if b == b'*' && bytes.next_if_eq(&b'/').is_some() {
                comment = false
            }
        } else if let Some(q) = quote {
            if b == q {
                quote = None
            }
        } else {
            match b {
                b'/' if bytes.next_if_eq(&b'*').is_some() => comment = true,
                b'"' | b'\'' => quote = Some(b),
                b'(' => stack.push(b')'),
                b'[' => stack.push(b']'),
                b'{' => stack.push(b'}'),
                b')' | b']' | b'}' if stack.pop() != Some(b) => {
                    return Err("CSSの括弧の対応が正しくありません".into());
                }
                _ => {}
            }
            if stack.len() > 12 {
                return Err("CSSの入れ子が深すぎます".into());
            }
        }
    }
    if !stack.is_empty() || quote.is_some() || comment {
        return Err("未完了のCSSです".into());
    }
    let mut input = Parser::new(text);
    check(&mut input, Context::Rules, 0).map_err(|e| {
        let loc = input.current_source_location();
        format!("{}行 {}列 {}", loc.line + 1, loc.column, e.kind)
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn restrict_css_even_in_variables_and_nested_blocks() {
        validate(r#"@media (max-width: 680px) { [data-ui="address"]:focus { width: min(100%, calc(12px + 2em)); } }"#).unwrap();
        for bad in [
            r#"a { --x: url("https://example.org"); }"#,
            "@import 'style.css';",
            "a {background: image-set('x.png' 1x)}",
            r#"p {background:\75rl(x)}"#,
            "a{--x: uRl(foo)}",
            "p {content: 'foo'}",
            "p {behavior: none}",
            "a{color:var(--x, attr(title))}",
            "a{color:red !important}",
            "a{font: 12px sans",
            "a { -webkit-user-modify: read-write; }",
            "a{--x: -webkit-image-set('foo' 1x)}",
            "body{} </style><script>",
            "@media (min-width: 20em) { a { color:red; background:URL('x'); } }",
        ] {
            assert!(validate(bad).is_err(), "{bad}");
        }
    }
}
