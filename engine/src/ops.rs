//! The requests the app can make.

use std::collections::VecDeque;
use std::path::PathBuf;
use std::sync::Arc;
use std::time::Duration;

use chrono::{Local, TimeZone};
use mtp_rs::{DateTime, ObjectHandle, ObjectInfo, Storage};
use serde::Deserialize;
use serde_json::{json, Value};

use crate::scan::{self, Copies};
use crate::transfer::{self, Clash};
use crate::{names, Engine, Fail, Job, Outcome};

/// An item on a phone.
#[derive(Deserialize, Clone, Debug)]
pub struct Item {
    pub storage: u64,
    pub handle: u64,
    /// The name to save it under, where that differs from its own.
    #[serde(rename = "as")]
    pub rename: Option<String>,
    /// What to do if the name is taken. The job's own choice applies if this is absent.
    pub clash: Option<Clash>,
    /// What the item was when it was chosen. It is only deleted if this still holds, since phones
    /// can give a handle to another file.
    pub was: Option<Was>,
    /// What the app already knows about it. Asking the phone again takes a while for a photo,
    /// because Android opens the file for that.
    pub known: Option<Known>,
}

#[derive(Deserialize, Clone, Debug)]
pub struct Known {
    pub name: String,
    pub folder: bool,
    pub parent: u64,
}

#[derive(Deserialize, Clone, Debug)]
pub struct Was {
    pub name: String,
    pub size: u64,
}

impl Item {
    pub fn check(&self, info: &ObjectInfo) -> Outcome<()> {
        match &self.was {
            Some(was) if was.name != info.filename || was.size != info.size => {
                Err(Fail::new("different", "It changed since the phone was looked through, so it was left alone."))
            }
            _ => Ok(()),
        }
    }
}

#[derive(Deserialize, Clone, Debug)]
pub struct LocalItem {
    pub path: PathBuf,
    #[serde(rename = "as")]
    pub rename: Option<String>,
    pub clash: Option<Clash>,
}

/// A folder on a phone. Handle 0 is the top of the storage.
#[derive(Deserialize, Clone, Debug)]
pub struct Place {
    pub phone: String,
    pub storage: u64,
    pub folder: u64,
}

#[derive(Deserialize, Debug)]
#[serde(tag = "op", rename_all = "camelCase")]
pub enum Request {
    Cancel { target: u64 },
    /// Connects to a phone again after it was ejected or couldn't be opened.
    Connect { phone: String },
    Eject { phone: String },
    Storages { phone: String },
    List { phone: String, storage: u64, folder: u64 },
    Thumbnail { phone: String, storage: u64, handle: u64 },
    Read { phone: String, storage: u64, handle: u64, offset: u64, length: u32 },
    Search { phone: String, storage: u64, folder: u64, text: String },
    Measure { phone: String, items: Vec<Item> },
    Download { phone: String, items: Vec<Item>, to: PathBuf, #[serde(default)] clash: Clash },
    Upload { to: Place, items: Vec<LocalItem>, #[serde(default)] clash: Clash },
    NewFolder { to: Place, name: String },
    Rename { phone: String, storage: u64, handle: u64, name: String },
    Delete { phone: String, items: Vec<Item> },
    /// Moves or copies between folders, storages or phones.
    Relocate {
        phone: String,
        items: Vec<Item>,
        to: Place,
        #[serde(default)]
        copy: bool,
        #[serde(default)]
        clash: Clash,
    },
    Duplicate { phone: String, items: Vec<Item>, to: Place },
    /// Lists everything on a storage.
    Scan { phone: String, storage: u64 },
    Fingerprints { phone: String, items: Vec<Item> },
    RemoveCopies { phone: String, groups: Vec<Copies> },
}

impl Request {
    /// The phone to drop if the request finds it disconnected.
    pub fn phone(&self) -> Option<&str> {
        use Request::*;
        match self {
            Cancel { .. } | Connect { .. } | Eject { .. } => None,
            Upload { to, .. } | NewFolder { to, .. } => Some(&to.phone),
            // Two phones can take part, and the failure doesn't say which one left.
            Relocate { phone, to, .. } => (*phone == to.phone).then_some(phone),
            Storages { phone }
            | List { phone, .. }
            | Thumbnail { phone, .. }
            | Read { phone, .. }
            | Search { phone, .. }
            | Measure { phone, .. }
            | Download { phone, .. }
            | Rename { phone, .. }
            | Delete { phone, .. }
            | Duplicate { phone, .. }
            | Scan { phone, .. }
            | Fingerprints { phone, .. }
            | RemoveCopies { phone, .. } => Some(phone),
        }
    }
}

pub type Answer = (Value, Option<Vec<u8>>);

/// Android writes dates in the phone's local time without saying which zone that is. The phone is
/// on a cable to this Mac, so the Mac's zone (at that date, for summer time) is the right guess.
pub fn unix(date: DateTime) -> Option<i64> {
    if let Some(exact) = date.to_unix_seconds() {
        return Some(exact);
    }
    Local
        .with_ymd_and_hms(
            date.year.into(),
            date.month.into(),
            date.day.into(),
            date.hour.into(),
            date.minute.into(),
            date.second.into(),
        )
        .earliest()
        .map(|t| t.timestamp())
}

pub fn describe(o: &ObjectInfo) -> Value {
    json!({
        "handle": o.handle.0,
        "name": o.filename,
        "folder": o.is_folder(),
        "size": o.size,
        "modified": o.modified.and_then(unix),
        "created": o.created.and_then(unix),
        "width": o.image_width,
        "height": o.image_height,
    })
}

pub fn folder(handle: u64) -> Option<ObjectHandle> {
    (handle != 0).then_some(ObjectHandle(handle))
}

pub async fn children(storage: &Storage, handle: u64, job: &Job) -> Outcome<Vec<ObjectInfo>> {
    let listed = storage
        .collect_objects_with_cancel(folder(handle), Some(&job.cancel))
        .await?;
    Ok(listed.objects)
}

pub async fn run(engine: &Arc<Engine>, job: &Job, request: Request) -> Outcome<Answer> {
    let value = match request {
        Request::Cancel { .. } => Value::Null,
        Request::Connect { phone } => {
            engine.reconnect.lock().unwrap().push(phone.clone());
            engine.drop_phone(&phone);
            Value::Null
        }
        Request::Eject { phone } => {
            // First, so the watcher doesn't connect again right away.
            engine.reconnect.lock().unwrap().push(format!("-{phone}"));
            let open = engine.phone(&phone)?;
            let _finish_copying = open.transfers.acquire().await;
            let closing = open.mtp.clone().close();
            let _ = tokio::time::timeout(Duration::from_secs(3), closing).await;
            engine.drop_phone(&phone);
            Value::Null
        }
        Request::Storages { phone } => {
            let phone = engine.phone(&phone)?;
            phone.refresh().await?;
            phone.describe()
        }
        Request::List { phone, storage, folder } => {
            let storage = engine.phone(&phone)?.storage(storage)?;
            let items = children(&storage, folder, job).await?;
            json!(items.iter().map(describe).collect::<Vec<_>>())
        }
        Request::Thumbnail { phone, storage, handle } => {
            let storage = engine.phone(&phone)?.storage(storage)?;
            let bytes = storage.thumbnail(ObjectHandle(handle)).await?;
            return Ok((Value::Null, Some(bytes)));
        }
        Request::Read { phone, storage, handle, offset, length } => {
            let storage = engine.phone(&phone)?.storage(storage)?;
            let bytes = storage.read_range(ObjectHandle(handle), offset, length).await?;
            return Ok((Value::Null, Some(bytes)));
        }
        Request::Search { phone, storage, folder, text } => {
            let storage = engine.phone(&phone)?.storage(storage)?;
            search(&storage, folder, &text, job).await?
        }
        Request::Measure { phone, items } => {
            let phone = engine.phone(&phone)?;
            let (mut bytes, mut files, mut folders) = (0u64, 0u64, 0u64);
            for item in items {
                let storage = phone.storage(item.storage)?;
                let top = storage.get_object_info(ObjectHandle(item.handle)).await?;
                let mut queue = VecDeque::new();
                if top.is_folder() {
                    queue.push_back(top.handle.0);
                } else {
                    bytes += top.size;
                    files += 1;
                }
                while let Some(next) = queue.pop_front() {
                    job.check()?;
                    for o in children(&storage, next, job).await? {
                        if o.is_folder() {
                            folders += 1;
                            queue.push_back(o.handle.0);
                        } else {
                            files += 1;
                            bytes += o.size;
                        }
                    }
                }
            }
            json!({ "bytes": bytes, "files": files, "folders": folders })
        }
        Request::Download { phone, items, to, clash } => {
            let phone = engine.phone(&phone)?;
            transfer::download(&phone, &items, &to, clash, job).await?
        }
        Request::Upload { to, items, clash } => {
            let phone = engine.phone(&to.phone)?;
            transfer::upload(&phone, &to, items, clash, job).await?
        }
        Request::NewFolder { to, name } => {
            let storage = engine.phone(&to.phone)?.storage(to.storage)?;
            let name = names::for_phone(&name);
            let siblings = transfer::Siblings::of(&storage, to.folder, job).await?;
            let name = names::numbered(&name, true, |n| siblings.has(n));
            let handle = storage.create_folder(folder(to.folder), &name).await?;
            json!({ "handle": handle.0, "name": name })
        }
        Request::Rename { phone, storage, handle, name } => {
            let phone = engine.phone(&phone)?;
            let storage = phone.storage(storage)?;
            let name = names::for_phone(&name);
            let item = storage.get_object_info(ObjectHandle(handle)).await?;
            if item.filename != name {
                let siblings = transfer::Siblings::of(&storage, item.parent.0, job).await?;
                if siblings.get(&name).is_some_and(|o| o.handle != item.handle) {
                    return Err(Fail::new(
                        "exists",
                        format!("The name “{name}” is already taken. Choose a different name."),
                    ));
                }
                storage.rename(item.handle, &name).await?;
            }
            json!({ "handle": handle, "name": name })
        }
        Request::Delete { phone, items } => {
            let phone = engine.phone(&phone)?;
            let total = items.len();
            let mut failed = Vec::new();
            for (n, item) in items.iter().enumerate() {
                job.check()?;
                job.update(json!({ "progress": { "done": n, "total": total } }));
                let storage = phone.storage(item.storage)?;
                let handle = ObjectHandle(item.handle);
                let outcome = async {
                    if item.was.is_some() {
                        item.check(&storage.get_object_info(handle).await?)?;
                    }
                    Ok::<_, Fail>(storage.delete(handle).await?)
                };
                if let Err(fail) = outcome.await {
                    if fail.ends_job() {
                        return Err(fail);
                    }
                    // Already gone is what was asked for.
                    if fail.code != "missing" {
                        failed.push(json!({ "handle": item.handle, "message": fail.message }));
                    }
                }
            }
            json!({ "failed": failed })
        }
        Request::Relocate { phone, items, to, copy, clash } => {
            let (from, target) = (engine.phone(&phone)?, engine.phone(&to.phone)?);
            transfer::relocate(&from, &target, &items, &to, copy, clash, job).await?
        }
        Request::Duplicate { phone, items, to } => {
            let phone = engine.phone(&phone)?;
            transfer::duplicate(&phone, &items, &to, job).await?
        }
        Request::Scan { phone, storage } => {
            let storage = engine.phone(&phone)?.storage(storage)?;
            scan::walk(&storage, job).await?
        }
        Request::Fingerprints { phone, items } => {
            scan::fingerprints(&*engine.phone(&phone)?, &items, job).await?
        }
        Request::RemoveCopies { phone, groups } => {
            scan::remove_copies(&*engine.phone(&phone)?, &groups, job).await?
        }
    };
    Ok((value, None))
}

/// Walks folders breadth first and reports matches as it finds them.
async fn search(storage: &Storage, top: u64, text: &str, job: &Job) -> Outcome<Value> {
    let words: Vec<String> = text.split_whitespace().map(str::to_lowercase).collect();
    let mut queue = VecDeque::from([(top, Vec::<Value>::new())]);
    let mut count = 0;
    while let Some((handle, path)) = queue.pop_front() {
        job.check()?;
        let found = match children(storage, handle, job).await {
            Ok(found) => found,
            Err(f) if f.ends_job() || handle == top => return Err(f),
            // One unreadable folder shouldn't end the search.
            Err(_) => continue,
        };
        let mut hits = Vec::new();
        for o in &found {
            let name = o.filename.to_lowercase();
            if words.iter().all(|w| name.contains(w)) {
                hits.push(describe(o));
            }
            // Android/data and Android/obb hold app internals that the phone keeps private.
            let private = top == 0 && path.is_empty() && o.filename == "Android";
            if o.is_folder() && !private {
                let mut path = path.clone();
                path.push(json!({ "handle": o.handle.0, "name": o.filename }));
                queue.push_back((o.handle.0, path));
            }
        }
        if !hits.is_empty() {
            count += hits.len();
            job.update(json!({ "found": { "path": path, "items": hits } }));
        }
    }
    Ok(json!({ "count": count }))
}
