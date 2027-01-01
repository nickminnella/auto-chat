//! Writing what is on the screen to a JPEG file, with Apple's public CoreGraphics
//! and ImageIO. The picture is the framebuffer's IOSurface.

use std::ffi::{c_char, c_void};
use std::os::unix::ffi::OsStrExt;
use std::path::Path;
use std::ptr;

/// Of 1.0. Enough to read small text by.
const QUALITY: f64 = 0.8;
/// kCGImageAlphaNoneSkipFirst with kCGBitmapByteOrder32Little: bytes B, G, R, unused.
const BGRX: u32 = 6 | (2 << 12);
const UTF8: u32 = 0x0800_0100;
const NUMBER_DOUBLE: isize = 13;

type Ref = *const c_void;

#[link(name = "CoreFoundation", kind = "framework")]
extern "C" {
    static kCFTypeDictionaryKeyCallBacks: [u8; 0];
    static kCFTypeDictionaryValueCallBacks: [u8; 0];
    fn CFRelease(object: Ref);
    fn CFStringCreateWithCString(allocator: Ref, text: *const c_char, encoding: u32) -> Ref;
    fn CFURLCreateFromFileSystemRepresentation(
        allocator: Ref,
        path: *const u8,
        length: isize,
        is_directory: u8,
    ) -> Ref;
    fn CFNumberCreate(allocator: Ref, kind: isize, value: *const c_void) -> Ref;
    fn CFDictionaryCreate(
        allocator: Ref,
        keys: *const Ref,
        values: *const Ref,
        count: isize,
        key_callbacks: *const c_void,
        value_callbacks: *const c_void,
    ) -> Ref;
}

#[link(name = "CoreGraphics", kind = "framework")]
extern "C" {
    fn CGColorSpaceCreateDeviceRGB() -> Ref;
    fn CGColorSpaceCreateWithPropertyList(list: Ref) -> Ref;
    fn CGDataProviderCreateWithData(
        info: *mut c_void,
        data: *const c_void,
        size: usize,
        release: Ref,
    ) -> Ref;
    fn CGImageCreate(
        width: usize,
        height: usize,
        bits_per_component: usize,
        bits_per_pixel: usize,
        bytes_per_row: usize,
        space: Ref,
        info: u32,
        provider: Ref,
        decode: *const f64,
        interpolate: bool,
        intent: i32,
    ) -> Ref;
}

#[link(name = "ImageIO", kind = "framework")]
extern "C" {
    static kCGImageDestinationLossyCompressionQuality: Ref;
    fn CGImageDestinationCreateWithURL(url: Ref, kind: Ref, count: usize, options: Ref) -> Ref;
    fn CGImageDestinationAddImage(destination: Ref, image: Ref, properties: Ref);
    fn CGImageDestinationFinalize(destination: Ref) -> bool;
}

/// A copy of a screen's pixels.
pub struct Pixels {
    pub width: usize,
    pub height: usize,
    pub row: usize,
    /// `height` rows of `row` bytes, four to a pixel: B, G, R and one unused.
    pub bytes: Vec<u8>,
    /// The colour space the surface names, as a property list, or null. Retained.
    pub space: Ref,
}

impl Drop for Pixels {
    fn drop(&mut self) {
        release(self.space);
    }
}

/// Something CoreFoundation made, released when dropped.
struct Made(Ref);

impl Made {
    fn new(object: Ref, what: &str) -> Result<Self, String> {
        if object.is_null() {
            Err(format!("could not make {what}"))
        } else {
            Ok(Made(object))
        }
    }
}

impl Drop for Made {
    fn drop(&mut self) {
        release(self.0);
    }
}

fn release(object: Ref) {
    if !object.is_null() {
        // SAFETY: only called for references this file owns, once each.
        unsafe { CFRelease(object) }
    }
}

/// Writes `pixels` to `path` as a JPEG. The file appears whole or not at all.
pub fn write_jpeg(pixels: &Pixels, path: &Path) -> Result<(), String> {
    let length = pixels.row.checked_mul(pixels.height);
    if pixels.width == 0 || pixels.row < pixels.width * 4 || length != Some(pixels.bytes.len()) {
        return Err("the screen's picture is not the shape expected".into());
    }
    let mut part = path.as_os_str().to_owned();
    part.push(".part");
    let part = Path::new(&part);
    encode(pixels, part)?;
    std::fs::rename(part, path).map_err(|why| {
        let _ = std::fs::remove_file(part);
        format!("could not write {}: {why}", path.display())
    })
}

fn encode(pixels: &Pixels, path: &Path) -> Result<(), String> {
    let name = path.as_os_str().as_bytes();
    // SAFETY: each call is given live objects and buffers of the lengths it is
    // told. `pixels.bytes` outlives the provider and the image, which are
    // released before this returns.
    unsafe {
        let named = (!pixels.space.is_null())
            .then(|| CGColorSpaceCreateWithPropertyList(pixels.space))
            .filter(|space| !space.is_null());
        let space = Made::new(
            named.unwrap_or_else(|| CGColorSpaceCreateDeviceRGB()),
            "a colour space",
        )?;
        let provider = Made::new(
            CGDataProviderCreateWithData(
                ptr::null_mut(),
                pixels.bytes.as_ptr().cast(),
                pixels.bytes.len(),
                ptr::null(),
            ),
            "an image source",
        )?;
        let image = Made::new(
            CGImageCreate(
                pixels.width,
                pixels.height,
                8,
                32,
                pixels.row,
                space.0,
                BGRX,
                provider.0,
                ptr::null(),
                false,
                0,
            ),
            "an image",
        )?;
        let url = Made::new(
            CFURLCreateFromFileSystemRepresentation(
                ptr::null(),
                name.as_ptr(),
                name.len() as isize,
                0,
            ),
            "a file address",
        )?;
        let kind = Made::new(
            CFStringCreateWithCString(ptr::null(), c"public.jpeg".as_ptr(), UTF8),
            "the type name",
        )?;
        let quality = Made::new(
            CFNumberCreate(ptr::null(), NUMBER_DOUBLE, ptr::from_ref(&QUALITY).cast()),
            "a number",
        )?;
        let keys = [kCGImageDestinationLossyCompressionQuality];
        let values = [quality.0];
        let options = Made::new(
            CFDictionaryCreate(
                ptr::null(),
                keys.as_ptr(),
                values.as_ptr(),
                1,
                ptr::addr_of!(kCFTypeDictionaryKeyCallBacks).cast(),
                ptr::addr_of!(kCFTypeDictionaryValueCallBacks).cast(),
            ),
            "the options",
        )?;
        let destination = Made::new(
            CGImageDestinationCreateWithURL(url.0, kind.0, 1, ptr::null()),
            "the file",
        )?;
        CGImageDestinationAddImage(destination.0, image.0, options.0);
        if !CGImageDestinationFinalize(destination.0) {
            return Err("could not write the picture".into());
        }
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn writes_a_jpeg_and_refuses_a_wrong_shape() {
        let path = std::env::temp_dir().join(format!("sim-picture-{}.jpg", std::process::id()));
        let mut pixels = Pixels {
            width: 4,
            height: 2,
            row: 16,
            bytes: vec![128; 32],
            space: ptr::null(),
        };
        write_jpeg(&pixels, &path).unwrap();
        assert!(std::fs::read(&path)
            .unwrap()
            .starts_with(&[0xFF, 0xD8, 0xFF]));
        std::fs::remove_file(&path).unwrap();
        pixels.bytes.pop();
        assert!(write_jpeg(&pixels, &path).is_err());
        assert!(!path.exists());
    }
}
