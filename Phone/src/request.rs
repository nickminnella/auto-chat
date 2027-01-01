//! The parts of a request that need no phone: reading it, placing and timing
//! touches, picking the app for a URL and measuring a screenshot.

use serde_json::Value;

/// The longest gesture we will play, so a mistake can't hold a finger down.
const MAX_GESTURE_MS: u64 = 60_000;
const MAX_POINTS: usize = 2_000;
/// How often a moving finger is reported (about 60 Hz).
const STEP_MS: u64 = 16;
/// A contact shorter than this may not register.
const MIN_HOLD_MS: u64 = 50;

#[derive(Debug, Clone, Copy, PartialEq)]
pub struct Point {
    pub x: f64,
    pub y: f64,
    pub ms: u64,
}

#[derive(Debug, PartialEq)]
pub enum Command {
    Screenshot { path: String },
    Touch { points: Vec<Point> },
    Key { usage: u8, modifiers: Vec<u8> },
    Home,
    Launch { bundle: String },
    OpenUrl { url: String, bundle: String },
    Clipboard { text: String },
    Apps,
    Front,
}

impl Command {
    /// Whether this input can end on the Home Screen: the Home button, a swipe
    /// up from the bottom edge, or a Command shortcut.
    pub fn may_go_home(&self) -> bool {
        match self {
            Command::Home => true,
            Command::Touch { points } => match (points.first(), points.last()) {
                (Some(first), Some(last)) => first.y >= 0.96 && first.y - last.y > 0.05,
                _ => false,
            },
            Command::Key { modifiers, .. } => modifiers.iter().any(|&key| key == 227 || key == 231),
            _ => false,
        }
    }
}

/// Returns the request's id (null if it has none) and what it asks for.
pub fn parse(line: &str) -> (Value, Result<Command, String>) {
    match serde_json::from_str::<Value>(line) {
        Ok(request) => (request.get("id").cloned().unwrap_or(Value::Null), command(&request)),
        Err(e) => (Value::Null, Err(format!("the request is not valid JSON: {e}"))),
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
    let filled = |name: &str| -> Result<String, String> {
        text(name).and_then(|value| match value.is_empty() {
            true => Err(format!("\"{name}\" is empty")),
            false => Ok(value),
        })
    };
    Ok(match text("cmd")?.as_str() {
        "screenshot" => {
            let path = filled("path")?;
            if !path.starts_with('/') {
                return Err("\"path\" must be an absolute path".into());
            }
            Command::Screenshot { path }
        }
        "touch" => Command::Touch {
            points: points(request.get("points"))?,
        },
        "key" => key(request)?,
        "home" => Command::Home,
        "launch" => Command::Launch {
            bundle: filled("bundle")?,
        },
        "open_url" => {
            let url = filled("url")?;
            let bundle = match request.get("bundle") {
                Some(_) => filled("bundle")?,
                None => bundle_for_url(&url)?.to_string(),
            };
            Command::OpenUrl { url, bundle }
        }
        "clipboard" => Command::Clipboard { text: text("text")? },
        "apps" => Command::Apps,
        "front" => Command::Front,
        other => return Err(format!("unknown command \"{other}\"")),
    })
}

fn points(value: Option<&Value>) -> Result<Vec<Point>, String> {
    let list = value
        .and_then(Value::as_array)
        .ok_or("\"points\" must be a list of [x, y, ms]")?;
    if list.is_empty() || list.len() > MAX_POINTS {
        return Err(format!("\"points\" needs between 1 and {MAX_POINTS} entries"));
    }
    let mut out: Vec<Point> = Vec::with_capacity(list.len());
    for entry in list {
        let [x, y, ms] = entry
            .as_array()
            .map(|parts| parts.iter().filter_map(Value::as_f64).collect::<Vec<_>>())
            .filter(|numbers| numbers.len() == 3 && entry.as_array().is_some_and(|parts| parts.len() == 3))
            .and_then(|numbers| <[f64; 3]>::try_from(numbers).ok())
            .ok_or("each point must be three numbers: [x, y, ms]")?;
        if !(0.0..=1.0).contains(&x) || !(0.0..=1.0).contains(&y) {
            return Err(format!("x and y are fractions of the screen from 0 to 1, not {x}, {y}"));
        }
        if !(0.0..=MAX_GESTURE_MS as f64).contains(&ms) {
            return Err(format!("a point's time must be from 0 to {MAX_GESTURE_MS} ms"));
        }
        let ms = ms.round() as u64;
        if out.last().is_some_and(|before| ms < before.ms) {
            return Err("point times must not go backwards".into());
        }
        out.push(Point { x, y, ms });
    }
    Ok(out)
}

fn key(request: &Value) -> Result<Command, String> {
    let usage = request
        .get("usage")
        .and_then(Value::as_u64)
        .filter(|usage| (0x01..=0xE7).contains(usage))
        .ok_or("\"usage\" must be a HID keyboard usage from 1 to 231")? as u8;
    let modifiers = match request.get("modifiers") {
        None | Some(Value::Null) => Vec::new(),
        Some(value) => value
            .as_array()
            .and_then(|list| {
                list.iter()
                    .map(|m| m.as_u64().filter(|m| (0xE0..=0xE7).contains(m)).map(|m| m as u8))
                    .collect::<Option<Vec<_>>>()
            })
            .ok_or("\"modifiers\" must be a list of modifier usages from 224 to 231")?,
    };
    Ok(Command::Key { usage, modifiers })
}

/// A fraction of the screen in the touchscreen's 16-bit space.
pub fn scale(fraction: f64) -> u16 {
    (fraction.clamp(0.0, 1.0) * f64::from(u16::MAX)).round() as u16
}

/// One contact report: when to send it (ms from the start) and where.
#[derive(Debug, Clone, Copy, PartialEq)]
pub struct Frame {
    pub ms: u64,
    pub x: u16,
    pub y: u16,
}

/// The contact reports for a gesture, and when to lift the finger (at the last
/// report's position). `points` must be non-empty and in time order.
pub fn frames(points: &[Point]) -> (Vec<Frame>, u64) {
    let frame = |x: f64, y: f64, ms: u64| Frame {
        ms,
        x: scale(x),
        y: scale(y),
    };
    let first = points[0];
    let mut out = vec![frame(first.x, first.y, first.ms)];
    for pair in points.windows(2) {
        let (from, to) = (pair[0], pair[1]);
        let mut ms = from.ms + STEP_MS;
        while ms < to.ms {
            let t = (ms - from.ms) as f64 / (to.ms - from.ms) as f64;
            out.push(frame(from.x + (to.x - from.x) * t, from.y + (to.y - from.y) * t, ms));
            ms += STEP_MS;
        }
        out.push(frame(to.x, to.y, to.ms));
    }
    let release = points[points.len() - 1].ms.max(first.ms + MIN_HOLD_MS);
    (out, release)
}

/// Which app to hand a URL to. The phone can only be asked to open a URL *in an
/// app*, so a scheme we don't know needs the request to name one.
pub fn bundle_for_url(url: &str) -> Result<&'static str, String> {
    let scheme = url
        .split_once(':')
        .map(|(scheme, _)| scheme.to_ascii_lowercase())
        .unwrap_or_default();
    Ok(match scheme.as_str() {
        "http" | "https" => "com.apple.mobilesafari",
        "mailto" => "com.apple.mobilemail",
        "sms" | "imessage" => "com.apple.MobileSMS",
        "tel" => "com.apple.mobilephone",
        "facetime" | "facetime-audio" => "com.apple.facetime",
        "maps" => "com.apple.Maps",
        "music" => "com.apple.Music",
        "shortcuts" => "com.apple.shortcuts",
        "calshow" => "com.apple.mobilecal",
        "prefs" | "app-prefs" => "com.apple.Preferences",
        "" => return Err(format!("\"{url}\" is not a URL: it has no scheme such as https:")),
        _ => {
            return Err(format!(
                "no app is known for {scheme}: links; send \"bundle\" with the app to open it in"
            ))
        }
    })
}

/// Width and height in pixels of a PNG or JPEG.
pub fn image_size(bytes: &[u8]) -> Option<(u32, u32)> {
    let number = |at: usize, len: usize| -> Option<u32> {
        Some(bytes.get(at..at + len)?.iter().fold(0, |n, &b| (n << 8) | u32::from(b)))
    };
    if bytes.starts_with(b"\x89PNG\r\n\x1a\n") {
        return Some((number(16, 4)?, number(20, 4)?));
    }
    if !bytes.starts_with(&[0xFF, 0xD8]) {
        return None;
    }
    let mut at = 2;
    while *bytes.get(at)? == 0xFF {
        let marker = *bytes.get(at + 1)?;
        // Start-of-frame markers, less the three that share their range.
        if (0xC0..=0xCF).contains(&marker) && ![0xC4, 0xC8, 0xCC].contains(&marker) {
            return Some((number(at + 7, 2)?, number(at + 5, 2)?));
        }
        at += 2 + number(at + 2, 2)? as usize;
    }
    None
}

#[cfg(test)]
mod tests {
    use super::*;

    fn ok(line: &str) -> Command {
        parse(line).1.unwrap()
    }

    fn point(x: f64, y: f64, ms: u64) -> Point {
        Point { x, y, ms }
    }

    #[test]
    fn knows_which_inputs_can_go_home() {
        let goes = |line: &str| ok(line).may_go_home();
        assert!(goes(r#"{"cmd":"home"}"#));
        assert!(goes(r#"{"cmd":"touch","points":[[0.5,0.99,0],[0.5,0.4,200]]}"#));
        assert!(goes(r#"{"cmd":"key","usage":11,"modifiers":[227]}"#));
        // A tap on the tab bar, and a scroll.
        assert!(!goes(r#"{"cmd":"touch","points":[[0.5,0.97,0]]}"#));
        assert!(!goes(r#"{"cmd":"touch","points":[[0.5,0.8,0],[0.5,0.3,300]]}"#));
        assert!(!goes(r#"{"cmd":"key","usage":4,"modifiers":[225]}"#));
    }

    #[test]
    fn reads_every_command_and_keeps_the_id() {
        let (id, command) = parse(r#"{"id":7,"cmd":"screenshot","path":"/tmp/a.png"}"#);
        assert_eq!(id, serde_json::json!(7));
        assert_eq!(
            command.unwrap(),
            Command::Screenshot {
                path: "/tmp/a.png".into()
            }
        );
        assert_eq!(
            ok(r#"{"id":1,"cmd":"touch","points":[[0.5,0.5,0],[0.5,0.5,50]]}"#),
            Command::Touch {
                points: vec![point(0.5, 0.5, 0), point(0.5, 0.5, 50)]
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
            Command::Launch { bundle: "a.b".into() }
        );
        assert_eq!(
            ok(r#"{"cmd":"open_url","url":"https://example.com"}"#),
            Command::OpenUrl {
                url: "https://example.com".into(),
                bundle: "com.apple.mobilesafari".into()
            }
        );
        assert_eq!(
            ok(r#"{"cmd":"open_url","url":"x:y","bundle":"a.b"}"#),
            Command::OpenUrl {
                url: "x:y".into(),
                bundle: "a.b".into()
            }
        );
        assert_eq!(
            ok(r#"{"cmd":"clipboard","text":""}"#),
            Command::Clipboard { text: String::new() }
        );
        assert_eq!(ok(r#"{"cmd":"apps"}"#), Command::Apps);
        assert_eq!(ok(r#"{"cmd":"front"}"#), Command::Front);
    }

    #[test]
    fn refuses_bad_requests_but_still_knows_the_id() {
        for bad in [
            r#"{"id":3}"#,
            r#"{"id":3,"cmd":"reboot"}"#,
            r#"{"id":3,"cmd":"screenshot","path":"a.png"}"#,
            r#"{"id":3,"cmd":"touch","points":[]}"#,
            r#"{"id":3,"cmd":"touch","points":[[2,0,0]]}"#,
            r#"{"id":3,"cmd":"touch","points":[[0,0]]}"#,
            r#"{"id":3,"cmd":"touch","points":[[0,0,0,1]]}"#,
            r#"{"id":3,"cmd":"touch","points":[[0,0,10],[0,0,5]]}"#,
            r#"{"id":3,"cmd":"touch","points":[[0,0,100000]]}"#,
            r#"{"id":3,"cmd":"key","usage":0}"#,
            r#"{"id":3,"cmd":"key","usage":4,"modifiers":[4]}"#,
            r#"{"id":3,"cmd":"launch","bundle":""}"#,
            r#"{"id":3,"cmd":"open_url","url":"weird:thing"}"#,
            r#"{"id":3,"cmd":"open_url","url":"example.com"}"#,
        ] {
            let (id, command) = parse(bad);
            assert_eq!(id, serde_json::json!(3), "{bad}");
            assert!(command.is_err(), "{bad}");
        }
        assert_eq!(parse("nonsense").0, Value::Null);
        assert!(parse("nonsense").1.is_err());
    }

    #[test]
    fn scales_fractions_to_sixteen_bits() {
        assert_eq!(
            (scale(0.0), scale(0.5), scale(1.0), scale(7.0)),
            (0, 32768, 65535, 65535)
        );
    }

    #[test]
    fn a_tap_holds_still_and_lifts() {
        let (frames, release) = frames(&[point(0.5, 0.5, 0), point(0.5, 0.5, 50)]);
        assert_eq!(frames.iter().map(|f| f.ms).collect::<Vec<_>>(), [0, 16, 32, 48, 50]);
        assert!(frames.iter().all(|f| (f.x, f.y) == (32768, 32768)));
        assert_eq!(release, 50);
    }

    #[test]
    fn an_instant_tap_is_still_held_briefly() {
        assert_eq!(frames(&[point(0.0, 0.0, 10)]).1, 60);
    }

    #[test]
    fn a_swipe_moves_evenly_and_ends_where_asked() {
        let (frames, release) = frames(&[point(0.0, 1.0, 0), point(1.0, 0.0, 160)]);
        assert_eq!(frames.len(), 11);
        assert_eq!(
            frames[5],
            Frame {
                ms: 80,
                x: 32768,
                y: 32768
            }
        );
        assert_eq!(
            frames[10],
            Frame {
                ms: 160,
                x: 65535,
                y: 0
            }
        );
        assert!(frames
            .windows(2)
            .all(|pair| pair[0].x < pair[1].x && pair[0].ms < pair[1].ms));
        assert_eq!(release, 160);
    }

    #[test]
    fn measures_png_and_jpeg() {
        let mut png = b"\x89PNG\r\n\x1a\n\0\0\0\x0dIHDR".to_vec();
        png.extend(1170u32.to_be_bytes());
        png.extend(2532u32.to_be_bytes());
        assert_eq!(image_size(&png), Some((1170, 2532)));
        let jpeg = [
            0xFF, 0xD8, 0xFF, 0xE0, 0, 4, 0, 0, 0xFF, 0xC0, 0, 11, 8, 0x09, 0xE4, 0x04, 0x92,
        ];
        assert_eq!(image_size(&jpeg), Some((1170, 2532)));
        assert_eq!(image_size(b"GIF89a"), None);
        assert_eq!(image_size(&jpeg[..10]), None);
    }
}
