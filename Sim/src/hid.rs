//! Touches, keys and the Home button, through SimulatorKit's HID client: the same
//! message builders and the same send method Simulator.app uses.

use std::ffi::c_void;
use std::ptr;
use std::sync::mpsc;
use std::time::{Duration, Instant};

use block2::{Block, RcBlock};
use objc2::rc::{Allocated, Retained};
use objc2::runtime::{AnyObject, Bool, Imp, Sel};
use objc2::{msg_send, sel};

use crate::request::Point;
use crate::sim::Simulator;
use crate::stroke::{self, Phase};
use crate::sys::{self, CGPoint, CGSize};

// The targets SimDeviceDisplay.digitizerTarget and .buttonTarget give for the
// built-in screen.
const DIGITIZER: u32 = 0x32;
const BUTTONS: u32 = 0x33;
/// IndigoHIDEdge. Without the bottom one, a swipe up only scrolls; with it, iOS
/// takes the gesture for the home indicator.
const NO_EDGE: u32 = 0;
const BOTTOM_EDGE: u32 = 3;
/// IndigoHIDButtonKeyCode for the Home button, as Simulator.app's Home passes it.
const HOME: u32 = 0;
/// IndigoHIDButtonOp.
const PRESS: u32 = 1;
const RELEASE: u32 = 2;
/// NSEventType: left mouse down, up and dragged.
const MOUSE_DOWN: usize = 1;
const MOUSE_UP: usize = 2;
const MOUSE_DRAGGED: usize = 6;

const SEND_TIMEOUT: Duration = Duration::from_secs(3);
const KEY_GAP: Duration = Duration::from_millis(12);
const HOME_HOLD: Duration = Duration::from_millis(40);

/// (point, second point, target, NSEventType, size the points are in, edge)
type MouseMessage =
    unsafe extern "C" fn(*const CGPoint, *const CGPoint, u32, usize, CGSize, u32) -> *mut c_void;
/// (key code, operation, target)
type ButtonMessage = unsafe extern "C" fn(u32, u32, u32) -> *mut c_void;
/// (HID keyboard usage, operation)
type KeyMessage = unsafe extern "C" fn(u32, u32) -> *mut c_void;

/// -sendWithMessage:freeWhenDone:completionQueue:completion: as a C function.
type SendMessage = unsafe extern "C-unwind" fn(
    *mut AnyObject,
    Sel,
    *mut c_void,
    Bool,
    *mut AnyObject,
    &Block<dyn Fn(*mut AnyObject)>,
);

#[link(name = "System")]
extern "C" {
    fn dispatch_get_global_queue(identifier: isize, flags: usize) -> *mut AnyObject;
}

pub struct Hid {
    client: Retained<AnyObject>,
    sender: SendMessage,
    mouse: MouseMessage,
    button: ButtonMessage,
    keyboard: KeyMessage,
    // What is held down now, so that it can be let go.
    finger: Option<CGPoint>,
    /// The IndigoHIDEdge the current gesture started from.
    edge: u32,
    keys: Vec<u32>,
    home: bool,
}

impl Hid {
    pub fn new(simulator: &Simulator, developer: &str) -> Result<Self, String> {
        let kit = sys::Library::open(&format!(
            "{developer}/Library/PrivateFrameworks/SimulatorKit.framework/SimulatorKit"
        ))?;
        // SAFETY: the signatures are the ones in the functions' own assertion
        // strings, checked against their disassembly.
        let (mouse, button, keyboard) = unsafe {
            (
                std::mem::transmute::<*mut c_void, MouseMessage>(
                    kit.symbol(c"IndigoHIDMessageForMouseNSEvent")?,
                ),
                std::mem::transmute::<*mut c_void, ButtonMessage>(
                    kit.symbol(c"IndigoHIDMessageForButton")?,
                ),
                std::mem::transmute::<*mut c_void, KeyMessage>(
                    kit.symbol(c"IndigoHIDMessageForKeyboardArbitrary")?,
                ),
            )
        };

        let class = sys::class(c"_TtC12SimulatorKit24SimDeviceLegacyHIDClient")?;
        let init = sel!(initWithDevice:error:);
        if class.instance_method(init).is_none() {
            return Err("SimDeviceLegacyHIDClient has no initWithDevice:error:".into());
        }
        let mut error: *mut AnyObject = ptr::null_mut();
        // SAFETY: the initialiser is checked above and takes a SimDevice.
        let client: Option<Retained<AnyObject>> = unsafe {
            let allocated: Allocated<AnyObject> = msg_send![class, alloc];
            msg_send![allocated, initWithDevice: &*simulator.device, error: &mut error]
        };
        let client = client.ok_or_else(|| {
            format!(
                "could not open the simulator's input: {}",
                sys::describe(error)
            )
        })?;
        // objc2 can't name the message's C struct, so the method is called
        // through its implementation rather than with msg_send!.
        let send = sel!(sendWithMessage:freeWhenDone:completionQueue:completion:);
        let send = client
            .class()
            .instance_method(send)
            .map(|method| method.implementation())
            .ok_or("SimDeviceLegacyHIDClient cannot send messages")?;
        // SAFETY: the signature is the one the runtime reports for the method.
        let sender = unsafe { std::mem::transmute::<Imp, SendMessage>(send) };
        Ok(Hid {
            client,
            sender,
            mouse,
            button,
            keyboard,
            finger: None,
            edge: NO_EDGE,
            keys: Vec::new(),
            home: false,
        })
    }

    /// Hands a message to the client, which frees it, and waits until it is sent.
    fn send(&self, message: *mut c_void) -> Result<(), String> {
        if message.is_null() {
            return Err("SimulatorKit made no input message".into());
        }
        let (done, sent) = mpsc::channel::<Option<String>>();
        let completion = RcBlock::new(move |error: *mut AnyObject| {
            let why = (!error.is_null()).then(|| sys::describe(error));
            let _ = done.send(why);
        });
        // SAFETY: the method was found on the client's class; the message came
        // from a builder and is given away; the queue is a global one.
        unsafe {
            let queue = dispatch_get_global_queue(0, 0);
            (self.sender)(
                Retained::as_ptr(&self.client).cast_mut(),
                sel!(sendWithMessage:freeWhenDone:completionQueue:completion:),
                message,
                Bool::YES,
                queue,
                &completion,
            );
        }
        match sent.recv_timeout(SEND_TIMEOUT) {
            Ok(None) => Ok(()),
            Ok(Some(why)) => Err(format!("the simulator refused the input: {why}")),
            Err(_) => Err("the simulator did not take the input".into()),
        }
    }

    /// A contact report. The builder drops some moves, which is not an error.
    fn contact(&mut self, at: CGPoint, kind: usize) -> Result<(), String> {
        // The points are already fractions, so the screen they are in is 1 by 1.
        let unit = CGSize {
            width: 1.0,
            height: 1.0,
        };
        // SAFETY: a valid point, no second finger.
        let message = unsafe { (self.mouse)(&at, ptr::null(), DIGITIZER, kind, unit, self.edge) };
        if message.is_null() && kind == MOUSE_DRAGGED {
            return Ok(());
        }
        self.send(message)?;
        self.finger = (kind != MOUSE_UP).then_some(at);
        Ok(())
    }

    pub fn touch(&mut self, points: &[Point]) -> Result<(), String> {
        let plan = stroke::plan(points);
        self.edge = if stroke::from_bottom_edge(points) {
            BOTTOM_EDGE
        } else {
            NO_EDGE
        };
        let outcome = self.play(&plan);
        if outcome.is_err() {
            self.release();
        }
        outcome
    }

    fn play(&mut self, plan: &[stroke::Contact]) -> Result<(), String> {
        let start = Instant::now();
        let mut last = start;
        let step = Duration::from_secs_f64(stroke::STEP_MS / 1000.0);
        for contact in plan {
            let mut due = start + Duration::from_secs_f64(contact.ms / 1000.0);
            // A late move must not bunch up with the next, or that one is dropped.
            if contact.phase == Phase::Move {
                due = due.max(last + step);
            }
            wait_until(due)?;
            let kind = match contact.phase {
                Phase::Down => MOUSE_DOWN,
                Phase::Move => MOUSE_DRAGGED,
                Phase::Up => MOUSE_UP,
            };
            last = Instant::now();
            self.contact(
                CGPoint {
                    x: contact.x,
                    y: contact.y,
                },
                kind,
            )?;
        }
        Ok(())
    }

    fn set_key(&mut self, usage: u32, operation: u32) -> Result<(), String> {
        // SAFETY: takes any HID usage and an operation.
        let message = unsafe { (self.keyboard)(usage, operation) };
        self.send(message)?;
        if operation == PRESS {
            self.keys.push(usage);
        } else {
            self.keys.retain(|&held| held != usage);
        }
        std::thread::sleep(KEY_GAP);
        Ok(())
    }

    pub fn key(&mut self, usage: u32, modifiers: &[u32]) -> Result<(), String> {
        let pressed = modifiers
            .iter()
            .chain([&usage])
            .try_for_each(|&key| self.set_key(key, PRESS));
        let released = std::iter::once(usage)
            .chain(modifiers.iter().rev().copied())
            .try_for_each(|key| self.set_key(key, RELEASE));
        pressed.and(released)
    }

    fn set_home(&mut self, operation: u32) -> Result<(), String> {
        // SAFETY: a key code, operation and target that Simulator.app itself uses.
        let message = unsafe { (self.button)(HOME, operation, BUTTONS) };
        self.send(message)?;
        self.home = operation == PRESS;
        Ok(())
    }

    pub fn home(&mut self) -> Result<(), String> {
        self.set_home(PRESS)?;
        std::thread::sleep(HOME_HOLD);
        self.set_home(RELEASE)
    }

    /// Lets go of anything still held down. Failures can't be helped here.
    pub fn release(&mut self) {
        if let Some(at) = self.finger {
            let _ = self.contact(at, MOUSE_UP);
        }
        for key in self.keys.clone().into_iter().rev() {
            let _ = self.set_key(key, RELEASE);
        }
        if self.home {
            let _ = self.set_home(RELEASE);
        }
    }
}

/// Sleeps in short naps, so that a signal can stop a long gesture.
fn wait_until(due: Instant) -> Result<(), String> {
    loop {
        if crate::stopping() {
            return Err("stopped by a signal".into());
        }
        let left = due.saturating_duration_since(Instant::now());
        if left.is_zero() {
            return Ok(());
        }
        std::thread::sleep(left.min(Duration::from_millis(50)));
    }
}
