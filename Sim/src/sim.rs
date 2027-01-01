//! The simulator itself, through CoreSimulator.

use std::ptr;
use std::time::Duration;

use objc2::rc::Retained;
use objc2::runtime::AnyObject;
use objc2::{msg_send, sel};

use crate::sys::{self, CGSize};

const CORE_SIMULATOR: &str =
    "/Library/Developer/PrivateFrameworks/CoreSimulator.framework/CoreSimulator";

const RETRY_AFTER: Duration = Duration::from_millis(500);

pub struct Simulator {
    pub device: Retained<AnyObject>,
    /// The screen in points.
    size: (f64, f64),
}

impl Simulator {
    pub fn find(udid: &str, developer: &str) -> Result<Self, String> {
        sys::Library::open(CORE_SIMULATOR)?;
        let class = sys::class(c"SimServiceContext")?;
        let shared = sel!(sharedServiceContextForDeveloperDir:error:);
        sys::need_class(class, shared)?;
        let developer = sys::string(developer)?;
        let mut error: *mut AnyObject = ptr::null_mut();
        // SAFETY: the selectors are checked, and the types are those the runtime reports.
        let device = unsafe {
            let context: Option<Retained<AnyObject>> = msg_send![
                class,
                sharedServiceContextForDeveloperDir: &*developer,
                error: &mut error
            ];
            let context = context.ok_or_else(|| {
                format!("could not reach CoreSimulator: {}", sys::describe(error))
            })?;
            sys::need(&context, sel!(defaultDeviceSetWithError:))?;
            let set: Option<Retained<AnyObject>> =
                msg_send![&context, defaultDeviceSetWithError: &mut error];
            let set = set.ok_or_else(|| {
                format!("could not list the simulators: {}", sys::describe(error))
            })?;
            sys::need(&set, sel!(devices))?;
            let devices: Option<Retained<AnyObject>> = msg_send![&set, devices];
            let mut found = None;
            for device in sys::array(devices.as_deref()) {
                sys::need(&device, sel!(UDID))?;
                let uuid: Option<Retained<AnyObject>> = msg_send![&device, UDID];
                let Some(uuid) = uuid else { continue };
                let name: Option<Retained<AnyObject>> = msg_send![&uuid, UUIDString];
                if sys::text(name.as_deref()).eq_ignore_ascii_case(udid) {
                    found = Some(device);
                    break;
                }
            }
            found.ok_or_else(|| format!("no simulator has the identifier {udid}"))?
        };

        sys::need(&device, sel!(stateString))?;
        // SAFETY: stateString returns a string.
        let state: Option<Retained<AnyObject>> = unsafe { msg_send![&device, stateString] };
        let state = sys::text(state.as_deref());
        if state != "Booted" {
            return Err(format!("the simulator is not booted (it is {state})"));
        }
        let size = screen_of(&device)?;
        Ok(Simulator { device, size })
    }

    pub fn screen(&self) -> (f64, f64) {
        self.size
    }

    /// Opens the app, or brings it forward if it is running. Returns its pid.
    pub fn launch(&self, bundle: &str) -> Result<i32, String> {
        // The first try is refused if the app was killed from outside and Home
        // pressed since. The next is not.
        self.try_launch(bundle).or_else(|_| {
            std::thread::sleep(RETRY_AFTER);
            self.try_launch(bundle)
        })
    }

    fn try_launch(&self, bundle: &str) -> Result<i32, String> {
        let method = sel!(launchApplicationWithID:options:pid:error:);
        sys::need(&self.device, method)?;
        let name = sys::string(bundle)?;
        let mut pid: i32 = 0;
        let mut error: *mut AnyObject = ptr::null_mut();
        // SAFETY: checked above; no options, and both out-pointers are valid.
        let launched: bool = unsafe {
            msg_send![
                &self.device,
                launchApplicationWithID: &*name,
                options: None::<&AnyObject>,
                pid: &mut pid,
                error: &mut error
            ]
        };
        if launched {
            Ok(pid)
        } else {
            Err(format!(
                "could not launch {bundle}: {}",
                sys::describe(error)
            ))
        }
    }
}

/// Whether a process is the home screen. A simulator's processes are this
/// Mac's, so their paths can be asked for.
pub fn is_home_screen(pid: i32) -> bool {
    runs(pid, b"/SpringBoard")
}

/// Whether a process is the search screen, pulled down over the Home Screen.
pub fn is_spotlight(pid: i32) -> bool {
    runs(pid, b"/Spotlight.app/Spotlight")
}

/// Whether the path of a process's program ends so.
fn runs(pid: i32, end: &[u8]) -> bool {
    let mut path = [0u8; libc::PROC_PIDPATHINFO_MAXSIZE as usize];
    // SAFETY: the buffer is as long as it says.
    let length = unsafe { libc::proc_pidpath(pid, path.as_mut_ptr().cast(), path.len() as u32) };
    usize::try_from(length)
        .ok()
        .and_then(|length| path.get(..length))
        .is_some_and(|path| path.ends_with(end))
}

/// The main screen in points: the device type's pixels over its scale.
fn screen_of(device: &AnyObject) -> Result<(f64, f64), String> {
    sys::need(device, sel!(deviceType))?;
    // SAFETY: deviceType returns an object.
    let kind: Option<Retained<AnyObject>> = unsafe { msg_send![device, deviceType] };
    let kind = kind.ok_or("the simulator has no device type")?;
    sys::need(&kind, sel!(mainScreenSize))?;
    sys::need(&kind, sel!(mainScreenScale))?;
    // SAFETY: the runtime reports a CGSize and a float.
    let (pixels, scale): (CGSize, f32) = unsafe {
        (
            msg_send![&kind, mainScreenSize],
            msg_send![&kind, mainScreenScale],
        )
    };
    let scale = f64::from(scale);
    if !(scale > 0.0 && pixels.width > 0.0 && pixels.height > 0.0) {
        return Err("the simulator reports no screen".into());
    }
    Ok((pixels.width / scale, pixels.height / scale))
}
