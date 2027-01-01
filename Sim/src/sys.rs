//! Loading Apple's frameworks at run time and talking to their objects, without
//! crashing when something is not there.

use std::ffi::{c_char, c_void, CStr, CString};

use objc2::msg_send;
use objc2::rc::Retained;
use objc2::runtime::{AnyClass, AnyObject, Sel};
use objc2::{Encode, Encoding};

#[link(name = "Foundation", kind = "framework")]
extern "C" {}

#[repr(C)]
#[derive(Debug, Clone, Copy, Default)]
pub struct CGPoint {
    pub x: f64,
    pub y: f64,
}

#[repr(C)]
#[derive(Debug, Clone, Copy, Default)]
pub struct CGSize {
    pub width: f64,
    pub height: f64,
}

#[repr(C)]
#[derive(Debug, Clone, Copy, Default)]
pub struct CGRect {
    pub origin: CGPoint,
    pub size: CGSize,
}

// SAFETY: these match the C layouts and the runtime's names for them.
unsafe impl Encode for CGPoint {
    const ENCODING: Encoding = Encoding::Struct("CGPoint", &[f64::ENCODING, f64::ENCODING]);
}
unsafe impl Encode for CGSize {
    const ENCODING: Encoding = Encoding::Struct("CGSize", &[f64::ENCODING, f64::ENCODING]);
}
unsafe impl Encode for CGRect {
    const ENCODING: Encoding = Encoding::Struct("CGRect", &[CGPoint::ENCODING, CGSize::ENCODING]);
}

/// An opened framework.
pub struct Library(*mut c_void);

impl Library {
    pub fn open(path: &str) -> Result<Self, String> {
        let name = CString::new(path).map_err(|_| format!("{path:?} is not a path"))?;
        // SAFETY: `name` is a C string; loading Apple's frameworks runs only their initialisers.
        let handle = unsafe { libc::dlopen(name.as_ptr(), libc::RTLD_NOW | libc::RTLD_GLOBAL) };
        if handle.is_null() {
            return Err(format!("could not load {path}: {}", loader_error()));
        }
        Ok(Library(handle))
    }

    /// The address of a C function.
    pub fn symbol(&self, name: &CStr) -> Result<*mut c_void, String> {
        // SAFETY: the handle came from dlopen and is never closed.
        let address = unsafe { libc::dlsym(self.0, name.as_ptr()) };
        if address.is_null() {
            return Err(format!(
                "this Xcode has no function {}",
                name.to_string_lossy()
            ));
        }
        Ok(address)
    }
}

fn loader_error() -> String {
    // SAFETY: dlerror returns null or a C string that is valid until the next call.
    unsafe {
        let why: *const c_char = libc::dlerror();
        if why.is_null() {
            "unknown reason".into()
        } else {
            CStr::from_ptr(why).to_string_lossy().into_owned()
        }
    }
}

pub fn class(name: &CStr) -> Result<&'static AnyClass, String> {
    AnyClass::get(name).ok_or_else(|| format!("this Xcode has no class {}", name.to_string_lossy()))
}

/// Errors unless `object` has the method, so a message can't raise an exception.
/// A class is an object too, for its class methods.
pub fn need(object: &AnyObject, method: Sel) -> Result<(), String> {
    // SAFETY: every object we meet descends from NSObject.
    let answers: bool = unsafe { msg_send![object, respondsToSelector: method] };
    if answers {
        Ok(())
    } else {
        Err(format!(
            "{} has no method {}",
            object.class().name().to_string_lossy(),
            method.name().to_string_lossy()
        ))
    }
}

pub fn need_class(class: &'static AnyClass, method: Sel) -> Result<(), String> {
    if class.metaclass().instance_method(method).is_some() {
        Ok(())
    } else {
        Err(format!(
            "{} has no class method {}",
            class.name().to_string_lossy(),
            method.name().to_string_lossy()
        ))
    }
}

pub fn string(text: &str) -> Result<Retained<AnyObject>, String> {
    let text = CString::new(text).map_err(|_| "text holds a NUL byte".to_string())?;
    let class = class(c"NSString")?;
    // SAFETY: a valid UTF-8 C string.
    let made: Option<Retained<AnyObject>> =
        unsafe { msg_send![class, stringWithUTF8String: text.as_ptr()] };
    made.ok_or_else(|| "could not make a string".into())
}

pub fn is_kind(object: &AnyObject, name: &CStr) -> bool {
    let Some(class) = AnyClass::get(name) else {
        return false;
    };
    // SAFETY: isKindOfClass: takes a class and returns a BOOL.
    unsafe { msg_send![object, isKindOfClass: class] }
}

/// The text of an NSString, or "" for anything else.
pub fn text(object: Option<&AnyObject>) -> String {
    let Some(object) = object.filter(|object| is_kind(object, c"NSString")) else {
        return String::new();
    };
    // SAFETY: UTF8String is a C string that lives as long as the autorelease pool.
    unsafe {
        let bytes: *const c_char = msg_send![object, UTF8String];
        if bytes.is_null() {
            String::new()
        } else {
            CStr::from_ptr(bytes).to_string_lossy().into_owned()
        }
    }
}

/// The members of an NSArray, or nothing for anything else.
pub fn array(object: Option<&AnyObject>) -> Vec<Retained<AnyObject>> {
    let Some(object) = object.filter(|object| is_kind(object, c"NSArray")) else {
        return Vec::new();
    };
    // SAFETY: plain NSArray accessors, indexed within its count.
    unsafe {
        let count: usize = msg_send![object, count];
        (0..count)
            .map(|index| msg_send![object, objectAtIndex: index])
            .collect()
    }
}

/// The message of an NSError.
pub fn describe(error: *mut AnyObject) -> String {
    // SAFETY: the caller passes nil or an NSError.
    let Some(error) = (unsafe { error.as_ref() }) else {
        return "no reason given".into();
    };
    // SAFETY: localizedDescription returns a string.
    let why: Option<Retained<AnyObject>> = unsafe { msg_send![error, localizedDescription] };
    text(why.as_deref())
}
