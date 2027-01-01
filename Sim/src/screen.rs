//! Holding a new touch until the screen can take it. iOS drops a touch that
//! begins while one screen is sliding over another, and a push starts up to
//! about 0.6 s after the tap that asks for it. The simulator's picture is an
//! IOSurface, whose seed changes with every frame. A thread watches the seed, so
//! that a screen which has long been still costs no waiting. Only the seed is
//! read while waiting: reading the pixels as well left swipes ignored again.

use std::ffi::c_void;
use std::sync::{Arc, Mutex, MutexGuard, PoisonError, Weak};
use std::thread::sleep;
use std::time::{Duration, Instant};

use objc2::rc::{autoreleasepool, Retained};
use objc2::runtime::{AnyObject, Sel};
use objc2::{msg_send, sel};

use crate::picture::Pixels;
use crate::request::Point;
use crate::sys;

/// What a command asks for has begun to show by this long after it. A swipe is
/// not sent sooner than this after the last touch lifted.
const PUSH_START: Duration = Duration::from_millis(700);
/// The picture has stopped moving when it has not changed for this long.
const STILL: Duration = Duration::from_millis(150);
/// A screen that never stops (video, a spinner) is not waited for beyond this.
const GIVE_UP: Duration = Duration::from_millis(1_500);
/// The wait after a lift if the picture can't be watched.
const BLIND: Duration = Duration::from_millis(1_500);
const LOOK_EVERY: Duration = Duration::from_millis(5);
/// How often the watcher reads the seed.
const WATCH_EVERY: Duration = Duration::from_millis(10);
/// A tap sent sooner than this after the last lift was aimed at the same screen:
/// it goes at once.
const HURRIED: Duration = Duration::from_millis(250);
/// A finger that strays no further than this, as a fraction of the screen, is
/// tapping.
const SPOT: f64 = 0.02;
const LOCK_READ_ONLY: u32 = 1;

#[link(name = "CoreFoundation", kind = "framework")]
extern "C" {
    fn CFGetTypeID(object: *const c_void) -> usize;
}

#[link(name = "IOSurface", kind = "framework")]
extern "C" {
    fn IOSurfaceGetTypeID() -> usize;
    fn IOSurfaceGetID(surface: *const c_void) -> u32;
    fn IOSurfaceGetSeed(surface: *const c_void) -> u32;
    fn IOSurfaceLock(surface: *const c_void, options: u32, seed: *mut u32) -> i32;
    fn IOSurfaceUnlock(surface: *const c_void, options: u32, seed: *mut u32) -> i32;
    fn IOSurfaceGetBaseAddress(surface: *const c_void) -> *const u8;
    fn IOSurfaceGetBytesPerRow(surface: *const c_void) -> usize;
    fn IOSurfaceGetBytesPerElement(surface: *const c_void) -> usize;
    fn IOSurfaceGetWidth(surface: *const c_void) -> usize;
    fn IOSurfaceGetHeight(surface: *const c_void) -> usize;
    fn IOSurfaceCopyValue(surface: *const c_void, key: *const c_void) -> *const c_void;
}

fn moves(points: &[Point]) -> bool {
    points
        .iter()
        .any(|p| (p.x - points[0].x).abs() > SPOT || (p.y - points[0].y).abs() > SPOT)
}

/// A tap right on the heels of the last touch, as in a double tap or a second
/// button on the same screen.
fn hurried(since_lift: Option<Duration>, points: &[Point]) -> bool {
    !moves(points) && since_lift.is_some_and(|since| since < HURRIED)
}

/// An IOSurface, retained.
struct Surface(Retained<AnyObject>);

// SAFETY: IOSurfaces may be used from any thread.
unsafe impl Send for Surface {}

impl Surface {
    fn pointer(&self) -> *const c_void {
        Retained::as_ptr(&self.0).cast()
    }

    fn id(&self) -> u32 {
        // SAFETY: only IOSurfaces are made into a Surface.
        unsafe { IOSurfaceGetID(self.pointer()) }
    }

    fn seed(&self) -> u32 {
        // SAFETY: only IOSurfaces are made into a Surface.
        unsafe { IOSurfaceGetSeed(self.pointer()) }
    }
}

/// What the watcher looks at, and when it last saw a new frame there.
struct Watched {
    surfaces: Vec<Surface>,
    changed: Instant,
}

fn lock(watched: &Mutex<Watched>) -> MutexGuard<'_, Watched> {
    watched.lock().unwrap_or_else(PoisonError::into_inner)
}

/// Notes the time of each new frame, for as long as the screen is wanted.
fn watch(watched: Weak<Mutex<Watched>>) {
    let mut seen = Vec::new();
    while let Some(watched) = watched.upgrade() {
        {
            let mut watched = lock(&watched);
            let now: Vec<u32> = watched.surfaces.iter().map(Surface::seed).collect();
            if now != seen {
                watched.changed = Instant::now();
                seen = now;
            }
        }
        drop(watched);
        sleep(WATCH_EVERY);
    }
}

/// The simulator's displays.
pub struct Screen {
    displays: Vec<Retained<AnyObject>>,
    watched: Arc<Mutex<Watched>>,
}

impl Screen {
    pub fn find(device: &AnyObject) -> Result<Self, String> {
        let io = object(device, sel!(io))?;
        let ports = object(&io, sel!(ioPorts))?;
        let displays: Vec<_> = sys::array(Some(&ports))
            .iter()
            .filter_map(|port| object(port, sel!(descriptor)).ok())
            .filter(|display| sys::need(display, sel!(framebufferSurface)).is_ok())
            .collect();
        if displays.is_empty() {
            return Err("the simulator shows no display".into());
        }
        let watched = Arc::new(Mutex::new(Watched {
            surfaces: Vec::new(),
            changed: Instant::now(),
        }));
        let weak = Arc::downgrade(&watched);
        std::thread::spawn(move || watch(weak));
        let screen = Screen { displays, watched };
        screen.refresh();
        Ok(screen)
    }

    /// The surfaces that hold the picture now.
    fn surfaces(&self) -> Vec<Surface> {
        autoreleasepool(|_| {
            self.displays
                .iter()
                .filter_map(|display| object(display, sel!(framebufferSurface)).ok())
                .filter(|surface| {
                    // SAFETY: a live object.
                    unsafe { CFGetTypeID(Retained::as_ptr(surface).cast()) == IOSurfaceGetTypeID() }
                })
                .map(Surface)
                .collect()
        })
    }

    /// Gives the watcher the surfaces in use, should they have been replaced.
    /// False if there is no picture.
    fn refresh(&self) -> bool {
        let now = self.surfaces();
        let any = !now.is_empty();
        let mut watched = lock(&self.watched);
        if !now
            .iter()
            .map(Surface::id)
            .eq(watched.surfaces.iter().map(Surface::id))
        {
            watched.surfaces = now;
            watched.changed = Instant::now();
        }
        any
    }

    /// A copy of the picture as it is now.
    pub fn copy(&self) -> Result<Pixels, String> {
        autoreleasepool(|_| {
            let surfaces = self.surfaces();
            let surface = surfaces.first().ok_or("there is no picture")?;
            copy(surface.pointer())
        })
    }

    /// When the watcher last saw the picture change.
    fn changed(&self) -> Instant {
        lock(&self.watched).changed
    }
}

/// Copies an IOSurface's pixels out. The lock is held only for the copy: held
/// often, it holds up the simulator's drawing.
fn copy(surface: *const c_void) -> Result<Pixels, String> {
    let key = sys::string("IOSurfaceColorSpace")?;
    // SAFETY: the caller passes a live IOSurface. It is read while locked, for
    // exactly the rows and row length it reports.
    unsafe {
        if IOSurfaceGetBytesPerElement(surface) != 4 {
            return Err("the screen's pixels are not four bytes each".into());
        }
        if IOSurfaceLock(surface, LOCK_READ_ONLY, std::ptr::null_mut()) != 0 {
            return Err("could not read the screen".into());
        }
        let base = IOSurfaceGetBaseAddress(surface);
        let (width, height) = (IOSurfaceGetWidth(surface), IOSurfaceGetHeight(surface));
        let row = IOSurfaceGetBytesPerRow(surface);
        let bytes =
            (!base.is_null()).then(|| std::slice::from_raw_parts(base, row * height).to_vec());
        IOSurfaceUnlock(surface, LOCK_READ_ONLY, std::ptr::null_mut());
        Ok(Pixels {
            width,
            height,
            row,
            bytes: bytes.ok_or("the screen has no pixels")?,
            space: IOSurfaceCopyValue(surface, Retained::as_ptr(&key).cast()),
        })
    }
}

/// What a property that holds an object holds.
fn object(of: &AnyObject, property: Sel) -> Result<Retained<AnyObject>, String> {
    sys::need(of, property)?;
    // SAFETY: the method is there, takes nothing and returns an object. These
    // are proxies for another process, so it is sent by name.
    let value: Option<Retained<AnyObject>> = unsafe { msg_send![of, performSelector: property] };
    value.ok_or_else(|| format!("the simulator has no {}", property.name().to_string_lossy()))
}

/// What has been done to the simulator lately.
#[derive(Debug, Clone, Copy, Default)]
pub struct History {
    /// When the last touch ended, unless something else has been done since.
    pub lifted: Option<Instant>,
    /// When the last command that may have changed the screen ended.
    pub acted: Option<Instant>,
}

/// From when a still picture counts towards putting a finger down. A change that
/// was just asked for may not have begun, so stillness seen before then is no
/// sign of it being over.
fn counts_from(history: History, asked: Instant, swipe: bool) -> Option<Instant> {
    match history.lifted {
        Some(lifted) if swipe => Some(lifted + PUSH_START),
        _ => history.acted.map(|acted| asked.min(acted + PUSH_START)),
    }
}

/// Whether the picture, last changed at `changed`, has been still long enough.
fn is_still(changed: Instant, from: Option<Instant>, now: Instant) -> bool {
    let since = from.map_or(changed, |from| from.max(changed));
    now.saturating_duration_since(since) >= STILL
}

/// Returns when `points` can be put down.
pub fn settle(screen: Option<&Screen>, history: History, points: &[Point]) {
    let asked = Instant::now();
    if hurried(history.lifted.map(|at| at.elapsed()), points) {
        return;
    }
    let since_lift = |wait: Duration| {
        if let Some(lifted) = history.lifted {
            sleep(wait.saturating_sub(lifted.elapsed()));
        }
    };
    let Some(screen) = screen.filter(|screen| screen.refresh()) else {
        since_lift(BLIND);
        return;
    };
    let swipe = moves(points);
    if swipe {
        since_lift(PUSH_START);
    }
    let from = counts_from(history, asked, swipe);
    let start = Instant::now();
    while !is_still(screen.changed(), from, Instant::now())
        && start.elapsed() < GIVE_UP
        && !crate::stopping()
    {
        sleep(LOOK_EVERY);
    }
}

/// Returns when what was last asked for has stopped moving, so that what is read
/// next is one screen and not two sliding over each other.
pub fn still(screen: Option<&Screen>, history: History) {
    let Some(screen) = screen.filter(|screen| screen.refresh()) else {
        if let Some(acted) = history.acted {
            sleep(BLIND.saturating_sub(acted.elapsed()));
        }
        return;
    };
    let from = history.acted.map(|acted| acted + PUSH_START);
    if let Some(from) = from {
        sleep(from.saturating_duration_since(Instant::now()));
    }
    let start = Instant::now();
    while !is_still(screen.changed(), from, Instant::now())
        && start.elapsed() < GIVE_UP
        && !crate::stopping()
    {
        sleep(LOOK_EVERY);
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn tap(x: f64, y: f64) -> [Point; 2] {
        [Point { x, y, ms: 0.0 }, Point { x, y, ms: 50.0 }]
    }

    #[test]
    fn only_a_tap_right_after_a_lift_goes_at_once() {
        let soon = Some(Duration::from_millis(20));
        assert!(hurried(soon, &tap(0.5, 0.5)));
        assert!(!hurried(Some(Duration::from_millis(700)), &tap(0.5, 0.5)));
        assert!(!hurried(None, &tap(0.5, 0.5)));
        let swipe = [tap(0.5, 0.5)[0], tap(0.5, 0.2)[1]];
        assert!(moves(&swipe));
        assert!(!hurried(soon, &swipe));
    }

    #[test]
    fn a_long_still_picture_costs_nothing_but_a_fresh_change_is_waited_out() {
        let ms = Duration::from_millis;
        let start = Instant::now();
        let at = |t| start + ms(t);
        let still = |changed, history, asked, swipe, now| {
            is_still(at(changed), counts_from(history, at(asked), swipe), at(now))
        };
        let tapped = History {
            lifted: Some(at(1_000)),
            acted: Some(at(1_000)),
        };
        // Nothing done yet, or long ago: no wait on a still screen.
        assert!(still(0, History::default(), 5_000, false, 5_000));
        assert!(still(0, tapped, 5_000, false, 5_000));
        assert!(still(0, tapped, 5_000, true, 5_000));
        // A changing screen is waited out.
        assert!(!still(4_950, tapped, 5_000, false, 5_000));
        assert!(still(4_950, tapped, 5_000, false, 5_100));
        // Soon after a touch, a tap watches for a while from when it was asked
        // for, and a swipe from when a push would have begun.
        assert!(!still(0, tapped, 1_400, false, 1_540));
        assert!(still(0, tapped, 1_400, false, 1_550));
        assert!(!still(0, tapped, 1_400, true, 1_840));
        assert!(still(0, tapped, 1_400, true, 1_850));
        // After Home or a launch there is no such floor for a swipe.
        let launched = History {
            lifted: None,
            acted: Some(at(1_000)),
        };
        assert!(still(0, launched, 1_100, true, 1_250));
    }
}
