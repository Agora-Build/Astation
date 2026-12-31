//! The canvas the user and the voice AI share. The app has it: the Station asks
//! for it before an answer, and passes on what the AI draws while it draws.
use base64::{engine::general_purpose::STANDARD, Engine};
use serde_json::{json, Map, Value};

/// After the context when the AI may see the canvas. Agora sends it back with
/// each request, so the Station keeps nothing about it.
pub(super) const MAY_SEE: &str = "\n<canvas>on</canvas>";
/// Of a result with a picture, in bytes.
pub(super) const WITH_PICTURE: usize = 240_000;
/// Of one call.
const MOST_CHANGES: usize = 50;
const LONGEST_CHANGE: usize = 4096;

pub(super) const SEE: &str = "\
Shows you the canvas as it is now: its size, the things on it, and a picture when the user drew by hand. \
Of a hand-drawn line the list has only some points: look at the picture. \
\"by\" says who made a thing: \"you\", \"the owner\" (the user) or \"the coding agent\".";

pub(super) const DRAW: &str = r#"Draws on the canvas. Each change is one of:
{"do":"add","kind":"box","id":"v1","x":..,"y":..,"w":..,"h":..,"words":".."} (words optional, centred in it)
{"do":"add","kind":"circle","id":"v2","x":..,"y":..,"w":..,"h":..} (an ellipse in that rectangle)
{"do":"add","kind":"arrow","id":"v3","from":"<id>","to":"<id>","words":".."} (between two things; the app finds its place; an end may also be [x,y])
{"do":"add","kind":"line","id":"v4","points":[[x,y],..]}
{"do":"add","kind":"words","id":"v5","x":..,"y":..,"words":".."} (x,y is the top left of the first line; "size" is optional; an emoji is words too)
{"do":"change","id":"<yours>", the fields to change}
{"do":"remove","id":"<yours>"}
Everything may have "ink": black, red, orange, yellow, green, blue, purple, pink, brown or gray; without it yours are purple. An arrow may have "form": straight, elbow, double (a head at both ends), two-way or circular. Everything but words may have "wide": thin, medium or thick, and "dash": solid, dashed or dotted. There is no filling.
Give new things ids of your own that begin with v and aren't taken. Change and remove only your own things. Don't cover what is there. Leave some room between things. Few, clear things; short words, in the user's language. At most 50 changes."#;

/// What the app answered to `see_canvas`, and its picture apart, if it is one.
pub(super) fn seen(result: &str) -> (Value, Option<String>) {
    let mut seen: Value = serde_json::from_str(result).unwrap_or_default();
    let picture = seen.as_object_mut().and_then(|seen| seen.remove("picture"));
    let is_png = |picture: &String| STANDARD.decode(picture).is_ok_and(|png| png.starts_with(b"\x89PNG"));
    let picture = match picture {
        Some(Value::String(picture)) => Some(picture).filter(is_png),
        _ => None,
    };
    (seen, picture)
}

/// For the AI, which takes pictures only in a user's message.
pub(super) fn message(text: &str, picture: Option<String>) -> Value {
    // Words on the canvas can't close its tag.
    let text = format!("<canvas>\n{}\n</canvas>", text.replace("</canvas", "< /canvas"));
    let content = match picture {
        Some(picture) => json!([{"type": "text", "text": text},
            {"type": "image_url", "image_url": {"url": format!("data:image/png;base64,{picture}")}}]),
        None => json!(text),
    };
    json!({"role": "user", "content": content})
}

/// Finds the changes in the arguments of a `draw` that the AI is still writing.
#[derive(Default)]
pub(super) struct Changes {
    read: usize,
    depth: usize,
    /// Whether it is inside a list, and where the change it reads begins.
    list: bool,
    begin: usize,
    string: bool,
    escaped: bool,
    found: usize,
    passed: usize,
}

impl Changes {
    /// Those that are whole now and weren't before. `written` is all there is so far.
    pub(super) fn more(&mut self, written: &str) -> Vec<Value> {
        let mut more = vec![];
        for (at, byte) in written.bytes().enumerate().skip(self.read) {
            match byte {
                _ if self.escaped => self.escaped = false,
                b'\\' if self.string => self.escaped = true,
                b'"' => self.string = !self.string,
                _ if self.string => {}
                b'{' | b'[' => {
                    match self.depth {
                        1 => self.list = byte == b'[',
                        2 => self.begin = at,
                        _ => {}
                    }
                    self.depth += 1;
                }
                b'}' | b']' => {
                    self.depth = self.depth.saturating_sub(1);
                    if self.depth == 2 && self.list && byte == b'}' {
                        self.found += 1;
                        let change = &written[self.begin..=at];
                        if self.found > MOST_CHANGES || change.len() > LONGEST_CHANGE { continue }
                        let Ok(change) = serde_json::from_str(change) else { continue };
                        self.passed += 1;
                        more.push(change);
                    }
                }
                _ => {}
            }
        }
        self.read = written.len();
        more
    }

    /// The tool's result: what the app says of the changes it got, and what it didn't get.
    pub(super) fn result(&self, written: &str, app: &str) -> String {
        let all = serde_json::from_str::<Value>(written).ok().and_then(|written| written["changes"].as_array().map(Vec::len));
        let mut result: Map<String, Value> = serde_json::from_str(app).unwrap_or_default();
        let dropped = all.unwrap_or(self.found).saturating_sub(self.passed) as u64;
        if dropped > 0 {
            let left_out = result.get("left_out").and_then(Value::as_u64).unwrap_or(0);
            result.insert("left_out".into(), json!(left_out.saturating_add(dropped)));
        }
        if all.is_none() {
            result.entry("error").or_insert(json!("changes is not a whole JSON list; what was whole of it is drawn"));
        }
        Value::Object(result).to_string()
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    const TRICKY: &str = r#"{ "note": {"changes": 1}, "changes" : [
        {"do":"add","kind":"box","id":"v1","x":-10.25,"y":1e2,"w":120,"h":60,"words":"a \"]},{[\" b \\"},
        {"do":"add","kind":"words","id":"v2","x":1,"y":2,"words":"\u8bbe\u8ba1，开发 🙂 {"},{"do":"add","kind":"line","id":"v3","points":[[1,2],[3,4]]}
        , {"do":"add","kind":"arrow","id":"v4","from":"v1","to":[5,6]} ] }"#;

    /// Handed over so many letters at a time.
    fn read(written: &str, letters: usize) -> (Changes, Vec<Vec<Value>>) {
        let (mut changes, mut parts, mut so_far) = (Changes::default(), vec![], String::new());
        for part in written.chars().collect::<Vec<_>>().chunks(letters) {
            so_far.extend(part);
            parts.push(changes.more(&so_far));
        }
        (changes, parts)
    }

    fn many(count: usize) -> String {
        json!({"changes": (0..count).map(|n| json!({"do": "remove", "id": n})).collect::<Vec<_>>()}).to_string()
    }

    #[test]
    fn a_change_is_found_as_soon_as_it_is_whole_wherever_the_text_is_cut() {
        let all = serde_json::from_str::<Value>(TRICKY).unwrap()["changes"].take();
        for letters in 1..=TRICKY.len() {
            let (changes, parts) = read(TRICKY, letters);
            assert_eq!(json!(parts.concat()), all, "{letters} letters at a time");
            assert_eq!(changes.result(TRICKY, r#"{"drawn":4}"#), r#"{"drawn":4}"#);
        }
        let found: String = TRICKY.chars().zip(read(TRICKY, 1).1).filter(|(_, more)| !more.is_empty()).map(|(letter, _)| letter).collect();
        assert_eq!(found, "}}}}");
    }

    #[test]
    fn what_the_app_does_not_get_is_left_out() {
        let long = |words: usize| json!({"changes": [{"do": "add", "id": "v1", "words": "x".repeat(words)}, {"do": "remove", "id": "v2"}]}).to_string();
        let fits = LONGEST_CHANGE - r#"{"do":"add","id":"v1","words":""}"#.len();
        for (written, passed, result) in [
            (many(50), 50, json!({"drawn": 3})),
            (many(51), 50, json!({"drawn": 3, "left_out": 1})),
            (long(fits), 2, json!({"drawn": 3})),
            (long(fits + 1), 1, json!({"drawn": 3, "left_out": 1})),
            (r#"{"changes":["{\"do\":\"remove\"}",{"do":"remove","id":"v1"},7]}"#.into(), 1, json!({"drawn": 3, "left_out": 2})),
            (r#"{"changes":[]}"#.into(), 0, json!({"drawn": 3})),
        ] {
            let (changes, parts) = read(&written, 7);
            assert_eq!(parts.concat().len(), passed, "{written}");
            assert_eq!(serde_json::from_str::<Value>(&changes.result(&written, r#"{"drawn":3}"#)).unwrap(), result, "{written}");
        }
        let (changes, _) = read(&many(52), 9);
        for (app, result) in [(r#"{"drawn":4,"left_out":3}"#, r#"{"drawn":4,"left_out":5}"#), (r#"{"error":"no answer"}"#, r#"{"error":"no answer","left_out":2}"#), ("[]", r#"{"left_out":2}"#)] {
            assert_eq!(changes.result(&many(52), app), result);
        }
    }

    #[test]
    fn what_is_whole_of_a_broken_list_is_drawn_and_the_ai_hears_that_it_broke() {
        for (written, passed, left_out) in [
            (r#"{"changes":[{"do":"remove","id":"v1"},{"do":"rem"#, 1, 0),
            (r#"{"changes":[{"do":"remove","id":"v1"},{"do":"remove","id":"v2"}"#, 2, 0),
            (r#"{"changes":[{"do":"remove","id":"v1"},{do:"remove"},{"do":"remove","id":"v2"}]}"#, 2, 1),
            (r#"{"changes":[{"do":"remove","id":"v1"}]}}}]] {"#, 1, 0),
            (r#"{"changes":{"v1":{"do":"remove"}}}"#, 0, 0),
            (r#"[{"do":"remove","id":"v1"}]"#, 0, 0),
            ("", 0, 0),
        ] {
            let (changes, parts) = read(written, 3);
            assert_eq!(parts.concat().len(), passed, "{written}");
            let result: Value = serde_json::from_str(&changes.result(written, r#"{"drawn":1}"#)).unwrap();
            assert!(result["error"].is_string() && result["drawn"] == 1, "{written}: {result}");
            assert_eq!(result["left_out"].as_u64().unwrap_or(0), left_out, "{written}");
        }
    }

    #[test]
    fn only_a_real_picture_goes_to_the_ai() {
        let png = STANDARD.encode(b"\x89PNG\r\n\x1a\n and more");
        let (text, picture) = seen(&json!({"things": [], "picture": png}).to_string());
        assert_eq!((text, picture.as_deref()), (json!({"things": []}), Some(&*png)));
        for wrong in [json!(""), json!("no picture"), json!(format!("{png}\" ")), json!(&png[1..]), json!(STANDARD.encode("words")), json!(7), Value::Null] {
            assert_eq!(seen(&json!({"things": [], "picture": wrong}).to_string()), (json!({"things": []}), None), "{wrong}");
        }
        assert_eq!(seen("[7]"), (json!([7]), None));
    }
}
