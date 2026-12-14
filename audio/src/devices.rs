//! macOS device inventory and change notifications.
//! SPDX-License-Identifier: MIT

use std::ffi::{CStr, c_char, c_void};
use std::ptr;
use std::sync::atomic::{AtomicBool, Ordering};

const SYSTEM: u32 = 1;
const GLOBAL: [u8; 4] = *b"glob";
const UTF8: u32 = 0x0800_0100;
const WATCH: [[u8; 4]; 3] = [*b"dev#", *b"dOut", *b"dIn "];
static CHANGED: AtomicBool = AtomicBool::new(true);

#[repr(C)]
struct Address {
    selector: u32,
    scope: u32,
    element: u32,
}

impl Address {
    fn new(selector: [u8; 4], scope: [u8; 4]) -> Self {
        Self {
            selector: u32::from_be_bytes(selector),
            scope: u32::from_be_bytes(scope),
            element: 0,
        }
    }
}

type Listener = extern "C" fn(u32, u32, *const Address, *mut c_void) -> i32;

#[link(name = "CoreAudio", kind = "framework")]
unsafe extern "C" {
    fn AudioObjectGetPropertyDataSize(
        id: u32,
        address: *const Address,
        qualifier_size: u32,
        qualifier: *const c_void,
        size: *mut u32,
    ) -> i32;
    fn AudioObjectGetPropertyData(
        id: u32,
        address: *const Address,
        qualifier_size: u32,
        qualifier: *const c_void,
        size: *mut u32,
        data: *mut c_void,
    ) -> i32;
    fn AudioObjectAddPropertyListener(
        id: u32,
        address: *const Address,
        listener: Listener,
        user: *mut c_void,
    ) -> i32;
    fn AudioObjectRemovePropertyListener(
        id: u32,
        address: *const Address,
        listener: Listener,
        user: *mut c_void,
    ) -> i32;
}

#[link(name = "CoreFoundation", kind = "framework")]
unsafe extern "C" {
    fn CFStringCreateWithBytes(
        allocator: *const c_void,
        bytes: *const u8,
        length: isize,
        encoding: u32,
        external: u8,
    ) -> *const c_void;
    fn CFStringGetLength(string: *const c_void) -> isize;
    fn CFStringGetMaximumSizeForEncoding(length: isize, encoding: u32) -> isize;
    fn CFStringGetCString(
        string: *const c_void,
        out: *mut c_char,
        length: isize,
        encoding: u32,
    ) -> u8;
    fn CFRelease(object: *const c_void);
}

pub(super) struct CfString(pub(super) *const c_void);

impl CfString {
    pub(super) fn new(value: &str) -> Option<Self> {
        let string = unsafe {
            CFStringCreateWithBytes(ptr::null(), value.as_ptr(), value.len() as isize, UTF8, 0)
        };
        (!string.is_null()).then(|| Self(string))
    }

    fn to_string(&self) -> Option<String> {
        let length = unsafe { CFStringGetLength(self.0) };
        let size = unsafe { CFStringGetMaximumSizeForEncoding(length, UTF8) };
        if !(0..=65_536).contains(&size) {
            return None;
        }
        let mut bytes = vec![0u8; size as usize + 1];
        let ok = unsafe { CFStringGetCString(self.0, bytes.as_mut_ptr().cast(), size + 1, UTF8) };
        (ok != 0).then(|| {
            CStr::from_bytes_until_nul(&bytes)
                .ok()?
                .to_str()
                .ok()
                .map(str::to_owned)
        })?
    }
}

impl Drop for CfString {
    fn drop(&mut self) {
        unsafe { CFRelease(self.0) };
    }
}

fn property_size(id: u32, address: &Address) -> Option<u32> {
    let mut size = 0;
    let status = unsafe { AudioObjectGetPropertyDataSize(id, address, 0, ptr::null(), &mut size) };
    (status == 0).then_some(size)
}

fn property<T>(id: u32, address: &Address, values: &mut [T]) -> Option<usize> {
    let mut bytes = u32::try_from(size_of_val(values)).ok()?;
    let status = unsafe {
        AudioObjectGetPropertyData(
            id,
            address,
            0,
            ptr::null(),
            &mut bytes,
            values.as_mut_ptr().cast(),
        )
    };
    (status == 0 && bytes as usize <= size_of_val(values) && bytes as usize % size_of::<T>() == 0)
        .then(|| bytes as usize / size_of::<T>())
}

fn string_property(id: u32, selector: [u8; 4]) -> Option<String> {
    let mut value = [ptr::null::<c_void>()];
    if property(id, &Address::new(selector, GLOBAL), &mut value)? == 1 && !value[0].is_null() {
        // The HAL transfers ownership of these CFString properties to the caller.
        CfString(value[0]).to_string()
    } else {
        None
    }
}

#[derive(Clone, Copy, Debug, Eq, Ord, PartialEq, PartialOrd)]
pub(super) enum Direction {
    Output,
    Input,
}

impl Direction {
    pub(super) fn code(self) -> u8 {
        match self {
            Self::Output => 0,
            Self::Input => 1,
        }
    }

    fn scope(self) -> [u8; 4] {
        match self {
            Self::Output => *b"outp",
            Self::Input => *b"inpt",
        }
    }
}

#[derive(Clone, Debug, Eq, PartialEq)]
pub(super) struct Device {
    pub id: u64,
    pub direction: Direction,
    pub name: String,
    pub uid: String,
    pub object: u32,
}

// Stable across HAL object IDs, reconnects, name changes and VM restarts. The
// service only accepts hashes from its current inventory; they are never HAL IDs.
fn device_id(uid: &str) -> u64 {
    uid.bytes()
        .fold(0xcbf29ce484222325u64, |hash, byte| {
            (hash ^ u64::from(byte)).wrapping_mul(0x100000001b3)
        })
        .max(1)
}

pub(super) fn inventory() -> Option<Vec<Device>> {
    let address = Address::new(*b"dev#", GLOBAL);
    let size = property_size(SYSTEM, &address)? as usize;
    if size == 0 {
        return Some(Vec::new());
    }
    let mut objects = vec![0u32; size / size_of::<u32>()];
    let n = property(SYSTEM, &address, &mut objects)?;
    objects.truncate(n);
    let mut devices = Vec::new();
    for object in objects {
        let Some(uid) = string_property(object, *b"uid ") else {
            continue;
        };
        let Some(name) = string_property(object, *b"lnam") else {
            continue;
        };
        for direction in [Direction::Output, Direction::Input] {
            if property_size(object, &Address::new(*b"stm#", direction.scope())).unwrap_or(0) == 0 {
                continue;
            }
            devices.push(Device {
                id: device_id(&uid),
                direction,
                name: name.clone(),
                uid: uid.clone(),
                object,
            });
        }
    }
    devices.sort_by(|a, b| (a.id, a.direction, &a.uid).cmp(&(b.id, b.direction, &b.uid)));
    devices.dedup_by_key(|d| (d.id, d.direction));
    for (direction, selector) in [(Direction::Output, *b"dOut"), (Direction::Input, *b"dIn ")] {
        let mut default = [0];
        if property(SYSTEM, &Address::new(selector, GLOBAL), &mut default) != Some(1) {
            continue;
        }
        if let Some(device) = devices
            .iter()
            .find(|d| d.direction == direction && d.object == default[0])
        {
            devices.push(Device {
                id: 0,
                name: "Mac System Default".into(),
                ..device.clone()
            });
        }
    }
    Some(devices)
}

extern "C" fn changed(_: u32, _: u32, _: *const Address, _: *mut c_void) -> i32 {
    CHANGED.store(true, Ordering::Relaxed);
    0
}

pub(super) struct Watch;
impl Watch {
    pub(super) fn new() -> Self {
        for selector in WATCH {
            unsafe {
                AudioObjectAddPropertyListener(
                    SYSTEM,
                    &Address::new(selector, GLOBAL),
                    changed,
                    ptr::null_mut(),
                )
            };
        }
        Self
    }

    pub(super) fn changed(&self) -> bool {
        CHANGED.swap(false, Ordering::Relaxed)
    }
}

impl Drop for Watch {
    fn drop(&mut self) {
        for selector in WATCH {
            unsafe {
                AudioObjectRemovePropertyListener(
                    SYSTEM,
                    &Address::new(selector, GLOBAL),
                    changed,
                    ptr::null_mut(),
                )
            };
        }
    }
}
