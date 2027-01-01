//! What is on the screen, through AccessibilityPlatformTranslation. That
//! framework asks this program to carry each of its questions to the simulator,
//! which CoreSimulator's SimDevice does.

use std::cell::Cell;
use std::collections::{HashMap, HashSet};
use std::ffi::{c_char, CStr};
use std::panic::{catch_unwind, AssertUnwindSafe};
use std::rc::Rc;
use std::sync::mpsc;
use std::time::{Duration, Instant};

use block2::{Block, RcBlock};
use objc2::rc::Retained;
use objc2::runtime::{AnyClass, AnyObject, Bool, NSObject};
use objc2::{define_class, msg_send, sel, AnyThread, DefinedClass};
use serde_json::{json, Value};

use crate::sim::Simulator;
use crate::sys::{self, CGPoint, CGRect, CGSize};

const FRAMEWORK: &str = "/System/Library/PrivateFrameworks/AccessibilityPlatformTranslation.framework/AccessibilityPlatformTranslation";
/// How long one question to the simulator may take.
const REQUEST_TIMEOUT: Duration = Duration::from_secs(5);
/// How long the front app's pid may take before it counts as unknown. A busy
/// simulator needs seconds, and the caller takes "unknown" to mean another app.
const FRONT_TIMEOUT: Duration = Duration::from_secs(5);
/// How long an app that was just opened may take to be ready for questions.
const READY_WAIT: Duration = Duration::from_secs(5);
/// How long a ready app with nothing to show is given to draw something.
const EMPTY_WAIT: Duration = Duration::from_millis(1_500);
/// How long the hit tests may take altogether. What they have found by then is
/// listed.
const SWEEP_BUDGET: Duration = Duration::from_secs(2);
/// The least a hit test that has been sent is waited for.
const SHORTEST_WAIT: Duration = Duration::from_millis(100);
const POLL: Duration = Duration::from_millis(50);
/// The simulator's accessibility service gives up on a busy app after 3 s, and
/// then answers with an empty value and no error.
const SERVICE_GIVES_UP: Duration = Duration::from_millis(2_900);
/// kAXErrorCannotComplete, from the public AXError.h.
const CANNOT_COMPLETE: isize = -25204;
const UNANSWERED: &str = "the simulator's accessibility service did not answer";
const NOT_READY: &str = "the app in front is not ready yet";
/// Hit-test grids, in points: one to notice hidden content, one to list it.
const SPARSE: CGSize = CGSize {
    width: 64.0,
    height: 60.0,
};
const CLOSE: CGSize = CGSize {
    width: 32.0,
    height: 20.0,
};
/// How far beyond a hit element's sides to look for its neighbours in the row,
/// such as the next of a row of small links.
const BESIDE: f64 = 10.0;
/// Nothing wholly above this is listed from a hit test: it is the status bar.
const STATUS_BAR: f64 = 60.0;
/// Far more than a screen holds; a tree this large is probably a loop.
const MAX_ELEMENTS: usize = 5_000;

#[link(name = "System")]
extern "C" {
    fn dispatch_get_global_queue(identifier: isize, flags: usize) -> *mut AnyObject;
    fn dispatch_sync(queue: *mut AnyObject, block: &Block<dyn Fn()>);
    fn xpc_connection_cancel(connection: *mut AnyObject);
}

/// Shared between the walk and the block that answers the translator.
struct Bridge {
    device: Retained<AnyObject>,
    /// No question is waited for beyond this, or beyond REQUEST_TIMEOUT.
    until: Cell<Instant>,
    /// Whether to ask a second time when the service gave up on a busy app.
    patient: Cell<bool>,
    /// Set once a question goes unanswered, so the rest fail at once.
    unanswered: Cell<bool>,
}

/// A response on its way from the completion queue to the waiting thread.
struct Carried(Option<Retained<AnyObject>>);

// SAFETY: the response is a finished object that only the receiving thread uses.
unsafe impl Send for Carried {}

impl Bridge {
    /// Starts a new series of questions.
    fn start(&self, until: Instant, patient: bool) {
        self.until.set(until);
        self.patient.set(patient);
        self.unanswered.set(false);
    }

    /// Sends one request to the simulator and waits for its response. The
    /// simulator takes requests in turn, so one that is given up on still delays
    /// the next: wait for each as long as it may matter.
    fn ask(&self, request: *mut AnyObject) -> Option<Retained<AnyObject>> {
        if self.unanswered.get() {
            return None;
        }
        let limit = self
            .until
            .get()
            .saturating_duration_since(Instant::now())
            .clamp(SHORTEST_WAIT, REQUEST_TIMEOUT);
        let started = Instant::now();
        let mut again = self.patient.get();
        loop {
            let sent = Instant::now();
            // No response at all (CoreSimulator lost the connection), none in
            // time, or one saying the app didn't answer: the question stays open.
            let Some(response) = self
                .send(request, limit.saturating_sub(started.elapsed()))
                .filter(|response| error_of(response) != CANNOT_COMPLETE)
            else {
                break;
            };
            // An empty answer that took as long as the service waits for an app
            // is the service giving up, though many values are rightly empty.
            if sent.elapsed() < SERVICE_GIVES_UP || !is_empty(&response) {
                return Some(response);
            }
            if !std::mem::take(&mut again) {
                break;
            }
        }
        self.unanswered.set(true);
        None
    }

    fn send(&self, request: *mut AnyObject, wait: Duration) -> Option<Retained<AnyObject>> {
        let (done, answered) = mpsc::channel::<Carried>();
        let completion = RcBlock::new(move |response: *mut AnyObject| {
            // SAFETY: the response is nil or a live object, retained here.
            let response = unsafe { Retained::retain(response) };
            let _ = done.send(Carried(response));
        });
        // SAFETY: the method was checked when the bridge was made.
        unsafe {
            let queue = dispatch_get_global_queue(0, 0);
            let _: () = msg_send![
                &self.device,
                sendAccessibilityRequestAsync: request,
                completionQueue: queue,
                completionHandler: &*completion
            ];
        }
        match answered.recv_timeout(wait) {
            Ok(Carried(response)) => response,
            Err(_) => {
                self.leave_behind();
                None
            }
        }
    }

    /// The simulator answers one connection's requests in turn, and one to an app
    /// that hangs can hold the line for half a minute. After giving up on a
    /// request, drop the connection the way CoreSimulator does when it closes
    /// one, and the next request opens another.
    fn leave_behind(&self) {
        let device = self.device.clone();
        let usable = [
            sel!(bootstrapQueue),
            sel!(accessibilityConnection),
            sel!(setAccessibilityConnection:),
        ]
        .into_iter()
        .all(|method| sys::need(&device, method).is_ok());
        if !usable {
            return;
        }
        // SAFETY: checked above. CoreSimulator touches the connection on this
        // queue, and the block does nothing that could wait on this thread.
        unsafe {
            let queue: Option<Retained<AnyObject>> = msg_send![&device, bootstrapQueue];
            let Some(queue) = queue else { return };
            let drop_it = RcBlock::new(move || {
                let connection: *mut AnyObject = msg_send![&device, accessibilityConnection];
                if !connection.is_null() {
                    xpc_connection_cancel(connection);
                    let _: () = msg_send![&device, setAccessibilityConnection: None::<&AnyObject>];
                }
            });
            dispatch_sync(Retained::as_ptr(&queue).cast_mut(), &drop_it);
        }
    }
}

/// Whether a response carries nothing: no value, or a zero or empty one.
fn is_empty(response: &AnyObject) -> bool {
    if sys::need(response, sel!(resultData)).is_err() {
        return false;
    }
    // SAFETY: resultData is an object or nil.
    let data: Option<Retained<AnyObject>> = unsafe { msg_send![response, resultData] };
    let Some(data) = data else {
        return true;
    };
    if sys::is_kind(&data, c"NSNumber") {
        // SAFETY: NSNumber answers doubleValue.
        let number: f64 = unsafe { msg_send![&data, doubleValue] };
        number == 0.0
    } else if let Some(rect) = rect_of(&data) {
        rect.size.width == 0.0 && rect.size.height == 0.0
    } else if sys::is_kind(&data, c"NSString") {
        sys::text(Some(&data)).is_empty()
    } else if sys::is_kind(&data, c"NSDictionary") {
        // SAFETY: NSDictionary answers count.
        let count: usize = unsafe { msg_send![&data, count] };
        count == 0
    } else {
        sys::is_kind(&data, c"NSArray") && sys::array(Some(&data)).is_empty()
    }
}

/// The rect boxed in an NSValue, if that is what this is.
fn rect_of(value: &AnyObject) -> Option<CGRect> {
    if !sys::is_kind(value, c"NSValue") || sys::need(value, sel!(rectValue)).is_err() {
        return None;
    }
    // SAFETY: every NSValue answers objCType.
    let kind: *const c_char = unsafe { msg_send![value, objCType] };
    // SAFETY: objCType is a C string. Only a rect may be asked for rectValue.
    let is_rect = !kind.is_null()
        && unsafe { CStr::from_ptr(kind) }
            .to_bytes()
            .starts_with(b"{CGRect");
    // SAFETY: the value holds a rect.
    is_rect.then(|| unsafe { msg_send![value, rectValue] })
}

/// The AXError of a response.
fn error_of(response: &AnyObject) -> isize {
    if sys::need(response, sel!(error)).is_err() {
        return 0;
    }
    // SAFETY: error is an integer as wide as a pointer.
    let code: usize = unsafe { msg_send![response, error] };
    code as isize
}

type Answer = dyn Fn(*mut AnyObject) -> *mut AnyObject;

struct Ivars {
    answer: RcBlock<Answer>,
}

define_class!(
    // SAFETY: NSObject has no subclassing requirements, and Delegate has no Drop.
    #[unsafe(super(NSObject))]
    #[name = "SimTokenDelegate"]
    #[ivars = Ivars]
    struct Delegate;

    impl Delegate {
        /// The block the translator calls for each request.
        #[unsafe(method(accessibilityTranslationDelegateBridgeCallbackWithToken:))]
        fn bridge_callback(&self, _token: *mut AnyObject) -> *const Block<Answer> {
            &*self.ivars().answer
        }

        /// Frames are wanted in the simulator's own screen points, as they come.
        #[unsafe(method(accessibilityTranslationConvertPlatformFrameToSystem:withToken:))]
        fn convert_frame(&self, frame: CGRect, _token: *mut AnyObject) -> CGRect {
            frame
        }

        #[unsafe(method(accessibilityTranslationRootParentWithToken:))]
        fn root_parent(&self, _token: *mut AnyObject) -> *mut AnyObject {
            std::ptr::null_mut()
        }
    }
);

pub struct Accessibility {
    translator: Retained<AnyObject>,
    bridge: Rc<Bridge>,
    // The translator holds its delegate weakly.
    _delegate: Retained<Delegate>,
    token: Retained<AnyObject>,
    screen: CGSize,
}

impl Accessibility {
    pub fn new(simulator: &Simulator) -> Result<Self, String> {
        sys::Library::open(FRAMEWORK)?;
        let class = sys::class(c"AXPTranslator")?;
        // Ask for the macOS translator first: the framework keeps one shared
        // instance, of whichever class asks first.
        let shared = sel!(sharedmacOSInstance);
        sys::need_class(class, shared)?;
        // SAFETY: checked above.
        let translator: Option<Retained<AnyObject>> =
            unsafe { msg_send![class, sharedmacOSInstance] };
        let translator = translator.ok_or("there is no accessibility translator")?;
        for method in [
            sel!(setSupportsDelegateTokens:),
            sel!(setBridgeTokenDelegate:),
            sel!(frontmostApplicationWithDisplayId:bridgeDelegateToken:),
            sel!(macPlatformElementFromTranslation:),
            sel!(objectAtPoint:displayId:bridgeDelegateToken:),
            sel!(fakeElementCache),
        ] {
            sys::need(&translator, method)?;
        }
        sys::need(
            &simulator.device,
            sel!(sendAccessibilityRequestAsync:completionQueue:completionHandler:),
        )?;
        let response = sys::class(c"AXPTranslatorResponse")?;
        sys::need_class(response, sel!(emptyResponse))?;

        let bridge = Rc::new(Bridge {
            device: simulator.device.clone(),
            until: Cell::new(Instant::now()),
            patient: Cell::new(true),
            unanswered: Cell::new(false),
        });
        let delegate = Delegate::new(answer(bridge.clone(), response));
        // The framework's platform elements send their questions through the plain
        // shared instance, which is not always the macOS one, so both need us.
        // SAFETY: checked like the macOS one; the delegate lives as long as this.
        unsafe {
            sys::need_class(class, sel!(sharedInstance))?;
            let plain: Option<Retained<AnyObject>> = msg_send![class, sharedInstance];
            for translator in [Some(&translator), plain.as_ref()].into_iter().flatten() {
                sys::need(translator, sel!(setSupportsDelegateTokens:))?;
                sys::need(translator, sel!(setBridgeTokenDelegate:))?;
                let _: () = msg_send![translator, setSupportsDelegateTokens: Bool::YES];
                let _: () = msg_send![translator, setBridgeTokenDelegate: &*delegate];
            }
        }
        Ok(Accessibility {
            translator,
            bridge,
            _delegate: delegate,
            token: sys::string("sim")?,
            screen: CGSize {
                width: simulator.screen().0,
                height: simulator.screen().1,
            },
        })
    }

    /// The translation of the app in front, asked once.
    fn application(&self, until: Instant) -> Option<Retained<AnyObject>> {
        self.bridge.start(until, true);
        // SAFETY: checked in new. Elements cached from an earlier look are stale.
        let app: Option<Retained<AnyObject>> = unsafe {
            let cache: Option<Retained<AnyObject>> = msg_send![&self.translator, fakeElementCache];
            if let Some(cache) = cache {
                if sys::need(&cache, sel!(removeAllObjects)).is_ok() {
                    let _: () = msg_send![&cache, removeAllObjects];
                }
            }
            msg_send![
                &self.translator,
                frontmostApplicationWithDisplayId: 0u32,
                bridgeDelegateToken: &*self.token
            ]
        };
        app.filter(|_| !self.bridge.unanswered.get())
    }

    /// Asks for the front process until `wanted` accepts the answer or time is
    /// up, and returns the last one: 0 if it can't be told.
    fn watch_front(&self, limit: Duration, wanted: impl Fn(i32) -> bool) -> i32 {
        let until = Instant::now() + limit;
        loop {
            let pid = objc2::rc::autoreleasepool(|_| {
                self.application(until).map_or(0, |app| pid_of(&app))
            });
            if wanted(pid) || Instant::now() >= until || crate::stopping() {
                return pid;
            }
            std::thread::sleep(POLL);
        }
    }

    /// The process in front, or 0 if that can't be told.
    pub fn front(&self) -> i32 {
        self.watch_front(FRONT_TIMEOUT, |pid| pid > 0)
    }

    /// Returns once the process in front is one that `wanted` accepts, or after
    /// `limit`. The old app stays in front for a while after Home or a launch.
    pub fn await_front(&self, limit: Duration, wanted: impl Fn(i32) -> bool) {
        self.watch_front(limit, wanted);
    }

    /// The front app's pid and what is in it. An app that has just been opened
    /// has nothing to list for a moment, so that is waited out.
    pub fn elements(&self) -> Result<(i32, Vec<Value>), String> {
        let asked = Instant::now();
        loop {
            let look = objc2::rc::autoreleasepool(|_| self.look())?;
            // The app itself is always listed; more than that is content.
            let done = look.ready && (look.elements.len() > 1 || asked.elapsed() >= EMPTY_WAIT);
            if done || asked.elapsed() >= READY_WAIT {
                return if look.ready {
                    Ok((look.pid, look.elements))
                } else {
                    Err(NOT_READY.into())
                };
            }
            if crate::stopping() {
                return Err("stopped by a signal".into());
            }
            std::thread::sleep(POLL);
        }
    }

    /// One pass over the screen: the front app's tree, parents before children,
    /// then what only a hit test finds.
    fn look(&self) -> Result<Look, String> {
        let until = Instant::now() + REQUEST_TIMEOUT;
        let Some(app) = self.application(until) else {
            return Err(if self.bridge.unanswered.get() {
                UNANSWERED.into()
            } else {
                "no app is in front".into()
            });
        };
        let pid = pid_of(&app);
        // SAFETY: checked in new.
        let root: Option<Retained<AnyObject>> =
            unsafe { msg_send![&self.translator, macPlatformElementFromTranslation: &*app] };
        let root = root.ok_or("the front app has no accessibility element")?;

        let mut found = Found {
            reader: Reader::new()?,
            elements: Vec::new(),
            seen: HashSet::new(),
            covered: Vec::new(),
            hollow: Vec::new(),
            beside: Vec::new(),
            elsewhere: HashMap::new(),
        };
        let identity = self.identify(&root)?;
        // Ask for one thing first. An app that is busy starting, or hung, keeps
        // each part of a request for everything waiting in turn.
        self.bridge.start(Instant::now() + REQUEST_TIMEOUT, true);
        sys::need(&root, sel!(accessibilityFrame))?;
        // SAFETY: accessibilityFrame returns a CGRect.
        let frame: CGRect = unsafe { msg_send![&root, accessibilityFrame] };
        if self.bridge.unanswered.get() {
            return Err(UNANSWERED.into());
        }
        // An app that is still starting has no place or size yet.
        let node = match frame.size.width > 0.0 && frame.size.height > 0.0 {
            true => self.read(&root, &mut found)?,
            false => None,
        };
        let ready = node.is_some();
        if let Some(node) = node {
            found.seen.insert(identity);
            self.list(pid, identity, node, &mut found)?;
            let until = Instant::now() + SWEEP_BUDGET;
            self.bridge.start(until, false);
            // A page that is slow or not answering must not cost what is
            // already listed.
            if let Err(why) = self.sweep(pid, until, &mut found) {
                if !self.bridge.unanswered.get() {
                    return Err(why);
                }
            }
        }
        Ok(Look {
            pid,
            ready,
            elements: found.elements,
        })
    }

    /// An element's attributes, or None if it has gone.
    fn read(&self, element: &AnyObject, found: &mut Found) -> Result<Option<Node>, String> {
        // The tree is read patiently; each of its questions has the full time.
        if self.bridge.patient.get() {
            self.bridge.until.set(Instant::now() + REQUEST_TIMEOUT);
        }
        // Each element's questions get their own pool; a tree can be large.
        let node = objc2::rc::autoreleasepool(|_| found.reader.read(element))?;
        if self.bridge.unanswered.get() {
            return Err(UNANSWERED.into());
        }
        Ok(node)
    }

    /// Lists an element that has been read, and everything under it that is not
    /// listed yet. True if any of that has something to read.
    fn list(
        &self,
        app: i32,
        identity: (i32, u64),
        node: Node,
        found: &mut Found,
    ) -> Result<bool, String> {
        let mut waiting = Vec::new();
        let mut readable = found.add(app, identity, node, &mut waiting)?;
        while let Some(element) = waiting.pop() {
            if crate::stopping() {
                return Err("stopped by a signal".into());
            }
            let identity = self.identify(&element)?;
            if !found.seen.insert(identity) {
                continue;
            }
            if let Some(node) = self.read(&element, found)? {
                readable |= found.add(app, identity, node, &mut waiting)?;
            }
        }
        Ok(readable)
    }

    /// The tree leaves out what other processes draw, such as a web page, and
    /// the buttons of some bars. Hit tests find those: first inside the groups
    /// that list nothing, then thinly over the rest of the screen, and closely
    /// if that turned up anything.
    fn sweep(&self, app: i32, until: Instant, found: &mut Found) -> Result<(), String> {
        let below_status = CGRect {
            origin: CGPoint {
                x: 0.0,
                y: STATUS_BAR,
            },
            size: CGSize {
                width: self.screen.width,
                height: self.screen.height - STATUS_BAR,
            },
        };
        for group in std::mem::take(&mut found.hollow) {
            self.probe(app, group, CLOSE, until, found)?;
        }
        if self.probe(app, below_status, SPARSE, until, found)? {
            self.probe(app, below_status, CLOSE, until, found)?;
        }
        Ok(())
    }

    /// Hit tests a grid over `area`, and beside whatever that finds, skipping
    /// what is already listed. True if something readable turned up.
    fn probe(
        &self,
        app: i32,
        area: CGRect,
        step: CGSize,
        until: Instant,
        found: &mut Found,
    ) -> Result<bool, String> {
        let mut readable = false;
        // Every other row starts half a step along, so that two rows together
        // look twice as closely.
        let mut start = step.width / 4.0;
        let mut y = area.origin.y + step.height / 2.0;
        while y < (area.origin.y + area.size.height).min(self.screen.height) {
            let mut x = area.origin.x + start;
            while x < (area.origin.x + area.size.width).min(self.screen.width) {
                found.beside.push(CGPoint { x, y });
                while let Some(point) = found.beside.pop() {
                    if Instant::now() >= until {
                        return Ok(readable);
                    }
                    let on_screen = (0.0..self.screen.width).contains(&point.x);
                    if on_screen && !found.covered.iter().any(|frame| contains(frame, point)) {
                        readable |= self.hit(app, point, found)?;
                    }
                }
                x += step.width;
            }
            start = step.width * 0.75 - (start - step.width / 4.0);
            y += step.height;
        }
        Ok(readable)
    }

    fn hit(&self, app: i32, point: CGPoint, found: &mut Found) -> Result<bool, String> {
        if crate::stopping() {
            return Err("stopped by a signal".into());
        }
        // SAFETY: checked in new.
        let element: Option<Retained<AnyObject>> = unsafe {
            let translation: Option<Retained<AnyObject>> = msg_send![
                &self.translator,
                objectAtPoint: point,
                displayId: 0u32,
                bridgeDelegateToken: &*self.token
            ];
            translation.and_then(|translation| {
                msg_send![&self.translator, macPlatformElementFromTranslation: &*translation]
            })
        };
        if self.bridge.unanswered.get() {
            return Err(UNANSWERED.into());
        }
        let Some(element) = element else {
            return Ok(false);
        };
        let identity = self.identify(&element)?;
        if found.seen.contains(&identity) {
            return Ok(false);
        }
        let node = match found.elsewhere.remove(&identity) {
            Some(node) => node,
            None => match self.read(&element, found)? {
                Some(node) => node,
                None => return Ok(false),
            },
        };
        let frame = node.frame;
        // A web page answers a point near an element with that element, and a
        // widget places its insides within itself. List an element when a point
        // inside its place finds it.
        if !contains(&frame, point) {
            found.elsewhere.insert(identity, node);
            return Ok(false);
        }
        // Leave out the status bar, and the group behind it all that empty space
        // answers with, which says nothing. Neither needs reading again.
        let background = frame.size.width >= self.screen.width
            && frame.size.height >= self.screen.height
            && node.entry["role"] == "AXGroup";
        found.seen.insert(identity);
        if background || frame.origin.y + frame.size.height <= STATUS_BAR {
            return Ok(false);
        }
        let middle = frame.origin.y + frame.size.height / 2.0;
        for x in [
            frame.origin.x - BESIDE,
            frame.origin.x + frame.size.width + BESIDE,
        ] {
            found.beside.push(CGPoint { x, y: middle });
        }
        self.list(app, identity, node, found)
    }

    /// Which object in which process an element stands for. Also gives it the
    /// token its questions need.
    fn identify(&self, element: &AnyObject) -> Result<(i32, u64), String> {
        sys::need(element, sel!(translation))?;
        // SAFETY: a platform element's translation is an AXPTranslationObject.
        unsafe {
            let translation: Option<Retained<AnyObject>> = msg_send![element, translation];
            let translation = translation.ok_or("an element has no translation")?;
            sys::need(&translation, sel!(objectID))?;
            sys::need(&translation, sel!(setBridgeDelegateToken:))?;
            let _: () = msg_send![&translation, setBridgeDelegateToken: &*self.token];
            let id: u64 = msg_send![&translation, objectID];
            Ok((pid_of(&translation), id))
        }
    }
}

impl Delegate {
    fn new(answer: RcBlock<Answer>) -> Retained<Self> {
        let this = Self::alloc().set_ivars(Ivars { answer });
        // SAFETY: NSObject's init.
        unsafe { msg_send![super(this), init] }
    }
}

/// The block the translator runs for a request: it returns the response.
fn answer(bridge: Rc<Bridge>, response: &'static AnyClass) -> RcBlock<Answer> {
    RcBlock::new(move |request: *mut AnyObject| -> *mut AnyObject {
        // A panic must not unwind into the framework.
        let answered = catch_unwind(AssertUnwindSafe(|| bridge.ask(request))).unwrap_or(None);
        let answered = answered.or_else(|| {
            // SAFETY: checked when the bridge was made.
            unsafe { msg_send![response, emptyResponse] }
        });
        answered.map_or(std::ptr::null_mut(), Retained::autorelease_return)
    })
}

fn pid_of(translation: &AnyObject) -> i32 {
    if sys::need(translation, sel!(pid)).is_err() {
        return 0;
    }
    // SAFETY: pid is an int.
    unsafe { msg_send![translation, pid] }
}

/// Reads the attributes of elements, by their macOS accessibility names.
struct Reader {
    names: Vec<(&'static str, Retained<AnyObject>)>,
    /// The same names as an NSArray, to ask for all of them at once.
    all: Retained<AnyObject>,
}

impl Reader {
    fn new() -> Result<Self, String> {
        let names = [
            "AXRole",
            "AXSubrole",
            "AXDescription",
            "AXTitle",
            "AXPlaceholderValue",
            "AXValue",
            "AXEnabled",
            "AXFocused",
            "AXChildren",
            "AXFrame",
        ]
        .into_iter()
        .map(|name| Ok((name, sys::string(name)?)))
        .collect::<Result<Vec<_>, String>>()?;
        let class = sys::class(c"NSMutableArray")?;
        // SAFETY: plain NSMutableArray methods.
        let all = unsafe {
            let all: Retained<AnyObject> = msg_send![class, array];
            for (_, name) in &names {
                let _: () = msg_send![&all, addObject: &**name];
            }
            all
        };
        Ok(Reader { names, all })
    }

    /// One request fetches everything; one for each attribute would take ten
    /// times as long. None if the element gives no place, as one that has gone
    /// doesn't.
    fn read(&self, element: &AnyObject) -> Result<Option<Node>, String> {
        sys::need(element, sel!(accessibilityMultipleAttributes:))?;
        // SAFETY: takes an array of names and returns a dictionary by name.
        let values: Option<Retained<AnyObject>> =
            unsafe { msg_send![element, accessibilityMultipleAttributes: &*self.all] };
        let Some(values) = values.filter(|values| sys::is_kind(values, c"NSDictionary")) else {
            return Ok(None);
        };
        let value = |name: &str| -> Option<Retained<AnyObject>> {
            let (_, key) = self.names.iter().find(|(known, _)| *known == name)?;
            // SAFETY: an NSDictionary.
            unsafe { msg_send![&values, objectForKey: &**key] }
        };
        let text = |name: &str| value_text(value(name).as_deref());
        let flag = |name: &str| value_flag(value(name).as_deref());
        let Some(frame) = value("AXFrame").as_deref().and_then(rect_of) else {
            return Ok(None);
        };
        let finite = |n: f64| if n.is_finite() { n } else { 0.0 };
        let entry = json!({
            "role": text("AXRole"),
            "subrole": text("AXSubrole"),
            "label": text("AXDescription"),
            "title": text("AXTitle"),
            "placeholder": text("AXPlaceholderValue"),
            "value": text("AXValue"),
            "x": finite(frame.origin.x),
            "y": finite(frame.origin.y),
            "w": finite(frame.size.width),
            "h": finite(frame.size.height),
            "enabled": flag("AXEnabled").unwrap_or(true),
            "focused": flag("AXFocused").unwrap_or(false),
        });
        let children = sys::array(value("AXChildren").as_deref());
        Ok(Some(Node {
            entry,
            frame,
            children,
        }))
    }
}

/// One element as it is listed, and what is under it.
struct Node {
    entry: Value,
    frame: CGRect,
    children: Vec<Retained<AnyObject>>,
}

/// What one pass over the screen saw.
struct Look {
    pid: i32,
    /// Whether the app has finished starting far enough to be listed.
    ready: bool,
    elements: Vec<Value>,
}

/// What a look at the screen has gathered so far.
struct Found {
    reader: Reader,
    elements: Vec<Value>,
    seen: HashSet<(i32, u64)>,
    /// Frames of elements with nothing under them: no need to hit test there.
    covered: Vec<CGRect>,
    /// Frames of groups that list no children.
    hollow: Vec<CGRect>,
    /// Points still to be hit tested, next to what has been found.
    beside: Vec<CGPoint>,
    /// Elements that have been read, but were found from outside their place.
    elsewhere: HashMap<(i32, u64), Node>,
}

impl Found {
    /// Lists one element and queues its children. True if it says something.
    fn add(
        &mut self,
        app: i32,
        identity: (i32, u64),
        mut node: Node,
        waiting: &mut Vec<Retained<AnyObject>>,
    ) -> Result<bool, String> {
        // Another process's elements (web content) all claim the focus.
        if identity.0 != app {
            node.entry["focused"] = false.into();
        }
        let role = node.entry["role"].as_str().unwrap_or_default();
        if node.children.is_empty() && !matches!(role, "AXApplication" | "AXWindow") {
            // A toolbar or tab bar can list no children and still have buttons.
            if role == "AXGroup" {
                self.hollow.push(node.frame);
            } else {
                self.covered.push(node.frame);
            }
        }
        let readable = ["label", "value"].iter().any(|&key| {
            node.entry[key]
                .as_str()
                .is_some_and(|s| !s.trim().is_empty())
        });
        self.elements.push(node.entry);
        if self.elements.len() + waiting.len() + node.children.len() > MAX_ELEMENTS {
            return Err(format!("more than {MAX_ELEMENTS} elements"));
        }
        waiting.extend(node.children.into_iter().rev());
        Ok(readable)
    }
}

fn contains(frame: &CGRect, point: CGPoint) -> bool {
    (frame.origin.x..=frame.origin.x + frame.size.width).contains(&point.x)
        && (frame.origin.y..=frame.origin.y + frame.size.height).contains(&point.y)
}

/// An attribute's value as text: strings, attributed strings and numbers.
fn value_text(value: Option<&AnyObject>) -> String {
    let Some(value) = value else {
        return String::new();
    };
    let is = |class: &CStr| sys::is_kind(value, class);
    // SAFETY: each message is sent only to the class that has it.
    let string: Option<Retained<AnyObject>> = unsafe {
        if is(c"NSAttributedString") {
            msg_send![value, string]
        } else if is(c"NSNumber") {
            msg_send![value, stringValue]
        } else {
            return sys::text(Some(value));
        }
    };
    sys::text(string.as_deref())
}

fn value_flag(value: Option<&AnyObject>) -> Option<bool> {
    let value = value.filter(|value| sys::is_kind(value, c"NSNumber"))?;
    // SAFETY: an NSNumber.
    Some(unsafe { msg_send![value, boolValue] })
}
