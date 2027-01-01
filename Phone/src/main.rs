//! `phone`: operates an iPhone on USB through CoreDevice, for auto-chat.
//!
//!   phone list
//!   phone mount <udid> <ddiRestoreDir>
//!   phone serve <udid>      JSON requests on stdin, one reply line each on stdout

mod device;
mod front;
mod mount;
mod request;
mod stream;

use std::io::{BufRead, Write};
use std::path::Path;
use std::process::ExitCode;
use std::time::Duration;

use idevice::usbmuxd::Connection;
use serde_json::{json, Value};
use tokio::signal::unix::{signal, SignalKind};

const USAGE: &str = "usage: phone list | phone mount <udid> <ddiRestoreDir> | phone serve <udid>";

fn main() -> ExitCode {
    // Apple's signing request, when mounting, needs a deep stack.
    const STACK: usize = 8 * 1024 * 1024;
    let args: Vec<String> = std::env::args().skip(1).collect();
    let thread = std::thread::Builder::new().stack_size(STACK).spawn(move || {
        let runtime = tokio::runtime::Builder::new_multi_thread()
            .worker_threads(2)
            .thread_stack_size(STACK)
            .enable_all()
            .build();
        match runtime {
            Ok(runtime) => {
                let code = runtime.block_on(run(&args));
                runtime.shutdown_timeout(Duration::from_secs(1));
                code
            }
            Err(e) => {
                eprintln!("could not start: {e}");
                ExitCode::FAILURE
            }
        }
    });
    thread
        .ok()
        .and_then(|thread| thread.join().ok())
        .unwrap_or(ExitCode::FAILURE)
}

async fn run(args: &[String]) -> ExitCode {
    match args.iter().map(String::as_str).collect::<Vec<_>>()[..] {
        ["list"] => list().await,
        ["mount", udid, ddi] => {
            let mounting = mount::mount(udid, Path::new(ddi));
            let outcome = tokio::time::timeout(Duration::from_secs(180), mounting)
                .await
                .unwrap_or_else(|_| Err("mounting timed out; the first mount needs the internet".into()));
            match outcome {
                Ok(result) => finish(json!({ "ok": true, "result": result }), true),
                Err(why) => finish(json!({ "ok": false, "error": why }), false),
            }
        }
        ["serve", udid] => serve(udid).await,
        ["pair", udid, file] => match device::pair(udid, file).await {
            Ok(()) => finish(json!({ "ok": true }), true),
            Err(why) => finish(json!({ "ok": false, "error": why }), false),
        },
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

fn finish(line: Value, ok: bool) -> ExitCode {
    say(&line);
    if ok {
        ExitCode::SUCCESS
    } else {
        ExitCode::FAILURE
    }
}

async fn list() -> ExitCode {
    match device::within(10, "could not ask usbmuxd for devices", device::devices()).await {
        Ok(devices) => {
            let usb: Vec<Value> = devices
                .iter()
                .filter(|d| matches!(d.connection_type, Connection::Usb))
                .map(|d| json!({ "udid": d.udid, "connection": "usb" }))
                .collect();
            finish(json!({ "devices": usb }), true)
        }
        Err(why) => finish(json!({ "devices": [], "error": why }), false),
    }
}

async fn serve(udid: &str) -> ExitCode {
    let (Ok(mut terminate), Ok(mut interrupt)) = (signal(SignalKind::terminate()), signal(SignalKind::interrupt()))
    else {
        return finish(json!({ "ready": false, "error": "could not watch for signals" }), false);
    };
    // A thread, so that a read still waiting for input can't delay exit.
    let (sender, mut lines) = tokio::sync::mpsc::unbounded_channel();
    std::thread::spawn(move || {
        for line in std::io::stdin().lock().lines() {
            let Ok(line) = line else { break };
            if sender.send(line).is_err() {
                break;
            }
        }
    });

    let mut phone = device::Phone::new(udid);
    let connected = tokio::select! {
        connected = phone.connect() => connected,
        _ = terminate.recv() => return ExitCode::FAILURE,
        _ = interrupt.recv() => return ExitCode::FAILURE,
    };
    match connected {
        Ok(ios) => say(&json!({ "ready": true, "ios": ios })),
        Err(why) => return finish(json!({ "ready": false, "error": why }), false),
    };

    let work = async {
        while let Some(line) = lines.recv().await {
            if line.trim().is_empty() {
                continue;
            }
            let (id, command) = request::parse(&line);
            let outcome = match command {
                Ok(command) => phone.run(command).await,
                Err(why) => Err(why),
            };
            if !say(&reply(id, outcome)) {
                break;
            }
        }
    };
    tokio::select! {
        () = work => {}
        _ = terminate.recv() => {}
        _ = interrupt.recv() => {}
    }
    phone.disconnect().await;
    ExitCode::SUCCESS
}

fn reply(id: Value, outcome: Result<serde_json::Map<String, Value>, String>) -> Value {
    let mut line = serde_json::Map::new();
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
