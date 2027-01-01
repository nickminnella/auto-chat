//! The connection to one iPhone, by cable or over the network, and what can be asked of it.

use std::collections::HashSet;
use std::fmt::Display;
use std::future::Future;
use std::io::Write;
use std::net::IpAddr;
use std::os::unix::fs::OpenOptionsExt;
use std::time::{Duration, Instant};

use idevice::core_device::{
    AppListEntry, AppServiceClient, ButtonState, CoreDeviceServiceClient, ImageFormat, IndigoHidClient,
    PasteboardServiceClient, ScreenCaptureServiceClient, UniversalHidServiceClient, GENERAL_PASTEBOARD,
    TOUCHSCREEN_STATE_CONTACT, TOUCHSCREEN_STATE_RELEASE,
};
use idevice::core_device_proxy::CoreDeviceProxy;
use idevice::dvt::remote_server::RemoteServerClient;
use idevice::dvt::screenshot::ScreenshotClient;
use idevice::provider::{RsdProvider, UsbmuxdProvider};
use idevice::remote_pairing::{
    connect_tls_psk_tunnel_native, RemotePairingClient, RemotePairingLockdownService, RpPairingFile, RpPairingSocket,
};
use idevice::tcp::adapter::Adapter;
use idevice::services::lockdown::LockdownClient;
use idevice::usbmuxd::{Connection, UsbmuxdAddr, UsbmuxdDevice};
use idevice::xpc::XPCObject;
use idevice::{rsd::RsdHandshake, tcp::handle::AdapterHandle, IdeviceError, IdeviceService, ReadWrite, RsdService};
use serde_json::{json, Map, Value};
use tokio::net::TcpStream;
use tokio::sync::{mpsc, oneshot};
use tokio::task::JoinHandle;
use tokio::time::{sleep, sleep_until, timeout};

use crate::front::{front, Front};
use crate::request::{frames, image_size, Command, Point};
use crate::stream::Stream;

const APP_SERVICE: &str = "com.apple.coredevice.appservice";
/// Services nothing works without.
const NEEDED: [&str; 4] = [
    "com.apple.coredevice.displayservice",
    "com.apple.coredevice.hid.universalhidservice",
    "com.apple.coredevice.hid.indigo",
    APP_SERVICE,
];
/// Consumer page, Menu: the Home button.
const HOME_BUTTON: (u64, u64) = (0x0C, 0x40);
const KEY_PAUSE: Duration = Duration::from_millis(20);
/// How long after an input before it shows in what is in front.
const SWITCH_LAG: Duration = Duration::from_millis(700);
/// Going to the Home Screen shows later: the app that was left keeps its mark
/// for up to 1.25 s.
const HOME_LAG: Duration = Duration::from_millis(1800);
/// How long a switch between apps may leave both of them on screen.
const SWITCHING: Duration = Duration::from_secs(3);
/// auto-chat gives up on a reply after 30 s, so every request answers sooner.
const REPLY_WITHIN: Duration = Duration::from_secs(24);

pub fn fail<E: Display>(step: &'static str) -> impl FnOnce(E) -> String {
    move |e| format!("{step}: {e}")
}

/// Runs a device call with a time limit.
pub async fn within<T, E: Display>(
    seconds: u64,
    step: &str,
    call: impl Future<Output = Result<T, E>>,
) -> Result<T, String> {
    match timeout(Duration::from_secs(seconds), call).await {
        Ok(result) => result.map_err(|e| format!("{step}: {e}")),
        Err(_) => Err(format!("{step}: the iPhone did not answer within {seconds} s")),
    }
}

/// macOS's usbmuxd, or the one `USBMUXD_SOCKET_ADDRESS` names.
fn usbmuxd() -> UsbmuxdAddr {
    UsbmuxdAddr::from_env_var().unwrap_or_default()
}

/// Every device usbmuxd knows about.
pub async fn devices() -> Result<Vec<UsbmuxdDevice>, IdeviceError> {
    usbmuxd().connect(0).await?.get_devices().await
}

/// The USB connection to `udid`.
pub async fn provider(udid: &str) -> Result<UsbmuxdProvider, String> {
    let device = devices()
        .await
        .map_err(fail("could not ask usbmuxd for devices"))?
        .into_iter()
        .find(|d| d.udid == udid && matches!(d.connection_type, Connection::Usb))
        .ok_or("no iPhone with this identifier is on USB: plug it in, unlock it and tap Trust")?;
    Ok(device.to_provider(usbmuxd(), "auto-chat"))
}

/// The name this Mac pairs under for use without the cable.
const PAIRING_NAME: &str = "auto-chat";
/// Where an iPhone listens for a computer it has paired with, on any network it is on.
const PAIRING_PORT: u16 = 49152;

/// The control connection of a tunnel made without the cable; the tunnel lasts as long.
pub type Control = RemotePairingClient<RpPairingSocket<TcpStream>>;

pub struct Tunnel {
    pub adapter: AdapterHandle,
    pub rsd_port: u16,
    pub control: Option<Control>,
}

/// Over the cable when it is plugged in. Without it, to `PHONE_ADDRESS` (its Tailscale or
/// Wi-Fi address), proven by the pairing that `pair` saved in `PHONE_PAIRING`.
pub async fn tunnel(udid: &str) -> Result<Tunnel, String> {
    let cabled = devices()
        .await
        .map_err(fail("could not ask usbmuxd for devices"))?
        .iter()
        .any(|d| d.udid == udid && matches!(d.connection_type, Connection::Usb));
    if !cabled {
        return wireless().await;
    }
    let provider = provider(udid).await?;
    let proxy = CoreDeviceProxy::connect(&provider)
        .await
        .map_err(fail("could not open a tunnel to the iPhone; unlock it and tap Trust"))?;
    let rsd_port = proxy.tunnel_info().server_rsd_port;
    let adapter = proxy
        .create_software_tunnel()
        .map_err(fail("tunnel"))?
        .to_async_handle();
    Ok(Tunnel { adapter, rsd_port, control: None })
}

async fn wireless() -> Result<Tunnel, String> {
    let address: IpAddr = std::env::var("PHONE_ADDRESS")
        .ok()
        .and_then(|a| a.parse().ok())
        .ok_or("the iPhone is not on USB and PHONE_ADDRESS does not give its address")?;
    let path = std::env::var("PHONE_PAIRING").map_err(|_| "the iPhone is not on USB and there is no pairing file")?;
    let mut pairing = RpPairingFile::read_from_file(&path)
        .await
        .map_err(fail("no pairing for use without the cable: plug it in and run sh scripts/simulator.sh pair"))?;
    let socket = within(10, "could not reach the iPhone", TcpStream::connect((address, PAIRING_PORT))).await?;
    let mut control = RemotePairingClient::new(RpPairingSocket::new(socket), PAIRING_NAME);
    within(10, "remote pairing", control.attempt_pair_verify()).await?;
    // Never pairs from here: that is done once, over the cable.
    within(10, "the iPhone did not accept this Mac's pairing", control.validate_pairing(&mut pairing)).await?;
    let port = within(10, "remote pairing", control.create_tcp_listener()).await?;
    let stream = within(10, "tunnel", TcpStream::connect((address, port))).await?;
    let tunnel = within(15, "tunnel", connect_tls_psk_tunnel_native(stream, control.encryption_key())).await?;
    let ours: IpAddr = tunnel.info.client_address.parse().map_err(fail("tunnel"))?;
    let theirs: IpAddr = tunnel.info.server_address.parse().map_err(fail("tunnel"))?;
    let (mtu, rsd_port) = (usize::from(tunnel.info.mtu), tunnel.info.server_rsd_port);
    let mut adapter = Adapter::new(Box::new(tunnel.into_inner()), ours, theirs);
    adapter.set_mss(mtu.min(8192).saturating_sub(60));
    Ok(Tunnel { adapter: adapter.to_async_handle(), rsd_port, control: Some(control) })
}

/// Over the cable, once: makes a key of this Mac's own, has the iPhone trust it and saves
/// it to `path`, readable by its owner only.
pub async fn pair(udid: &str, path: &str) -> Result<(), String> {
    let provider = provider(udid).await?;
    let service = within(10, "pairing service", RemotePairingLockdownService::connect(&provider)).await?;
    let mut client = service.into_client(PAIRING_NAME).map_err(fail("pairing service"))?;
    let mut pairing = RpPairingFile::generate(PAIRING_NAME);
    // The phone may ask its owner to allow it.
    within(60, "pairing (unlock the iPhone and allow it)", client.connect(&mut pairing, || async { "000000".to_string() }))
        .await?;
    let mut file = std::fs::OpenOptions::new()
        .write(true)
        .create(true)
        .truncate(true)
        .mode(0o600)
        .open(path)
        .map_err(fail("could not save the pairing"))?;
    file.write_all(&pairing.to_bytes()).map_err(fail("could not save the pairing"))
}

/// Why a request failed, and whether a new connection could help.
enum Failure {
    /// The connection is broken or silent.
    Link(String),
    /// The phone or this Mac said no.
    Refused(String),
}

fn device(step: &'static str) -> impl FnOnce(IdeviceError) -> Failure {
    move |e| match e {
        IdeviceError::Socket(_) => Failure::Link(format!("{step}: {e}")),
        _ => Failure::Refused(format!("{step}: {e}")),
    }
}

type Hid = UniversalHidServiceClient<Box<dyn ReadWrite>>;
type Buttons = IndigoHidClient<Box<dyn ReadWrite>>;

/// What is being held down, so that it can always be let go.
#[derive(Default)]
struct Held {
    touch: Option<(u16, u16)>,
    keys: Vec<u8>,
}

struct Session {
    /// Held so that a tunnel made without the cable stays up.
    _control: Option<Control>,
    adapter: AdapterHandle,
    rsd: RsdHandshake,
    ios: String,
    scale: Option<f64>,
    stream: Option<Stream>,
    hid: Option<Hid>,
    buttons: Option<Buttons>,
    /// Bundle ids of the apps a person can open.
    installed: HashSet<String>,
    processes: Option<ProcessList>,
}

impl Session {
    async fn open(udid: &str) -> Result<Self, String> {
        let Tunnel { mut adapter, rsd_port, control } = tunnel(udid).await?;
        let socket = adapter
            .connect_to_service_port(rsd_port)
            .await
            .map_err(fail("service list"))?;
        let mut rsd = RsdHandshake::new(socket).await.map_err(fail("service list"))?;

        let mut ios = rsd
            .properties
            .get("OSVersion")
            .and_then(|v| v.as_string())
            .map(str::to_string);
        let mut scale = None;
        match within(5, "lockdown", LockdownClient::connect_rsd(&mut adapter, &mut rsd)).await {
            Ok(mut lockdown) => {
                if let Ok(value) = within(
                    3,
                    "screen scale",
                    lockdown.get_value(Some("ScreenScaleFactor"), Some("com.apple.mobile.iTunes")),
                )
                .await
                {
                    scale = value
                        .as_real()
                        .or_else(|| value.as_unsigned_integer().map(|n| n as f64));
                }
                if ios.is_none() {
                    let version = within(3, "version", lockdown.get_value(Some("ProductVersion"), None)).await;
                    ios = version.ok().and_then(|v| v.into_string());
                }
            }
            Err(why) => eprintln!("{why}"),
        }
        let ios = ios.unwrap_or_else(|| "unknown".into());

        if let Some(missing) = NEEDED.iter().find(|name| !rsd.services.contains_key(**name)) {
            return Err(format!(
                "the iPhone (iOS {ios}) does not offer {missing}: turn on Developer Mode, mount the developer image \
                 (phone mount), and use iOS 27 or later"
            ));
        }
        let stream = Stream::start(&mut adapter, &mut rsd)
            .await
            .map_err(|why| format!("could not start the screen stream that touch needs; unlock the iPhone ({why})"))?;
        let hid = within(8, "touch service", Hid::connect_rsd(&mut adapter, &mut rsd)).await?;
        let buttons = within(8, "button service", Buttons::connect_rsd(&mut adapter, &mut rsd)).await?;
        let mut session = Self {
            _control: control,
            adapter,
            rsd,
            ios,
            scale,
            stream: Some(stream),
            hid: Some(hid),
            buttons: Some(buttons),
            installed: HashSet::new(),
            processes: None,
        };
        // Only used to tell an app from a system sheet drawn over it.
        match timeout(Duration::from_secs(5), session.app_list()).await {
            Ok(Ok(apps)) => session.installed = apps.into_iter().map(|app| app.bundle_identifier).collect(),
            _ => eprintln!("could not list the installed apps"),
        }
        Ok(session)
    }

    fn dead(&self) -> bool {
        self.stream.as_ref().is_none_or(Stream::dead)
    }

    /// Replaces a stream that has expired or gone quiet.
    async fn refresh_stream(&mut self) -> Result<(), String> {
        if !self.stream.as_ref().is_none_or(Stream::stale) {
            return Ok(());
        }
        if let Some(old) = self.stream.take() {
            old.stop().await;
        }
        let started = timeout(Duration::from_secs(20), Stream::start(&mut self.adapter, &mut self.rsd)).await;
        self.stream = Some(started.map_err(|_| "the screen stream did not restart".to_string())??);
        Ok(())
    }

    /// Makes sure the touch service answers, reconnecting to it once. Nothing is
    /// sent to the screen, so this is safe to do before any input.
    async fn ready_for_input(&mut self) -> Result<(), String> {
        self.refresh_stream().await?;
        if let Some(hid) = &mut self.hid {
            if within(3, "touch service", hid.list_connected_services()).await.is_ok() {
                return Ok(());
            }
        }
        self.hid = None;
        self.buttons = None;
        self.hid = Some(within(5, "touch service", Hid::connect_rsd(&mut self.adapter, &mut self.rsd)).await?);
        self.buttons = Some(
            within(
                5,
                "button service",
                Buttons::connect_rsd(&mut self.adapter, &mut self.rsd),
            )
            .await?,
        );
        Ok(())
    }

    /// A fresh connection to a service, so no request inherits a broken one.
    async fn service<T: RsdService>(&mut self, step: &'static str) -> Result<T, Failure> {
        T::connect_rsd(&mut self.adapter, &mut self.rsd)
            .await
            .map_err(device(step))
    }

    async fn app_list(&mut self) -> Result<Vec<AppListEntry>, Failure> {
        let mut apps = self
            .service::<AppServiceClient<Box<dyn ReadWrite>>>("app service")
            .await?;
        apps.list_apps(false, true, false, false, true)
            .await
            .map_err(device("list apps"))
    }

    async fn processes(&mut self) -> Result<Vec<plist::Value>, Failure> {
        if self.processes.as_ref().is_none_or(|list| list.task.is_finished()) {
            let server = self
                .service::<RemoteServerClient<Box<dyn ReadWrite>>>("instruments")
                .await?;
            self.processes = Some(ProcessList::start(server));
        }
        let ended = || Failure::Link("process list: the connection ended".into());
        let (answer, answered) = oneshot::channel();
        let list = self.processes.as_ref().ok_or_else(ended)?;
        list.ask.send(answer).await.map_err(|_| ended())?;
        answered.await.map_err(|_| ended())?
    }

    /// The app in front, or null if that can't be told.
    async fn front(&mut self) -> Result<Map<String, Value>, Failure> {
        let deadline = Instant::now() + SWITCHING;
        let bundle = loop {
            match front(&self.processes().await?, &self.installed) {
                Front::App(bundle) => break Some(bundle),
                Front::Switching if Instant::now() < deadline => sleep(Duration::from_millis(200)).await,
                Front::Switching | Front::Unknown => break None,
            }
        };
        Ok(object(json!({ "bundle": bundle })))
    }

    async fn screenshot(&mut self, path: &str) -> Result<Map<String, Value>, Failure> {
        let jpeg = path.to_ascii_lowercase().ends_with(".jpg") || path.to_ascii_lowercase().ends_with(".jpeg");
        let format = if jpeg { ImageFormat::Jpeg } else { ImageFormat::Png };
        let captured = match self
            .service::<ScreenCaptureServiceClient<Box<dyn ReadWrite>>>("screen capture")
            .await
        {
            Ok(mut capture) => capture
                .take_screenshot(None, format)
                .await
                .map_err(device("screenshot")),
            Err(why) => Err(why),
        };
        let image = match captured {
            Ok(image) => image,
            // Instruments can take one too (always PNG).
            Err(Failure::Refused(why)) => {
                eprintln!("{why}; trying Instruments");
                let mut server = self
                    .service::<RemoteServerClient<Box<dyn ReadWrite>>>("instruments")
                    .await?;
                let mut client = ScreenshotClient::new(&mut server).await.map_err(device("screenshot"))?;
                client.take_screenshot().await.map_err(device("screenshot"))?
            }
            Err(link) => return Err(link),
        };
        let (width, height) =
            image_size(&image).ok_or_else(|| Failure::Refused("the screenshot is not a PNG or JPEG".into()))?;
        std::fs::write(path, &image).map_err(|e| Failure::Refused(format!("could not write {path}: {e}")))?;
        let format = if image.starts_with(&[0xFF, 0xD8]) {
            "jpeg"
        } else {
            "png"
        };
        let mut reply = object(json!({ "width": width, "height": height, "format": format }));
        if let Some(scale) = self.scale {
            let value = if scale.fract() == 0.0 {
                json!(scale as u64)
            } else {
                json!(scale)
            };
            reply.insert("scale".into(), value);
        }
        Ok(reply)
    }

    /// Opens an app, handing it a URL if there is one.
    async fn launch(&mut self, bundle: &str, url: Option<&str>) -> Result<(), Failure> {
        let port = self.rsd.services.get(APP_SERVICE).map(|service| service.port);
        let port = port.ok_or_else(|| Failure::Refused("the app service is missing".into()))?;
        let socket = self
            .adapter
            .connect_to_service_port(port)
            .await
            .map_err(device("app service"))?;
        let mut service = CoreDeviceServiceClient::new(socket)
            .await
            .map_err(device("app service"))?;
        let input: XPCObject = launch_input(bundle, url).into();
        service
            .invoke("com.apple.coredevice.feature.launchapplication", input.to_dictionary())
            .await
            .map_err(|e| {
                let why: String = e.to_string().chars().take(300).collect();
                let message = format!("could not open {bundle}; is it installed and the iPhone unlocked? ({why})");
                match e {
                    IdeviceError::Socket(_) => Failure::Link(message),
                    _ => Failure::Refused(message),
                }
            })?;
        Ok(())
    }

    /// The requests that are harmless to repeat on a new connection.
    async fn ask(&mut self, command: &Command) -> Result<Map<String, Value>, Failure> {
        match command {
            Command::Screenshot { path } => return self.screenshot(path).await,
            Command::Front => return self.front().await,
            Command::Apps => {
                let apps = self.app_list().await?;
                self.installed = apps.iter().map(|app| app.bundle_identifier.clone()).collect();
                let mut names = Map::new();
                for app in apps {
                    names.entry(app.name).or_insert_with(|| app.bundle_identifier.into());
                }
                return Ok(object(json!({ "apps": names })));
            }
            Command::Launch { bundle } => self.launch(bundle, None).await?,
            Command::OpenUrl { url, bundle } => self.launch(bundle, Some(url)).await?,
            Command::Clipboard { text } => {
                let mut board = self
                    .service::<PasteboardServiceClient<Box<dyn ReadWrite>>>("pasteboard")
                    .await?;
                board
                    .set_text(text, GENERAL_PASTEBOARD)
                    .await
                    .map_err(device("pasteboard"))?;
            }
            Command::Touch { .. } | Command::Key { .. } | Command::Home => {
                return Err(Failure::Refused("not a repeatable request".into()))
            }
        }
        Ok(Map::new())
    }

    /// Touches and key presses: sent once, never repeated.
    async fn input(&mut self, command: &Command, held: &mut Held) -> Result<(), String> {
        let hid = self.hid.as_mut().ok_or("the touch service is not connected")?;
        let buttons = self.buttons.as_mut().ok_or("the button service is not connected")?;
        match command {
            Command::Touch { points } => touch(hid, points, held).await.map_err(fail("touch")),
            Command::Key { usage, modifiers } => key(buttons, *usage, modifiers, held).await.map_err(fail("key")),
            Command::Home => home(buttons).await.map_err(fail("home")),
            _ => Err("not an input".into()),
        }
    }

    /// Lets go of anything still held.
    /// What can't be released stays in `held`, for the next connection to release.
    async fn release(&mut self, held: &mut Held) {
        let let_go = async {
            if let (Some((x, y)), Some(hid)) = (held.touch, self.hid.as_mut()) {
                if hid
                    .send_touchscreen(TOUCHSCREEN_STATE_RELEASE, x, y, None)
                    .await
                    .is_ok()
                {
                    held.touch = None;
                }
            }
            if let Some(buttons) = self.buttons.as_mut() {
                while let Some(&usage) = held.keys.last() {
                    if buttons.send_keyboard(usage.into(), ButtonState::Up).await.is_err() {
                        break;
                    }
                    held.keys.pop();
                }
            }
        };
        let _ = timeout(Duration::from_secs(2), let_go).await;
    }
}

async fn touch(hid: &mut Hid, points: &[Point], held: &mut Held) -> Result<(), IdeviceError> {
    let (contacts, release) = frames(points);
    let start = tokio::time::Instant::now();
    let mut last = (0, 0);
    for contact in contacts {
        sleep_until(start + Duration::from_millis(contact.ms)).await;
        last = (contact.x, contact.y);
        held.touch = Some(last);
        hid.send_touchscreen(TOUCHSCREEN_STATE_CONTACT, contact.x, contact.y, None)
            .await?;
    }
    sleep_until(start + Duration::from_millis(release)).await;
    hid.send_touchscreen(TOUCHSCREEN_STATE_RELEASE, last.0, last.1, None)
        .await?;
    held.touch = None;
    Ok(())
}

async fn key(buttons: &mut Buttons, usage: u8, modifiers: &[u8], held: &mut Held) -> Result<(), IdeviceError> {
    for &code in modifiers.iter().chain([&usage]) {
        held.keys.push(code);
        buttons.send_keyboard(code.into(), ButtonState::Down).await?;
        sleep(KEY_PAUSE).await;
    }
    while let Some(&code) = held.keys.last() {
        buttons.send_keyboard(code.into(), ButtonState::Up).await?;
        held.keys.pop();
        sleep(KEY_PAUSE).await;
    }
    Ok(())
}

async fn home(buttons: &mut Buttons) -> Result<(), IdeviceError> {
    let (page, usage) = HOME_BUTTON;
    buttons.send_button(page, usage, ButtonState::Down).await?;
    sleep(Duration::from_millis(60)).await;
    buttons.send_button(page, usage, ButtonState::Up).await
}

/// The launch request Xcode's tools send, plus the URL when there is one.
fn launch_input(bundle: &str, url: Option<&str>) -> plist::Value {
    fn dictionary<const N: usize>(entries: [(&str, plist::Value); N]) -> plist::Value {
        plist::Value::Dictionary(
            entries
                .into_iter()
                .map(|(key, value)| (key.to_string(), value))
                .collect(),
        )
    }
    let empty = || dictionary([]);
    let mut platform = Vec::new();
    // Writing an empty dictionary into memory cannot fail.
    let _ = empty().to_writer_xml(&mut platform);
    let mut options = dictionary([
        ("arguments", plist::Value::Array(Vec::new())),
        ("environmentVariables", empty()),
        ("standardIOUsesPseudoterminals", true.into()),
        ("startStopped", false.into()),
        ("terminateExisting", false.into()),
        ("user", dictionary([("active", true.into())])),
        ("platformSpecificOptions", plist::Value::Data(platform)),
    ]);
    if let (Some(url), Some(options)) = (url, options.as_dictionary_mut()) {
        // A Swift URL travels as {"relative": "..."}.
        options.insert("payloadURL".into(), dictionary([("relative", url.into())]));
    }
    dictionary([
        (
            "applicationSpecifier",
            dictionary([("bundleIdentifier", dictionary([("_0", bundle.into())]))]),
        ),
        ("options", options),
        ("standardIOIdentifiers", empty()),
    ])
}

type Answer = oneshot::Sender<Result<Vec<plist::Value>, Failure>>;

/// One Instruments connection, kept for asking what is running. It lives in a
/// task because a channel borrows the connection it is part of.
struct ProcessList {
    ask: mpsc::Sender<Answer>,
    task: JoinHandle<()>,
}

impl Drop for ProcessList {
    fn drop(&mut self) {
        self.task.abort();
    }
}

impl ProcessList {
    fn start(mut server: RemoteServerClient<Box<dyn ReadWrite>>) -> Self {
        let (ask, mut asked) = mpsc::channel::<Answer>(1);
        let task = tokio::spawn(async move {
            let mut channel = match server
                .make_channel("com.apple.instruments.server.services.deviceinfo")
                .await
            {
                Ok(channel) => channel,
                Err(why) => return eprintln!("process list: {why}"),
            };
            while let Some(answer) = asked.recv().await {
                let listed = match channel.call_method(Some("runningProcesses"), None, true).await {
                    Ok(()) => channel.read_message().await,
                    Err(why) => Err(why),
                };
                let listed = listed.map_err(device("process list")).and_then(|reply| {
                    let list = reply.data.and_then(plist::Value::into_array);
                    list.ok_or_else(|| Failure::Link("process list: empty reply".into()))
                });
                let failed = listed.is_err();
                // The caller may have given up.
                let _ = answer.send(listed);
                if failed {
                    break;
                }
            }
        });
        Self { ask, task }
    }
}

fn object(value: Value) -> Map<String, Value> {
    match value {
        Value::Object(map) => map,
        _ => Map::new(),
    }
}

pub struct Phone {
    udid: String,
    session: Option<Session>,
    held: Held,
    /// When what is in front is worth reading after the last input.
    settled: Option<Instant>,
}

impl Phone {
    pub fn new(udid: &str) -> Self {
        Self {
            udid: udid.to_string(),
            session: None,
            held: Held::default(),
            settled: None,
        }
    }

    /// The live session, connecting (once) if there is none or it has died.
    /// Returns the phone's iOS version with it.
    async fn session(&mut self) -> Result<&mut Session, String> {
        if self.session.as_ref().is_some_and(Session::dead) {
            eprintln!("the connection to the iPhone was lost; reconnecting");
            self.disconnect().await;
        }
        if self.session.is_none() {
            let mut opened = timeout(Duration::from_secs(60), Session::open(&self.udid))
                .await
                .map_err(|_| "connecting to the iPhone timed out; unlock it and check its cable or Tailscale".to_string())??;
            // Anything the last connection left held down.
            opened.release(&mut self.held).await;
            self.session = Some(opened);
        }
        self.session.as_mut().ok_or_else(|| "not connected".into())
    }

    pub async fn connect(&mut self) -> Result<String, String> {
        Ok(self.session().await?.ios.clone())
    }

    /// Lets go of anything held, stops the stream and drops the connection.
    pub async fn disconnect(&mut self) {
        let Some(mut session) = self.session.take() else { return };
        let dead = session.dead();
        session.release(&mut self.held).await;
        if let Some(stream) = session.stream.take().filter(|_| !dead) {
            stream.stop().await;
        }
    }

    pub async fn run(&mut self, command: Command) -> Result<Map<String, Value>, String> {
        let limit = match &command {
            Command::Touch { points } => {
                REPLY_WITHIN + Duration::from_millis(points.last().map_or(0, |point| point.ms))
            }
            _ => REPLY_WITHIN,
        };
        let answer = timeout(limit, async {
            match command {
                Command::Touch { .. } | Command::Key { .. } | Command::Home => self.send(command).await,
                _ => self.repeatable(command).await,
            }
        })
        .await;
        match answer {
            Ok(answer) => answer,
            Err(_) => {
                self.disconnect().await;
                Err("the iPhone did not answer in time".into())
            }
        }
    }

    async fn repeatable(&mut self, command: Command) -> Result<Map<String, Value>, String> {
        if command == Command::Front {
            if let Some(wait) = self.settled.and_then(|at| at.checked_duration_since(Instant::now())) {
                sleep(wait).await;
            }
        }
        let limit = match command {
            Command::Apps | Command::Launch { .. } | Command::OpenUrl { .. } => 20,
            Command::Front => 10,
            _ => 15,
        };
        let opens = matches!(command, Command::Launch { .. } | Command::OpenUrl { .. });
        let mut why = String::new();
        for _ in 0..2 {
            let session = self.session().await?;
            let outcome = timeout(Duration::from_secs(limit), session.ask(&command)).await;
            let dead = session.dead();
            why = match outcome {
                Ok(Ok(reply)) => {
                    if opens {
                        self.settled = Some(Instant::now() + SWITCH_LAG);
                    }
                    return Ok(reply);
                }
                Ok(Err(Failure::Refused(why))) if !dead => return Err(why),
                Ok(Err(Failure::Refused(why) | Failure::Link(why))) => why,
                Err(_) => format!("the iPhone did not answer within {limit} s"),
            };
            eprintln!("{why}; reconnecting");
            self.disconnect().await;
        }
        Err(format!("{why} (tried again on a new connection)"))
    }

    async fn send(&mut self, command: Command) -> Result<Map<String, Value>, String> {
        // Check the connection first, while trying again is still harmless.
        let checked = match timeout(Duration::from_secs(30), self.session().await?.ready_for_input()).await {
            Ok(checked) => checked,
            Err(_) => Err("the touch service did not answer".into()),
        };
        if let Err(why) = checked {
            eprintln!("{why}; reconnecting");
            self.disconnect().await;
            let session = self.session().await?;
            within(30, "touch service", session.ready_for_input()).await?;
        }
        let limit = match &command {
            Command::Touch { points } => points.last().map_or(0, |point| point.ms / 1000) + 10,
            _ => 10,
        };
        let session = self.session.as_mut().ok_or("not connected")?;
        let outcome = within(limit, "input", session.input(&command, &mut self.held)).await;
        let lag = if command.may_go_home() { HOME_LAG } else { SWITCH_LAG };
        self.settled = Some(Instant::now() + lag);
        if let Err(why) = outcome {
            self.disconnect().await;
            return Err(format!(
                "{why}; it may or may not have reached the iPhone, so look at the screen before retrying"
            ));
        }
        Ok(Map::new())
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_launch_carries_the_url_only_when_there_is_one() {
        let options = |url| {
            let input = launch_input("a.b", url);
            input.as_dictionary().unwrap()["options"]
                .as_dictionary()
                .unwrap()
                .clone()
        };
        assert!(!options(None).contains_key("payloadURL"));
        let url = options(Some("https://example.com"));
        let relative = url["payloadURL"].as_dictionary().unwrap()["relative"].as_string();
        assert_eq!(relative, Some("https://example.com"));
        let input: XPCObject = launch_input("a.b", None).into();
        assert!(input.to_dictionary().is_some());
    }
}
