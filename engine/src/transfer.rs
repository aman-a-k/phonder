//! Copying: phone to Mac, Mac to phone, and phone to phone.

use std::collections::HashMap;
use std::ops::ControlFlow;
use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

use bytes::Bytes;
use chrono::{Local, Offset, TimeZone};
use mtp_rs::{ByteRange, DateTime, NewObjectInfo, ObjectHandle, ObjectInfo, Storage, UtcOffset};
use serde::Deserialize;
use serde_json::{json, Value};
use tokio::io::{AsyncReadExt, AsyncWriteExt};

use crate::ops::{self, Item, LocalItem, Place};
use crate::{names, Fail, Job, Outcome, Phone};

const CHUNK: usize = 1 << 20;
/// Files up to this size are fetched in one request.
const SMALL: u64 = 4 << 20;

/// What to do when the destination already has an item with that name. Two folders are always
/// merged unless both are kept, and the choice then applies to the files inside.
#[derive(Deserialize, Clone, Copy, Debug, Default, PartialEq, Eq)]
#[serde(rename_all = "camelCase")]
pub enum Clash {
    Replace,
    Skip,
    #[default]
    KeepBoth,
}

/// What moving or replacing an item takes to know about it.
#[derive(Clone, Debug)]
pub struct Entry {
    pub handle: ObjectHandle,
    pub filename: String,
    folder: bool,
    parent: u64,
}

impl Entry {
    fn is_folder(&self) -> bool {
        self.folder
    }

    /// From what the app knows, or else from the phone.
    async fn of(storage: &Storage, item: &Item) -> Outcome<Self> {
        let handle = ObjectHandle(item.handle);
        Ok(match &item.known {
            Some(k) => Entry { handle, filename: k.name.clone(), folder: k.folder, parent: k.parent },
            None => storage.get_object_info(handle).await?.into(),
        })
    }
}

impl From<ObjectInfo> for Entry {
    fn from(o: ObjectInfo) -> Self {
        Entry { handle: o.handle, folder: o.is_folder(), parent: o.parent.0, filename: o.filename }
    }
}

/// The items of one phone folder, by name. Android ignores letter case, so this does too.
pub struct Siblings(HashMap<String, Entry>);

impl Siblings {
    pub async fn of(storage: &Storage, folder: u64, job: &Job) -> Outcome<Self> {
        let items = ops::children(storage, folder, job).await?;
        Ok(Self(items.into_iter().map(|o| (o.filename.to_lowercase(), o.into())).collect()))
    }

    fn empty() -> Self {
        Self(HashMap::new())
    }

    pub fn get(&self, name: &str) -> Option<&Entry> {
        self.0.get(&name.to_lowercase())
    }

    pub fn has(&self, name: &str) -> bool {
        self.get(name).is_some()
    }

    fn add(&mut self, entry: Entry) {
        self.0.insert(entry.filename.to_lowercase(), entry);
    }
}

/// Counts what a job has done and reports it a few times a second.
pub(crate) struct Meter<'a> {
    pub(crate) job: &'a Job,
    pub(crate) bytes: u64,
    pub(crate) total_bytes: u64,
    files: u64,
    pub(crate) total_files: u64,
    name: String,
    last: Option<Instant>,
    /// Recent (time, bytes) samples. The speed shown is measured over these.
    samples: Vec<(Instant, u64)>,
    pub(crate) failed: Vec<Value>,
}

impl<'a> Meter<'a> {
    pub(crate) fn new(job: &'a Job, total_bytes: u64, total_files: u64) -> Self {
        Meter {
            job,
            bytes: 0,
            total_bytes,
            files: 0,
            total_files,
            name: String::new(),
            last: None,
            samples: Vec::new(),
            failed: Vec::new(),
        }
    }

    pub(crate) fn begin(&mut self, name: &str) {
        self.name = name.into();
        self.report(self.bytes, false);
    }

    pub(crate) fn report(&mut self, bytes: u64, force: bool) {
        let now = Instant::now();
        if !force && self.last.is_some_and(|t| now - t < Duration::from_millis(120)) {
            return;
        }
        self.last = Some(now);
        self.samples.push((now, bytes));
        self.samples.retain(|(t, _)| now - *t < Duration::from_secs(5));
        let (since, before) = self.samples[0];
        let seconds = (now - since).as_secs_f64();
        let speed = if seconds > 0.4 {
            bytes.saturating_sub(before) as f64 / seconds
        } else {
            0.0
        };
        self.job.update(json!({ "progress": {
            "done": bytes,
            "total": self.total_bytes,
            "files": self.files,
            "totalFiles": self.total_files,
            "name": self.name,
            "speed": speed,
        }}));
    }

    /// Settles a file: its full size counts whether it was copied, skipped or failed.
    pub(crate) fn end(&mut self, start: u64, size: u64) {
        self.files += 1;
        self.bytes = start + size;
        self.report(self.bytes, self.files == self.total_files);
    }

    /// Notes a failure, or passes on one that ends the whole job.
    pub(crate) fn fail(&mut self, name: &str, fail: Fail) -> Outcome<()> {
        if fail.ends_job() {
            return Err(fail);
        }
        self.failed.push(json!({ "name": name, "message": fail.message }));
        Ok(())
    }
}

fn preparing(job: &Job) {
    job.update(json!({ "preparing": true }));
}

// Phone to Mac.

struct Fetch {
    storage: Arc<Storage>,
    info: ObjectInfo,
    /// Path below the destination folder.
    path: PathBuf,
}

/// Lists everything to copy, parents before children.
async fn plan_download(top: Fetch, job: &Job) -> Outcome<Vec<Fetch>> {
    let mut plan = Vec::new();
    let mut stack = vec![top];
    while let Some(next) = stack.pop() {
        job.check()?;
        if next.info.is_folder() {
            let mut used = std::collections::HashSet::new();
            for child in ops::children(&next.storage, next.info.handle.0, job).await? {
                let name = names::numbered(
                    &names::for_mac(&child.filename),
                    child.is_folder(),
                    |n| used.contains(&n.to_lowercase()),
                );
                used.insert(name.to_lowercase());
                stack.push(Fetch {
                    storage: next.storage.clone(),
                    path: next.path.join(name),
                    info: child,
                });
            }
        }
        plan.push(next);
    }
    Ok(plan)
}

fn exists(path: &Path) -> bool {
    path.symlink_metadata().is_ok()
}

pub async fn download(
    phone: &Phone,
    items: &[Item],
    to: &Path,
    clash: Clash,
    job: &Job,
) -> Outcome<Value> {
    preparing(job);
    let _turn = turn(phone, job).await?;
    tokio::fs::create_dir_all(to).await?;

    // Settle the top-level names first, since "keep both" renames a whole folder.
    let mut wanted = Vec::new();
    let mut taken = std::collections::HashSet::new();
    let mut saved = Vec::new();
    for item in items {
        let storage = phone.storage(item.storage)?;
        let info = storage.get_object_info(ObjectHandle(item.handle)).await?;
        let mut name = names::for_mac(item.rename.as_deref().unwrap_or(&info.filename));
        let choice = item.clash.unwrap_or(clash);
        let both_folders = info.is_folder() && to.join(&name).is_dir();
        if exists(&to.join(&name)) || taken.contains(&name.to_lowercase()) {
            match choice {
                Clash::KeepBoth => {
                    name = names::numbered(&name, info.is_folder(), |n| {
                        exists(&to.join(n)) || taken.contains(&n.to_lowercase())
                    })
                }
                Clash::Skip if !both_folders => continue,
                _ => {}
            }
        }
        taken.insert(name.to_lowercase());
        saved.push(to.join(&name).to_string_lossy().into_owned());
        wanted.push((Fetch { storage, info, path: PathBuf::from(name) }, choice));
    }

    let mut meter = Meter::new(job, 0, 0);
    let mut folder_dates = Vec::new();
    let mut plans = Vec::new();
    for (top, choice) in wanted {
        for fetch in plan_download(top, job).await? {
            if !fetch.info.is_folder() {
                meter.total_bytes += fetch.info.size;
                meter.total_files += 1;
            }
            plans.push((fetch, choice));
        }
    }
    for (fetch, choice) in &plans {
        job.check()?;
        let target = to.join(&fetch.path);
        let name = fetch.info.filename.clone();
        if fetch.info.is_folder() {
            if exists(&target) && !target.is_dir() {
                meter.fail(&name, Fail::new("exists", "A file with that name is in the way."))?;
            } else if let Err(e) = tokio::fs::create_dir_all(&target).await {
                meter.fail(&name, e.into())?;
            } else if let Some(at) = fetch.info.modified.and_then(ops::unix) {
                folder_dates.push((target, at));
            }
            continue;
        }
        let start = meter.bytes;
        meter.begin(&name);
        if !(exists(&target) && *choice == Clash::Skip) {
            if let Err(f) = fetch_file(fetch, &target, &mut meter).await {
                meter.fail(&name, f)?;
            }
        }
        meter.end(start, fetch.info.size);
    }
    // Last, because adding files to a folder changes its date.
    for (path, at) in folder_dates.iter().rev() {
        let _ = set_modified(path, *at);
    }
    Ok(json!({ "saved": saved, "failed": meter.failed }))
}

fn set_modified(path: &Path, unix: i64) -> std::io::Result<()> {
    let at = UNIX_EPOCH + Duration::from_secs(unix.max(0) as u64);
    std::fs::File::open(path)?.set_modified(at)
}

/// Copies one file. It appears under its real name only once it is complete.
async fn fetch_file(fetch: &Fetch, target: &Path, meter: &mut Meter<'_>) -> Outcome<()> {
    if target.is_dir() {
        return Err(Fail::new("exists", "A folder with that name is in the way."));
    }
    let name = target.file_name().unwrap_or_default().to_string_lossy();
    let mut short = name.to_string();
    while short.len() > 200 {
        short.pop();
    }
    let partial = target.with_file_name(format!(".{short}.{}.phonder", meter.job.id));
    let result = async {
        let mut file = tokio::fs::File::create(&partial).await?;
        receive(fetch, &mut file, meter).await?;
        file.flush().await?;
        drop(file);
        if let Some(at) = fetch.info.modified.and_then(ops::unix) {
            let _ = set_modified(&partial, at);
        }
        tokio::fs::rename(&partial, target).await?;
        Ok(())
    }
    .await;
    if result.is_err() {
        let _ = tokio::fs::remove_file(&partial).await;
    }
    result
}

async fn receive(
    fetch: &Fetch,
    file: &mut tokio::fs::File,
    meter: &mut Meter<'_>,
) -> Outcome<()> {
    let start = meter.bytes;
    let handle = fetch.info.handle;
    // A small file in one piece. Streaming asks the phone about the file first, which can take
    // longer than the file itself. Anything odd is left to the loop below.
    if (1..=SMALL).contains(&fetch.info.size) {
        match fetch.storage.read_range(handle, 0, fetch.info.size as u32).await.map_err(Fail::from) {
            Ok(all) if all.len() as u64 == fetch.info.size => {
                file.write_all(&all).await?;
                return Ok(());
            }
            Err(f) if f.ends_job() => return Err(f),
            _ => {}
        }
    }
    let mut offset = 0;
    let mut attempts = 0;
    loop {
        let range = if offset == 0 { ByteRange::Full } else { ByteRange::From(offset) };
        let mut stream = fetch.storage.download(handle, range).await?;
        let expected = offset + stream.size();
        let broke = loop {
            if meter.job.cancel.is_cancelled() {
                let _ = stream.cancel(mtp_rs::DEFAULT_CANCEL_TIMEOUT).await;
                return Err(Fail::cancelled());
            }
            match stream.next_chunk().await {
                Some(Ok(chunk)) => {
                    file.write_all(&chunk).await?;
                    offset += chunk.len() as u64;
                    meter.report(start + offset, false);
                }
                Some(Err(e)) => break Some(e),
                None => break None,
            }
        };
        match broke {
            None if offset >= expected => return Ok(()),
            None => return Err(Fail::new("other", "The phone sent only part of the file.")),
            Some(e) if e.is_retryable() && attempts < 3 => {
                attempts += 1;
                tokio::time::sleep(Duration::from_millis(400 * attempts)).await;
            }
            Some(e) => return Err(e.into()),
        }
    }
}

// Mac to phone.

struct Send {
    path: PathBuf,
    name: String,
    size: u64,
    modified: Option<SystemTime>,
    /// `Some` for a folder.
    children: Option<Vec<Send>>,
}

impl Send {
    fn count(&self) -> (u64, u64) {
        match &self.children {
            None => (self.size, 1),
            Some(c) => c.iter().map(Send::count).fold((0, 0), |a, b| (a.0 + b.0, a.1 + b.1)),
        }
    }
}

fn plan_upload(path: &Path, top: bool) -> std::io::Result<Option<Send>> {
    let raw = path.file_name().unwrap_or_default().to_string_lossy();
    let link = path.symlink_metadata()?.file_type().is_symlink();
    // Links inside a folder can point anywhere, even back up the tree.
    if !top && (link || names::is_mac_clutter(&raw)) {
        return Ok(None);
    }
    let meta = path.metadata()?;
    let mut children = None;
    if meta.is_dir() {
        let mut entries: Vec<_> = std::fs::read_dir(path)?.collect::<Result<_, _>>()?;
        entries.sort_by_key(|e| e.file_name());
        let mut list = Vec::new();
        for entry in entries {
            list.extend(plan_upload(&entry.path(), false)?);
        }
        children = Some(list);
    } else if !meta.is_file() {
        return Ok(None);
    }
    Ok(Some(Send {
        path: path.into(),
        name: names::for_phone(&raw),
        size: if meta.is_dir() { 0 } else { meta.len() },
        modified: meta.modified().ok(),
        children,
    }))
}

pub async fn upload(
    phone: &Phone,
    to: &Place,
    items: Vec<LocalItem>,
    clash: Clash,
    job: &Job,
) -> Outcome<Value> {
    preparing(job);
    let _turn = turn(phone, job).await?;
    let plan = tokio::task::spawn_blocking(move || {
        let mut plan = Vec::new();
        for item in items {
            if let Some(mut send) = plan_upload(&item.path, true)? {
                if let Some(name) = &item.rename {
                    send.name = names::for_phone(name);
                }
                plan.push((send, item.clash.unwrap_or(clash)));
            }
        }
        Ok::<_, std::io::Error>(plan)
    })
    .await
    .map_err(|e| Fail::new("other", e.to_string()))??;
    send_all(phone, to, plan, job).await
}

async fn send_all(
    phone: &Phone,
    to: &Place,
    plan: Vec<(Send, Clash)>,
    job: &Job,
) -> Outcome<Value> {
    let _ = phone.refresh().await;
    let storage = phone.storage(to.storage)?;
    let (bytes, files) = plan
        .iter()
        .map(|(s, _)| s.count())
        .fold((0, 0), |a, b| (a.0 + b.0, a.1 + b.1));
    if storage.info().free_space < bytes {
        return Err(Fail::new("phoneFull", "The phone doesn’t have enough free space."));
    }
    let mut meter = Meter::new(job, bytes, files);
    let mut siblings = Siblings::of(&storage, to.folder, job).await?;
    let mut added = Vec::new();
    for (send, clash) in &plan {
        if let Some(h) = send_one(&storage, to.folder, &mut siblings, send, *clash, &mut meter).await? {
            added.push(h);
        }
    }
    Ok(json!({ "added": added, "failed": meter.failed }))
}

/// Copies one file or folder and returns its handle on the phone.
async fn send_one(
    storage: &Storage,
    parent: u64,
    siblings: &mut Siblings,
    send: &Send,
    clash: Clash,
    meter: &mut Meter<'_>,
) -> Outcome<Option<u64>> {
    meter.job.check()?;
    let mut name = send.name.clone();
    let existing = siblings.get(&name).cloned();
    if existing.is_some() && clash == Clash::KeepBoth {
        name = names::numbered(&name, send.children.is_some(), |n| siblings.has(n));
    }
    let existing = existing.filter(|_| clash != Clash::KeepBoth);

    let Some(children) = &send.children else {
        let start = meter.bytes;
        meter.begin(&name);
        let outcome = match &existing {
            Some(_) if clash == Clash::Skip => Ok(None),
            Some(old) if old.is_folder() => {
                Err(Fail::new("exists", "A folder with that name is in the way."))
            }
            old => send_file(storage, parent, send, &name, old.as_ref(), meter).await.map(Some),
        };
        let handle = match outcome {
            Ok(h) => h,
            Err(f) => {
                meter.fail(&name, f)?;
                None
            }
        };
        meter.end(start, send.size);
        if let Some(h) = handle {
            // A second item with this name in the same job must see this one.
            siblings.add(Entry { handle: h, filename: name, folder: false, parent });
        }
        return Ok(handle.map(|h| h.0));
    };

    let (folder, mut inside) = match existing {
        Some(old) if old.is_folder() => {
            (old.handle, Siblings::of(storage, old.handle.0, meter.job).await?)
        }
        found => {
            let made = match found {
                Some(_) => Err(Fail::new("exists", "A file with that name is in the way.")),
                None => storage
                    .create_folder(ops::folder(parent), &name)
                    .await
                    .map_err(Fail::from),
            };
            match made {
                Ok(h) => {
                    siblings.add(Entry { handle: h, filename: name, folder: true, parent });
                    (h, Siblings::empty())
                }
                Err(f) => {
                    let (bytes, files) = send.count();
                    meter.fail(&name, f)?;
                    meter.bytes += bytes;
                    meter.files += files;
                    return Ok(None);
                }
            }
        }
    };
    for child in children {
        Box::pin(send_one(storage, folder.0, &mut inside, child, clash, meter)).await?;
    }
    Ok(Some(folder.0))
}

fn phone_date(at: SystemTime) -> Option<DateTime> {
    let secs = at.duration_since(UNIX_EPOCH).ok()?.as_secs() as i64;
    let offset = Local.timestamp_opt(secs, 0).single()?.offset().fix().local_minus_utc();
    let mut date = DateTime::from_unix_seconds(secs, UtcOffset::from_minutes((offset / 60) as i16)?)?;
    // Android reads dates in its own time zone and trips over a zone suffix.
    date.offset = None;
    Some(date)
}

/// Copies one file. When it replaces another, the old one is set aside until the new one is
/// complete, so a failed copy never costs the person their file.
async fn send_file(
    storage: &Storage,
    parent: u64,
    send: &Send,
    name: &str,
    old: Option<&Entry>,
    meter: &mut Meter<'_>,
) -> Outcome<ObjectHandle> {
    let mut aside = None;
    if let Some(old) = old {
        let spare = format!(".phonder-{}-{}", meter.job.id, meter.files);
        storage.rename(old.handle, &spare).await?;
        aside = Some(old);
    }
    let result = stream_file(storage, parent, send, name, meter).await;
    if let Some(old) = aside {
        if result.is_ok() {
            storage.delete(old.handle).await?;
        } else {
            let _ = storage.rename(old.handle, &old.filename).await;
        }
    }
    result
}

async fn stream_file(
    storage: &Storage,
    parent: u64,
    send: &Send,
    name: &str,
    meter: &mut Meter<'_>,
) -> Outcome<ObjectHandle> {
    let file = tokio::fs::File::open(&send.path).await?;
    let size = file.metadata().await?.len();
    let mut info = NewObjectInfo::file(name, size);
    if let Some(date) = send.modified.and_then(phone_date) {
        info = info.with_modified(date);
    }
    // Exactly the promised size, even if the file grows while it is being read.
    let stream = futures::stream::try_unfold(file.take(size), |mut file| async move {
        let mut chunk = Vec::with_capacity(CHUNK);
        while chunk.len() < CHUNK && file.read_buf(&mut chunk).await? > 0 {}
        Ok::<_, std::io::Error>((!chunk.is_empty()).then(|| (Bytes::from(chunk), file)))
    });
    let start = meter.bytes;
    let cancel = meter.job.cancel.clone();
    let sent = storage
        .upload_with_progress(ops::folder(parent), info, Box::pin(stream), |p| {
            meter.report(start + p.bytes_transferred, false);
            if cancel.is_cancelled() {
                ControlFlow::Break(())
            } else {
                ControlFlow::Continue(())
            }
        })
        .await;
    match sent {
        Ok(handle) => Ok(handle),
        Err(e) => {
            if let Some(partial) = e.partial {
                let _ = storage.delete(partial).await;
            }
            Err(e.source.into())
        }
    }
}

// Within a phone, or from one phone to another.

/// A scratch folder on the Mac that is removed when the job ends, however it ends.
struct Scratch(PathBuf);

impl Scratch {
    fn new(job: &Job) -> std::io::Result<Self> {
        let path = std::env::temp_dir().join(format!("phonder-{}-{}", std::process::id(), job.id));
        std::fs::create_dir_all(&path)?;
        Ok(Self(path))
    }
}

impl Drop for Scratch {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.0);
    }
}

pub async fn relocate(
    from: &Phone,
    target: &Phone,
    items: &[Item],
    to: &Place,
    copy: bool,
    clash: Clash,
    job: &Job,
) -> Outcome<Value> {
    preparing(job);
    let storage = target.storage(to.storage)?;
    let mut siblings = Siblings::of(&storage, to.folder, job).await?;
    let same_phone = from.id == target.id;
    let (mut added, mut failed, mut relay) = (Vec::new(), Vec::new(), Vec::new());
    // The handle and name each item has now, by the handle it had before.
    let mut moved = Vec::new();
    // The folders above the destination, once they are needed.
    let mut above: Option<Vec<u64>> = None;

    for (n, item) in items.iter().enumerate() {
        job.check()?;
        job.update(json!({ "progress": { "done": n, "total": items.len() } }));
        let source = from.storage(item.storage)?;
        let info = match Entry::of(&source, item).await {
            Ok(info) => info,
            Err(f) if f.ends_job() || items.len() == 1 => return Err(f),
            Err(f) => {
                failed.push(json!({ "name": "", "message": f.message }));
                continue;
            }
        };
        let here = same_phone && item.storage == to.storage && info.parent == to.folder;
        if here && !copy {
            continue;
        }
        if same_phone && info.is_folder() {
            if above.is_none() {
                above = Some(lineage(&storage, to.folder).await?);
            }
            if above.iter().flatten().any(|h| *h == item.handle) {
                failed.push(json!({
                    "name": info.filename,
                    "message": "A folder can’t be put inside itself.",
                }));
                continue;
            }
        }
        let choice = item.clash.unwrap_or(clash);
        let old = siblings.get(&info.filename).cloned();
        let both_folders = info.is_folder() && old.as_ref().is_some_and(Entry::is_folder);
        if old.is_some() && choice == Clash::Skip && !both_folders {
            continue;
        }
        // The phone can do it by itself unless folders have to be merged or a copy needs a new name.
        if same_phone && (old.is_none() || !(copy || both_folders && choice != Clash::KeepBoth)) {
            let done = if copy {
                storage_copy(&source, &info, to).await
            } else {
                move_within(&source, &storage, &info, to, old.as_ref(), choice, &siblings, job).await
            };
            match done {
                Ok(now) => {
                    added.push(now.handle.0);
                    moved.push(json!({ "from": item.handle, "handle": now.handle.0, "name": now.filename }));
                    siblings.add(now);
                    continue;
                }
                Err(fail) if fail.ends_job() => return Err(fail),
                Err(_) => {}
            }
        }
        relay.push((item.clone(), info));
    }

    // Everything else goes through this Mac: copy it here, copy it over, then remove the original.
    for (item, info) in relay {
        let choice = item.clash.unwrap_or(clash);
        let outcome = pass_through(from, target, &item, to, &info.filename, choice, job).await;
        match outcome {
            Ok(result) => {
                let problems = result["failed"].as_array().cloned().unwrap_or_default();
                let arrived = result["added"].as_array().cloned().unwrap_or_default();
                if !copy && problems.is_empty() && !arrived.is_empty() && !result["skipped"].as_bool().unwrap_or(false) {
                    from.storage(item.storage)?.delete(info.handle).await?;
                }
                if let Some(handle) = arrived.first().and_then(Value::as_u64) {
                    if let Ok(now) = storage.get_object_info(ObjectHandle(handle)).await {
                        moved.push(json!({ "from": item.handle, "handle": handle, "name": now.filename }));
                    }
                }
                added.extend(arrived.iter().filter_map(Value::as_u64));
                failed.extend(problems);
            }
            Err(f) if f.ends_job() => return Err(f),
            Err(f) => failed.push(json!({ "name": info.filename, "message": f.message })),
        }
    }
    Ok(json!({ "added": added, "failed": failed, "moved": moved }))
}

/// Moves an item without its data leaving the phone.
#[allow(clippy::too_many_arguments)]
async fn move_within(
    source: &Storage,
    storage: &Storage,
    info: &Entry,
    to: &Place,
    old: Option<&Entry>,
    clash: Clash,
    siblings: &Siblings,
    job: &Job,
) -> Outcome<Entry> {
    let into = ObjectHandle(to.folder);
    let mut name = info.filename.clone();
    let mut aside = None;
    if let Some(old) = old {
        if clash == Clash::KeepBoth {
            let around = Siblings::of(source, info.parent, job).await?;
            let free = names::numbered(&info.filename, info.is_folder(), |n| {
                siblings.has(n) || around.has(n)
            });
            source.rename(info.handle, &free).await?;
            name = free;
        } else {
            storage.rename(old.handle, &format!(".phonder-{}-old", job.id)).await?;
            aside = Some(old);
        }
    }
    let moved = source.move_object(info.handle, into, Some(storage.id())).await;
    if moved.is_err() {
        if name != info.filename {
            let _ = source.rename(info.handle, &info.filename).await;
        }
        if let Some(old) = aside {
            let _ = storage.rename(old.handle, &old.filename).await;
        }
    } else if let Some(old) = aside {
        storage.delete(old.handle).await?;
    }
    moved?;
    Ok(Entry { filename: name, parent: to.folder, ..info.clone() })
}

async fn storage_copy(
    source: &Storage,
    info: &Entry,
    to: &Place,
) -> Outcome<Entry> {
    let handle = source
        .copy_object(info.handle, ObjectHandle(to.folder), Some(mtp_rs::StorageId(to.storage)))
        .await?;
    Ok(Entry { handle, parent: to.folder, ..info.clone() })
}

/// The folder and every folder above it.
async fn lineage(storage: &Storage, folder: u64) -> Outcome<Vec<u64>> {
    let mut found = Vec::new();
    let mut at = folder;
    while at != 0 {
        found.push(at);
        at = storage.get_object_info(ObjectHandle(at)).await?.parent.0;
    }
    Ok(found)
}

async fn pass_through(
    from: &Phone,
    target: &Phone,
    item: &Item,
    to: &Place,
    name: &str,
    clash: Clash,
    job: &Job,
) -> Outcome<Value> {
    let scratch = Scratch::new(job)?;
    let fetched = download(from, std::slice::from_ref(item), &scratch.0, Clash::Replace, job).await?;
    let problems = fetched["failed"].as_array().cloned().unwrap_or_default();
    if let Some(first) = problems.first() {
        let message = first["message"].as_str().unwrap_or("Some files could not be read.");
        return Err(Fail::new("other", message));
    }
    let path = fetched["saved"][0].as_str().unwrap_or_default().into();
    let local = LocalItem { path, rename: Some(name.into()), clash: Some(clash) };
    let mut result = upload(target, to, vec![local], clash, job).await?;
    // Skipped files stay where they were, so a move must not remove the original.
    result["skipped"] = json!(clash == Clash::Skip);
    Ok(result)
}

pub async fn duplicate(phone: &Phone, items: &[Item], to: &Place, job: &Job) -> Outcome<Value> {
    let storage = phone.storage(to.storage)?;
    let (mut added, mut failed) = (Vec::new(), Vec::new());
    for item in items {
        job.check()?;
        let info = storage.get_object_info(ObjectHandle(item.handle)).await?;
        let siblings = Siblings::of(&storage, to.folder, job).await?;
        let name = names::duplicate(&info.filename, info.is_folder(), |n| siblings.has(n));
        match pass_through(phone, phone, item, to, &name, Clash::KeepBoth, job).await {
            Ok(r) => {
                added.extend(r["added"].as_array().into_iter().flatten().cloned());
                failed.extend(r["failed"].as_array().into_iter().flatten().cloned());
            }
            Err(f) if f.ends_job() => return Err(f),
            Err(f) => failed.push(json!({ "name": info.filename, "message": f.message })),
        }
    }
    Ok(json!({ "added": added, "failed": failed }))
}

/// Waits for the phone's current copy to finish, unless the person cancels first.
pub(crate) async fn turn<'a>(phone: &'a Phone, job: &Job) -> Outcome<tokio::sync::SemaphorePermit<'a>> {
    loop {
        job.check()?;
        let wait = tokio::time::timeout(Duration::from_millis(200), phone.transfers.acquire());
        if let Ok(permit) = wait.await {
            return permit.map_err(|_| Fail::cancelled());
        }
    }
}
