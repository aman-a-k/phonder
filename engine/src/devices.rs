//! Finding phones and keeping a connection to each.

use std::collections::{HashMap, HashSet};
use std::path::Path;
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

use mtp_rs::virtual_device::{register_virtual_device, VirtualDeviceConfig, VirtualStorageConfig};
use mtp_rs::{DeviceEvent, Error, MtpDevice, MtpDeviceInfo, Storage, StorageId, UsbSpeed};
use nusb::MaybeFuture;
use serde_json::{json, Value};
use tokio::sync::Semaphore;

use crate::{Engine, Fail, Outcome};

const POLL: Duration = Duration::from_millis(1200);
/// How long a device may be missing from the bus before it counts as unplugged.
const GONE_AFTER: Duration = Duration::from_millis(2500);

/// USB vendors of Android phones, used to notice a phone that is plugged in but only charging.
/// Vendors that mostly make other USB gear (Lenovo, ASUS) are left out on purpose.
const PHONE_VENDORS: &[(u16, &str)] = &[
    (0x2d95, "vivo"),
    (0x04e8, "Samsung"),
    (0x18d1, "Google"),
    (0x2717, "Xiaomi"),
    (0x22d9, "OPPO"),
    (0x2a70, "OnePlus"),
    (0x12d1, "Huawei"),
    (0x339b, "Honor"),
    (0x22b8, "Motorola"),
    (0x0fce, "Sony"),
    (0x2e04, "Nokia"),
    (0x0bb4, "HTC"),
    (0x19d2, "ZTE"),
    (0x1bbb, "TCL"),
];

pub struct Phone {
    pub id: String,
    pub mtp: MtpDevice,
    /// Copies run one at a time: the cable is the bottleneck, so running two only slows both.
    pub transfers: Semaphore,
    storages: Mutex<Vec<Arc<Storage>>>,
    described: Value,
}

impl Phone {
    pub fn storage(&self, id: u64) -> Outcome<Arc<Storage>> {
        self.storages
            .lock()
            .unwrap()
            .iter()
            .find(|s| s.id() == StorageId(id))
            .cloned()
            .ok_or_else(|| Fail::new("missing", "That storage is no longer available."))
    }

    /// Asks the phone for its storages. The list is empty while the phone is locked or the
    /// person hasn't allowed access yet.
    pub async fn refresh(&self) -> Outcome<Vec<Arc<Storage>>> {
        let found: Vec<_> = self.mtp.storages().await?.into_iter().map(Arc::new).collect();
        *self.storages.lock().unwrap() = found.clone();
        Ok(found)
    }

    pub fn describe(&self) -> Value {
        let storages = self.storages.lock().unwrap();
        let mut value = self.described.clone();
        value["state"] = json!(if storages.is_empty() { "locked" } else { "ready" });
        value["storages"] = storages
            .iter()
            .map(|s| {
                let i = s.info();
                json!({
                    "id": s.id().0,
                    "name": if i.description.is_empty() { "Storage" } else { &i.description },
                    "capacity": i.total_capacity,
                    "free": i.free_space,
                    "writable": i.is_writable,
                    "removable": matches!(i.storage_type, mtp_rs::StorageType::RemovableRam),
                })
            })
            .collect();
        value
    }
}

fn phone_id(info: &MtpDeviceInfo) -> String {
    match info.serial_number.as_deref() {
        Some(s) if !s.is_empty() => format!("{:04x}-{s}", info.vendor_id),
        _ => format!("usb-{:x}", info.location_id),
    }
}

fn display_name(manufacturer: &str, model: &str) -> String {
    let (maker, model) = (manufacturer.trim(), model.trim());
    if model.is_empty() {
        return if maker.is_empty() { "Android phone".into() } else { maker.into() };
    }
    if maker.is_empty() || model.to_lowercase().starts_with(&maker.to_lowercase()) {
        model.into()
    } else {
        format!("{maker} {model}")
    }
}

fn speed(info: &MtpDeviceInfo) -> Option<&'static str> {
    match info.speed? {
        UsbSpeed::Low | UsbSpeed::Full => Some("USB 1.1 (12 Mbit/s)"),
        UsbSpeed::High => Some("USB 2.0 (480 Mbit/s)"),
        UsbSpeed::Super => Some("USB 3 (5 Gbit/s)"),
        UsbSpeed::SuperPlus => Some("USB 3 (10 Gbit/s)"),
        _ => None,
    }
}

pub async fn connect(info: &MtpDeviceInfo) -> Result<Phone, Error> {
    let mtp = MtpDevice::open_by_location(info.location_id).await?;
    let id = phone_id(info);
    let (about, can) = (mtp.device_info().clone(), *mtp.capabilities());
    let described = json!({
        "id": id,
        "name": display_name(&about.manufacturer, &about.model),
        "maker": about.manufacturer,
        "model": about.model,
        "serial": about.serial_number,
        "version": about.device_version,
        "speed": speed(info),
        "can": {
            "write": can.can_upload,
            "delete": can.can_delete,
            "rename": can.can_rename,
        },
    });
    Ok(Phone {
        id,
        mtp,
        transfers: Semaphore::new(1),
        storages: Mutex::default(),
        described,
    })
}

/// Shows a folder on this computer as a phone, for trying the app out and for its tests.
pub fn register_demo(serial: &str, dir: &Path, watch_folder: bool) -> MtpDeviceInfo {
    let storage = |name: &str, folder: &str, gigabytes: u64| VirtualStorageConfig {
        description: name.into(),
        capacity: gigabytes * 1_000_000_000,
        backing_dir: dir.join(folder),
        read_only: false,
    };
    let mut storages = vec![storage("Internal shared storage", "internal", 256)];
    if dir.join("sdcard").is_dir() {
        storages.push(storage("SD card", "sdcard", 64));
    }
    let minutes = chrono::Local::now().offset().local_minus_utc() / 60;
    register_virtual_device(&VirtualDeviceConfig {
        manufacturer: "vivo".into(),
        model: "V40 Pro".into(),
        serial: serial.into(),
        storages,
        watch_backing_dirs: watch_folder,
        utc_offset: mtp_rs::UtcOffset::from_minutes(minutes as i16)
            .unwrap_or(mtp_rs::UtcOffset::UTC),
        ..Default::default()
    })
}

/// Phones on the bus that don't offer file transfer, by maker. They are set to charge only.
fn charging_phones(mtp: &[MtpDeviceInfo]) -> Vec<&'static str> {
    let Ok(all) = nusb::list_devices().wait() else { return Vec::new() };
    let offered: HashSet<u16> = mtp.iter().map(|d| d.vendor_id).collect();
    let mut makers: Vec<_> = all
        .filter_map(|d| PHONE_VENDORS.iter().find(|(v, _)| *v == d.vendor_id()))
        .filter(|(v, _)| !offered.contains(v))
        .map(|(_, name)| *name)
        .collect();
    makers.dedup();
    makers
}

/// macOS starts a camera helper that grabs every phone the moment it is plugged in, and nothing
/// else can open the phone until it lets go. It restarts by itself whenever a camera app needs it.
#[cfg(target_os = "macos")]
async fn release_phone() {
    for helper in ["ptpcamerad", "mscamerad-xpc"] {
        let _ = tokio::process::Command::new("/usr/bin/pkill")
            .args(["-9", "-x", helper])
            .output()
            .await;
    }
}

#[cfg(not(target_os = "macos"))]
async fn release_phone() {}

/// The app that holds the phone, as macOS records it.
#[cfg(target_os = "macos")]
async fn holder() -> Option<String> {
    let out = tokio::process::Command::new("/usr/sbin/ioreg")
        .args(["-p", "IOService", "-l", "-w0", "-r", "-c", "IOUSBHostInterface"])
        .output()
        .await
        .ok()?;
    parse_holder(&String::from_utf8_lossy(&out.stdout))
}

#[cfg(not(target_os = "macos"))]
async fn holder() -> Option<String> {
    None
}

/// Reads `"UsbExclusiveOwner" = "pid 1234, Some App"`.
#[cfg_attr(not(target_os = "macos"), allow(dead_code))]
fn parse_holder(ioreg: &str) -> Option<String> {
    let me = format!("pid {},", std::process::id());
    ioreg
        .lines()
        .filter_map(|l| l.split_once("\"UsbExclusiveOwner\" = \"").map(|(_, r)| r))
        .filter(|r| r.starts_with("pid ") && !r.starts_with(&me))
        .find_map(|r| {
            let (_, name) = r.split_once(", ")?;
            Some(name.trim_end_matches('"').to_owned())
        })
}

/// Opens a phone, taking it back from the macOS camera helper if needed.
async fn open(info: &MtpDeviceInfo) -> Result<Phone, Error> {
    let mut last = Error::ExclusiveAccess;
    for attempt in 0..12 {
        match connect(info).await {
            Ok(phone) => return Ok(phone),
            Err(e @ (Error::ExclusiveAccess | Error::Busy)) => {
                last = e;
                release_phone().await;
                tokio::time::sleep(Duration::from_millis(40 + attempt * 30)).await;
            }
            Err(e) => return Err(e),
        }
    }
    Err(last)
}

impl Engine {
    pub(crate) fn drop_phone(&self, id: &str) {
        if self.phones.lock().unwrap().remove(id).is_some() {
            self.emit(json!({ "event": "gone", "phone": id }));
        }
    }

    /// Connects a simulated phone straight away. For tests, which don't run the watcher.
    pub async fn attach_simulated(self: &Arc<Self>, serial: &str, dir: &Path) -> Value {
        // Watching the folder would make the simulator mistake its own moves for outside changes.
        let info = register_demo(serial, dir, false);
        let phone = connect(&info).await.expect("a simulated phone always opens");
        phone.refresh().await.expect("a simulated phone always has storage");
        self.add_phone(phone).describe()
    }

    pub(crate) fn add_phone(self: &Arc<Self>, phone: Phone) -> Arc<Phone> {
        let phone = Arc::new(phone);
        self.phones.lock().unwrap().insert(phone.id.clone(), phone.clone());
        self.emit(json!({ "event": "phone", "phone": phone.describe() }));
        tokio::spawn(follow(self.clone(), Arc::downgrade(&phone)));
        phone
    }
}

/// Reports what changes on the phone itself, such as a photo being taken.
async fn follow(engine: Arc<Engine>, phone: std::sync::Weak<Phone>) {
    let mut failures = 0;
    loop {
        let Some((id, mtp)) = phone.upgrade().map(|p| (p.id.clone(), p.mtp.clone())) else {
            return;
        };
        let still_open = |e: &Engine| e.phones.lock().unwrap().contains_key(&id);
        // The wait is bounded so that a phone that was ejected isn't kept open by this task.
        let event = tokio::time::timeout(Duration::from_secs(2), mtp.next_event()).await;
        if !still_open(&engine) {
            return;
        }
        match event {
            Err(_) => {}
            Ok(Ok(event)) => {
                failures = 0;
                match event {
                    DeviceEvent::StoreAdded { .. }
                    | DeviceEvent::StoreRemoved { .. }
                    | DeviceEvent::StorageInfoChanged { .. } => {
                        if let Some(p) = phone.upgrade() {
                            if p.refresh().await.is_ok() {
                                engine.emit(json!({ "event": "phone", "phone": p.describe() }));
                            }
                        }
                    }
                    DeviceEvent::ObjectAdded { .. }
                    | DeviceEvent::ObjectRemoved { .. }
                    | DeviceEvent::ObjectInfoChanged { .. } => {
                        engine.emit(json!({ "event": "changed", "phone": id }));
                    }
                    _ => {}
                }
            }
            Ok(Err(Error::Disconnected | Error::DeviceReset | Error::NoDevice)) => {
                engine.drop_phone(&id);
                return;
            }
            Ok(Err(Error::Timeout)) => {}
            Ok(Err(_)) => {
                // Some phones have no working event channel. Everything else still works.
                failures += 1;
                if failures > 5 {
                    return;
                }
                tokio::time::sleep(Duration::from_secs(1)).await;
            }
        }
    }
}

/// Watches the bus for as long as the app runs.
pub async fn watch(engine: Arc<Engine>) {
    let mut seen: HashMap<String, Instant> = HashMap::new();
    let mut ejected: HashSet<String> = HashSet::new();
    let mut retry_at: HashMap<String, Instant> = HashMap::new();
    let mut charging: Option<Vec<&'static str>> = None;
    loop {
        let found = tokio::task::spawn_blocking(|| {
            let mtp = MtpDevice::list_devices()?;
            let charging = charging_phones(&mtp);
            Ok::<_, Error>((mtp, charging))
        })
        .await;
        if let Ok(Ok((devices, now_charging))) = found {
            let now = Instant::now();
            if charging.as_ref() != Some(&now_charging) {
                engine.emit(json!({ "event": "charging", "makers": now_charging }));
                charging = Some(now_charging);
            }
            for info in &devices {
                seen.insert(phone_id(info), now);
            }
            // Unplugged phones.
            let gone: Vec<_> = seen
                .iter()
                .filter(|(_, at)| now.duration_since(**at) > GONE_AFTER)
                .map(|(id, _)| id.clone())
                .collect();
            for id in gone {
                seen.remove(&id);
                ejected.remove(&id);
                retry_at.remove(&id);
                engine.phones.lock().unwrap().remove(&id);
                // Sent even for a phone that never opened: the app may be showing why it couldn't.
                engine.emit(json!({ "event": "gone", "phone": id }));
            }
            for (id, wanted) in take_wishes(&engine) {
                if wanted {
                    ejected.remove(&id);
                    retry_at.remove(&id);
                } else {
                    ejected.insert(id);
                }
            }
            for info in &devices {
                let id = phone_id(info);
                let open_phone = engine.phones.lock().unwrap().get(&id).cloned();
                match open_phone {
                    Some(phone) => check_unlocked(&engine, &phone).await,
                    None if ejected.contains(&id) => {}
                    None if retry_at.get(&id).is_some_and(|t| *t > now) => {}
                    None => {
                        let name = display_name(
                            info.manufacturer.as_deref().unwrap_or(""),
                            info.product.as_deref().unwrap_or(""),
                        );
                        match open(info).await {
                            Ok(phone) => {
                                let _ = phone.refresh().await;
                                engine.add_phone(phone);
                            }
                            Err(e) => {
                                retry_at.insert(id.clone(), now + Duration::from_secs(4));
                                let held = e.is_exclusive_access();
                                let holder = if held { holder().await } else { None };
                                engine.emit(json!({ "event": "blocked", "phone": {
                                    "id": id,
                                    "name": name,
                                    "state": if held { "inUse" } else { "failed" },
                                    "holder": holder,
                                    "message": Fail::from(e).message,
                                }}));
                            }
                        }
                    }
                }
            }
        }
        tokio::time::sleep(POLL).await;
    }
}

/// A locked phone shows no storages. Look again until the person unlocks it.
async fn check_unlocked(engine: &Arc<Engine>, phone: &Arc<Phone>) {
    if !phone.storages.lock().unwrap().is_empty() {
        return;
    }
    match phone.refresh().await {
        Ok(s) if !s.is_empty() => {
            engine.emit(json!({ "event": "phone", "phone": phone.describe() }))
        }
        Err(f) if f.code == "disconnected" => engine.drop_phone(&phone.id),
        _ => {}
    }
}

/// Requests from the app to connect to (`true`) or stay away from (`false`) a phone.
fn take_wishes(engine: &Engine) -> Vec<(String, bool)> {
    std::mem::take(&mut *engine.reconnect.lock().unwrap())
        .into_iter()
        .map(|w| match w.strip_prefix('-') {
            Some(id) => (id.to_owned(), false),
            None => (w, true),
        })
        .collect()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn names_do_not_repeat_the_maker() {
        assert_eq!(display_name("vivo", "vivo V2307"), "vivo V2307");
        assert_eq!(display_name("Google", "Pixel 9"), "Google Pixel 9");
        assert_eq!(display_name("", ""), "Android phone");
    }

    #[test]
    fn finds_the_app_holding_the_phone() {
        let text = "  |   \"UsbExclusiveOwner\" = \"pid 812, Image Capture\"\n";
        assert_eq!(parse_holder(text).as_deref(), Some("Image Capture"));
        assert_eq!(parse_holder("\"Other\" = 1"), None);
    }
}
