//! `sim serve <udid>`: lets a Mac program see and touch a booted iOS simulator,
//! one JSON object per line on stdin and stdout. The private interfaces used here
//! were found by inspecting Apple's own frameworks on this Mac (Objective-C
//! runtime introspection, nm, otool and lldb disassembly).

mod ax;
mod hid;
mod picture;
mod request;
mod screen;
mod sim;
mod stroke;
mod sys;

use std::io::{BufRead, Write};
use std::panic::{catch_unwind, AssertUnwindSafe};
use std::process::ExitCode;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::mpsc::RecvTimeoutError;
use std::time::{Duration, Instant};

use serde_json::{json, Map, Value};

use request::Command;

const USAGE: &str = "usage: sim serve <udid>";
/// iOS acts on a press of the Home button late. A press made on the Home Screen
/// closes whatever is opened sooner than this after it, so that waits.
const HOME_TAKES: Duration = Duration::from_millis(600);
/// The app that is the Home Screen.
const HOME_APP: &str = "com.apple.springboard";
/// If opening it has not brought it forward by now, the button is pressed.
const QUICK_HOME: Duration = Duration::from_millis(1_500);
/// The longest Home and launch wait to see their app come to the front.
const HOME_SETTLE: Duration = Duration::from_millis(2_500);
const LAUNCH_SETTLE: Duration = Duration::from_secs(4);

/// Set by SIGINT or SIGTERM. Long gestures watch it so they can let go.
static STOP: AtomicBool = AtomicBool::new(false);

extern "C" fn stop(_signal: libc::c_int) {
    STOP.store(true, Ordering::SeqCst);
}

pub fn stopping() -> bool {
    STOP.load(Ordering::SeqCst)
}

fn main() -> ExitCode {
    let args: Vec<String> = std::env::args().skip(1).collect();
    match args.iter().map(String::as_str).collect::<Vec<_>>()[..] {
        ["serve", udid] => serve(udid),
        _ => {
            eprintln!("{USAGE}");
            ExitCode::from(2)
        }
    }
}

/// Writes one line of the protocol. False if nobody is reading any more.
fn say(line: &Value) -> bool {
    let mut out = std::io::stdout().lock();
    writeln!(out, "{line}").and_then(|()| out.flush()).is_ok()
}

struct Server {
    device: sim::Simulator,
    // Either can be missing on another Xcode; the commands that need it say why.
    hid: Result<hid::Hid, String>,
    ax: Result<ax::Accessibility, String>,
    // Without it, touches wait a fixed time.
    screen: Option<screen::Screen>,
    history: screen::History,
    /// When the Home button was last pressed.
    pressed: Option<Instant>,
}

impl Server {
    fn new(udid: &str) -> Result<Self, String> {
        let developer = std::env::var("DEVELOPER_DIR")
            .ok()
            .filter(|dir| !dir.is_empty())
            .ok_or("DEVELOPER_DIR is not set")?;
        if !std::path::Path::new(&developer).is_dir() {
            return Err(format!("DEVELOPER_DIR is not a directory: {developer}"));
        }
        let device = sim::Simulator::find(udid, &developer)?;
        let hid = hid::Hid::new(&device, &developer);
        let ax = ax::Accessibility::new(&device);
        let screen = screen::Screen::find(&device.device).ok();
        Ok(Server {
            device,
            hid,
            ax,
            screen,
            history: screen::History::default(),
            pressed: None,
        })
    }

    fn hid(&mut self) -> Result<&mut hid::Hid, String> {
        self.hid.as_mut().map_err(|why| why.clone())
    }

    fn ax(&mut self) -> Result<&mut ax::Accessibility, String> {
        self.ax.as_mut().map_err(|why| why.clone())
    }

    fn run(&mut self, command: Command) -> Result<Map<String, Value>, String> {
        let mut reply = Map::new();
        match command {
            Command::Touch { points } => {
                self.after_home();
                screen::settle(self.screen.as_ref(), self.history, &points);
                self.history = screen::History::default();
                let touched = self.hid()?.touch(&points);
                let now = Some(Instant::now());
                self.history = screen::History {
                    lifted: now,
                    acted: now,
                };
                touched?;
            }
            Command::Key { usage, modifiers } => {
                self.after_home();
                let typed = self.hid()?.key(usage, &modifiers);
                self.done();
                typed?;
            }
            Command::Home => {
                let gone = self.go_home();
                self.done();
                gone?;
            }
            Command::Launch { bundle } => {
                self.after_home();
                let launched = self.open(&bundle);
                self.done();
                launched?;
            }
            Command::Front => {
                reply.insert("pid".into(), self.ax()?.front().into());
            }
            Command::Elements => {
                let (pid, elements) = self.ax()?.elements()?;
                reply.insert("pid".into(), pid.into());
                reply.insert("elements".into(), elements.into());
            }
            Command::Still => screen::still(self.screen.as_ref(), self.history),
            Command::Picture { path } => {
                let screen = self.screen.as_ref().ok_or("the screen can't be read")?;
                picture::write_jpeg(&screen.copy()?, &path)?;
            }
        }
        Ok(reply)
    }

    /// Notes that something other than a touch may have changed the screen.
    fn done(&mut self) {
        self.history = screen::History {
            lifted: None,
            acted: Some(Instant::now()),
        };
    }

    /// Waits until a press of the Home button can no longer close what comes next.
    fn after_home(&mut self) {
        if let Some(pressed) = self.pressed.take() {
            std::thread::sleep(HOME_TAKES.saturating_sub(pressed.elapsed()));
        }
    }

    /// Opens an app and waits for it to be in front.
    fn open(&self, bundle: &str) -> Result<(), String> {
        let launched = self.device.launch(bundle)?;
        self.await_front(LAUNCH_SETTLE, |pid| launched <= 0 || pid == launched);
        Ok(())
    }

    /// From an app, opening the Home Screen is much quicker than the button,
    /// which iOS acts on late. When SpringBoard is already in front the button
    /// is pressed as well: it turns back to the first page and closes folders.
    /// Opening it still matters then, as SpringBoard is also in front while it
    /// draws over an app (Control Center), which the button only closes.
    fn go_home(&mut self) -> Result<(), String> {
        let front = self.ax.as_ref().map_or(0, ax::Accessibility::front);
        // Spotlight is its own app, and stays over the Home Screen until the
        // button is pressed.
        let opened = front > 0 && !sim::is_spotlight(front) && self.device.launch(HOME_APP).is_ok();
        if opened && !sim::is_home_screen(front) {
            self.await_front(QUICK_HOME, sim::is_home_screen);
            if self
                .ax
                .as_ref()
                .is_ok_and(|ax| sim::is_home_screen(ax.front()))
            {
                return Ok(());
            }
        }
        self.pressed = Some(Instant::now());
        self.hid()?.home()?;
        self.await_front(HOME_SETTLE, sim::is_home_screen);
        Ok(())
    }

    /// Waits for the screen to change hands, so that `front` and `elements`
    /// asked next are about the new app. The command has worked either way.
    fn await_front(&self, limit: Duration, wanted: impl Fn(i32) -> bool) {
        if let Ok(ax) = self.ax.as_ref() {
            ax.await_front(limit, wanted);
        }
    }

    fn release(&mut self) {
        if let Ok(hid) = self.hid.as_mut() {
            hid.release();
        }
    }
}

fn serve(udid: &str) -> ExitCode {
    let handler = stop as extern "C" fn(libc::c_int) as libc::sighandler_t;
    // SAFETY: the handler only stores to an atomic, which is async-signal-safe.
    unsafe {
        libc::signal(libc::SIGINT, handler);
        libc::signal(libc::SIGTERM, handler);
        libc::signal(libc::SIGPIPE, libc::SIG_IGN);
    }

    let mut server = match guarded(|| Server::new(udid)) {
        Ok(server) => server,
        Err(why) => {
            say(&json!({ "ready": false, "error": why }));
            return ExitCode::FAILURE;
        }
    };
    let (width, height) = server.device.screen();
    if !say(&json!({ "ready": true, "width": width, "height": height })) {
        return ExitCode::FAILURE;
    }

    // A thread, so that a read still waiting for input can't delay a signal.
    let (sender, lines) = std::sync::mpsc::channel();
    std::thread::spawn(move || {
        for line in std::io::stdin().lock().split(b'\n') {
            let Ok(line) = line else { break };
            if sender
                .send(String::from_utf8_lossy(&line).into_owned())
                .is_err()
            {
                break;
            }
        }
    });

    while !stopping() {
        let line = match lines.recv_timeout(Duration::from_millis(100)) {
            Ok(line) => line,
            Err(RecvTimeoutError::Timeout) => continue,
            Err(RecvTimeoutError::Disconnected) => break,
        };
        if line.trim().is_empty() {
            continue;
        }
        let (id, command) = request::parse(&line);
        let outcome = command.and_then(|command| guarded(|| server.run(command)));
        if !say(&reply(id, outcome)) {
            break;
        }
    }
    server.release();
    ExitCode::SUCCESS
}

/// Runs one step with its own autorelease pool, turning a panic into an error.
fn guarded<T>(work: impl FnOnce() -> Result<T, String>) -> Result<T, String> {
    catch_unwind(AssertUnwindSafe(|| objc2::rc::autoreleasepool(|_| work()))).unwrap_or_else(
        |panic| {
            let why = panic
                .downcast_ref::<String>()
                .map(String::as_str)
                .or_else(|| panic.downcast_ref::<&str>().copied())
                .unwrap_or("unknown");
            Err(format!("internal error: {why}"))
        },
    )
}

fn reply(id: Value, outcome: Result<Map<String, Value>, String>) -> Value {
    let mut line = Map::new();
    line.insert("id".into(), id);
    match outcome {
        Ok(fields) => {
            line.insert("ok".into(), true.into());
            line.extend(fields);
        }
        Err(why) => {
            line.insert("ok".into(), false.into());
            line.insert("error".into(), why.into());
        }
    }
    Value::Object(line)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn replies_carry_the_id_and_the_outcome() {
        let mut fields = Map::new();
        fields.insert("pid".into(), 7.into());
        assert_eq!(
            reply(json!(1), Ok(fields)),
            json!({ "id": 1, "ok": true, "pid": 7 })
        );
        assert_eq!(
            reply(Value::Null, Err("no".into())),
            json!({ "id": null, "ok": false, "error": "no" })
        );
    }

    #[test]
    fn a_panic_becomes_an_error() {
        let outcome: Result<(), String> = guarded(|| panic!("boom"));
        assert_eq!(outcome, Err("internal error: boom".into()));
    }
}
