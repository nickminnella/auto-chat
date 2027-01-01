//! Reading a request. Nothing here needs a simulator.

use serde_json::Value;

/// The longest gesture we will play, so a mistake can't hold a finger down.
const MAX_GESTURE_MS: f64 = 60_000.0;
const MAX_POINTS: usize = 2_000;

/// A place on the screen (fractions of it) and when to be there.
#[derive(Debug, Clone, Copy, PartialEq)]
pub struct Point {
    pub x: f64,
    pub y: f64,
    pub ms: f64,
}

#[derive(Debug, PartialEq)]
pub enum Command {
    Touch { points: Vec<Point> },
    Key { usage: u32, modifiers: Vec<u32> },
    Home,
    Launch { bundle: String },
    Front,
    Elements,
    Still,
    Picture { path: std::path::PathBuf },
}

/// Returns the request's id (null if it has none) and what it asks for.
pub fn parse(line: &str) -> (Value, Result<Command, String>) {
    match serde_json::from_str::<Value>(line) {
        Ok(request) => (
            request.get("id").cloned().unwrap_or(Value::Null),
            command(&request),
        ),
        Err(e) => (
            Value::Null,
            Err(format!("the request is not valid JSON: {e}")),
        ),
    }
}

fn command(request: &Value) -> Result<Command, String> {
    let text = |name: &str| -> Result<String, String> {
        request
            .get(name)
            .and_then(Value::as_str)
            .map(str::to_string)
            .ok_or_else(|| format!("the request needs a \"{name}\" string"))
    };
    Ok(match text("cmd")?.as_str() {
        "touch" => Command::Touch {
            points: points(request.get("points"))?,
        },
        "key" => key(request)?,
        "home" => Command::Home,
        "launch" => {
            let bundle = text("bundle")?;
            if bundle.is_empty() || bundle.contains('\0') {
                return Err("\"bundle\" is not a bundle identifier".into());
            }
            Command::Launch { bundle }
        }
        "front" => Command::Front,
        "elements" => Command::Elements,
        "still" => Command::Still,
        "picture" => {
            let path = std::path::PathBuf::from(text("path")?);
            if !path.is_absolute() || path.as_os_str().as_encoded_bytes().contains(&0) {
                return Err("\"path\" must be a whole path to a file".into());
            }
            Command::Picture { path }
        }
        other => return Err(format!("unknown command \"{other}\"")),
    })
}

fn points(value: Option<&Value>) -> Result<Vec<Point>, String> {
    let list = value
        .and_then(Value::as_array)
        .ok_or("\"points\" must be a list of [x, y, ms]")?;
    if list.is_empty() || list.len() > MAX_POINTS {
        return Err(format!(
            "\"points\" needs between 1 and {MAX_POINTS} entries"
        ));
    }
    let mut out: Vec<Point> = Vec::with_capacity(list.len());
    for entry in list {
        let numbers: Option<Vec<f64>> = entry
            .as_array()
            .and_then(|parts| parts.iter().map(Value::as_f64).collect());
        let Some(&[x, y, ms]) = numbers.as_deref() else {
            return Err("each point must be three numbers: [x, y, ms]".into());
        };
        if !(0.0..=1.0).contains(&x) || !(0.0..=1.0).contains(&y) {
            return Err(format!(
                "x and y are fractions of the screen from 0 to 1, not {x}, {y}"
            ));
        }
        if !(0.0..=MAX_GESTURE_MS).contains(&ms) {
            return Err(format!(
                "a point's time must be from 0 to {MAX_GESTURE_MS} ms"
            ));
        }
        if out.last().is_some_and(|before| ms < before.ms) {
            return Err("point times must not go backwards".into());
        }
        out.push(Point { x, y, ms });
    }
    Ok(out)
}

fn key(request: &Value) -> Result<Command, String> {
    let within = |value: &Value, low: u64, high: u64| {
        value
            .as_u64()
            .filter(|n| (low..=high).contains(n))
            .and_then(|n| u32::try_from(n).ok())
    };
    let usage = request
        .get("usage")
        .and_then(|usage| within(usage, 0x01, 0xE7))
        .ok_or("\"usage\" must be a HID keyboard usage from 1 to 231")?;
    let modifiers = match request.get("modifiers") {
        None | Some(Value::Null) => Vec::new(),
        Some(value) => value
            .as_array()
            .and_then(|list| list.iter().map(|m| within(m, 0xE0, 0xE7)).collect())
            .ok_or("\"modifiers\" must be a list of modifier usages from 224 to 231")?,
    };
    Ok(Command::Key { usage, modifiers })
}

#[cfg(test)]
mod tests {
    use super::*;

    fn ok(line: &str) -> Command {
        parse(line).1.unwrap()
    }

    #[test]
    fn reads_every_command_and_keeps_the_id() {
        let (id, command) =
            parse(r#"{"id":7,"cmd":"touch","points":[[0.5,0.5,0],[0.5,0.25,50.5]]}"#);
        assert_eq!(id, serde_json::json!(7));
        assert_eq!(
            command.unwrap(),
            Command::Touch {
                points: vec![
                    Point {
                        x: 0.5,
                        y: 0.5,
                        ms: 0.0
                    },
                    Point {
                        x: 0.5,
                        y: 0.25,
                        ms: 50.5
                    }
                ]
            }
        );
        assert_eq!(
            ok(r#"{"cmd":"key","usage":25,"modifiers":[227]}"#),
            Command::Key {
                usage: 25,
                modifiers: vec![227]
            }
        );
        assert_eq!(
            ok(r#"{"cmd":"key","usage":40}"#),
            Command::Key {
                usage: 40,
                modifiers: vec![]
            }
        );
        assert_eq!(ok(r#"{"cmd":"home"}"#), Command::Home);
        assert_eq!(
            ok(r#"{"cmd":"launch","bundle":"a.b"}"#),
            Command::Launch {
                bundle: "a.b".into()
            }
        );
        assert_eq!(ok(r#"{"cmd":"front"}"#), Command::Front);
        assert_eq!(ok(r#"{"cmd":"elements"}"#), Command::Elements);
        assert_eq!(ok(r#"{"cmd":"still"}"#), Command::Still);
    }

    #[test]
    fn refuses_bad_requests_but_still_knows_the_id() {
        for bad in [
            r#"{"id":3}"#,
            r#"{"id":3,"cmd":"reboot"}"#,
            r#"{"id":3,"cmd":"touch"}"#,
            r#"{"id":3,"cmd":"touch","points":[]}"#,
            r#"{"id":3,"cmd":"touch","points":[[2,0,0]]}"#,
            r#"{"id":3,"cmd":"touch","points":[[0,0]]}"#,
            r#"{"id":3,"cmd":"touch","points":[[0,0,0,1]]}"#,
            r#"{"id":3,"cmd":"touch","points":[[0,"0",0]]}"#,
            r#"{"id":3,"cmd":"touch","points":[[0,0,10],[0,0,5]]}"#,
            r#"{"id":3,"cmd":"touch","points":[[0,0,100000]]}"#,
            r#"{"id":3,"cmd":"key","usage":0}"#,
            r#"{"id":3,"cmd":"key","usage":232}"#,
            r#"{"id":3,"cmd":"key","usage":4,"modifiers":[4]}"#,
            r#"{"id":3,"cmd":"key","usage":4,"modifiers":225}"#,
            r#"{"id":3,"cmd":"launch","bundle":""}"#,
            r#"{"id":3,"cmd":"launch"}"#,
            r#"{"id":3,"cmd":"picture"}"#,
            r#"{"id":3,"cmd":"picture","path":"shot.jpg"}"#,
        ] {
            let (id, command) = parse(bad);
            assert_eq!(id, serde_json::json!(3), "{bad}");
            assert!(command.is_err(), "{bad}");
        }
        assert_eq!(
            parse(r#"{"id":4,"cmd":"picture","path":"/tmp/shot.jpg"}"#).1,
            Ok(Command::Picture {
                path: "/tmp/shot.jpg".into()
            })
        );
        assert_eq!(parse("nonsense").0, Value::Null);
        assert!(parse("nonsense").1.is_err());
    }
}
