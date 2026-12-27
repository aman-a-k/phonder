//! Looks over a whole storage: what is on it, and which files are the same.

use std::collections::VecDeque;

use mtp_rs::{ByteRange, ObjectHandle, Storage};
use serde::Deserialize;
use serde_json::{json, Value};
use sha2::{Digest, Sha256};

use crate::devices::Phone;
use crate::ops::{children, describe, Item};
use crate::transfer::{turn, Meter};
use crate::{Fail, Job, Outcome};

/// Files up to this size are read completely for a fingerprint.
const SMALL: u64 = 1 << 20;
const SAMPLE: u32 = 256 << 10;

/// Copies of one file, and the one that stays.
#[derive(Deserialize, Debug)]
pub struct Copies {
    pub keep: Item,
    pub remove: Vec<Item>,
}

/// Reports every folder's contents, from the top down.
pub async fn walk(storage: &Storage, job: &Job) -> Outcome<Value> {
    let mut queue = VecDeque::from([(0, 0, String::new())]);
    let mut unread = 0;
    while let Some((handle, depth, name)) = queue.pop_front() {
        job.check()?;
        let found = match children(storage, handle, job).await {
            Ok(found) => found,
            Err(f) if f.ends_job() || handle == 0 => return Err(f),
            Err(_) => {
                unread += 1;
                continue;
            }
        };
        for o in found.iter().filter(|o| o.is_folder()) {
            // Android/data and Android/obb hold app internals that the phone keeps private.
            let private = depth == 1 && name == "Android" && ["data", "obb"].contains(&o.filename.as_str());
            if !private {
                queue.push_back((o.handle.0, depth + 1, o.filename.clone()));
            }
        }
        job.update(json!({ "folder": handle, "items": found.iter().map(describe).collect::<Vec<_>>() }));
    }
    Ok(json!({ "unread": unread }))
}

/// Tells files of the same size apart by reading a little from the start, middle and end.
/// Good enough to show them as copies, but not to delete them: `remove_copies` compares everything.
pub async fn fingerprints(phone: &Phone, items: &[Item], job: &Job) -> Outcome<Value> {
    let mut found = Vec::new();
    for (n, item) in items.iter().enumerate() {
        job.check()?;
        job.update(json!({ "progress": { "done": n, "total": items.len() } }));
        match fingerprint(&*phone.storage(item.storage)?, item.handle).await {
            Ok(print) => found.push(json!({ "storage": item.storage, "handle": item.handle, "print": print })),
            Err(f) if f.ends_job() => return Err(f),
            Err(_) => {}
        }
    }
    Ok(json!({ "prints": found }))
}

async fn fingerprint(storage: &Storage, handle: u64) -> Outcome<String> {
    let handle = ObjectHandle(handle);
    let size = storage.get_object_info(handle).await?.size;
    let mut hash = Sha256::new();
    if size <= SMALL {
        hash.update(storage.read_range(handle, 0, size as u32).await?);
    } else {
        for offset in [0, size / 2, size - u64::from(SAMPLE)] {
            hash.update(storage.read_range(handle, offset, SAMPLE).await?);
        }
    }
    Ok(format!("{size}-{:x}", hash.finalize()))
}

/// Deletes copies for good, each only after comparing all of it with the file that stays.
pub async fn remove_copies(phone: &Phone, groups: &[Copies], job: &Job) -> Outcome<Value> {
    let _turn = turn(phone, job).await?;
    let mut meter = Meter::new(job, 0, 0);
    let mut plan = Vec::new();
    for group in groups {
        job.check()?;
        let kept = phone.storage(group.keep.storage)?.get_object_info(ObjectHandle(group.keep.handle)).await;
        let kept = match kept.map_err(Fail::from).and_then(|info| group.keep.check(&info).map(|()| info)) {
            Ok(info) => info,
            Err(f) if f.ends_job() => return Err(f),
            // Without the one that stays, the others aren't copies any more.
            Err(_) => {
                meter.fail("Copies", Fail::new("missing", "The file to keep has changed or is gone, so its copies were left alone."))?;
                continue;
            }
        };
        meter.total_bytes += kept.size * (1 + group.remove.len() as u64);
        meter.total_files += 1 + group.remove.len() as u64;
        plan.push((group, kept));
    }
    let mut removed = Vec::new();
    for (group, kept) in plan {
        let start = meter.bytes;
        meter.begin(&kept.filename);
        let original = match digest(&*phone.storage(group.keep.storage)?, group.keep.handle, &mut meter).await {
            Ok(original) => original,
            Err(f) => {
                meter.fail(&kept.filename, f)?;
                meter.end(start, kept.size * (1 + group.remove.len() as u64));
                continue;
            }
        };
        meter.end(start, kept.size);
        for item in &group.remove {
            if (item.storage, item.handle) == (group.keep.storage, group.keep.handle) {
                continue;
            }
            job.check()?;
            let start = meter.bytes;
            let storage = phone.storage(item.storage)?;
            let outcome = async {
                let info = storage.get_object_info(ObjectHandle(item.handle)).await?;
                item.check(&info)?;
                if info.is_folder() || info.size != kept.size || digest(&storage, item.handle, &mut meter).await? != original {
                    return Err(Fail::new("different", "It isn’t an exact copy, so it was left alone."));
                }
                Ok(storage.delete(ObjectHandle(item.handle)).await?)
            }
            .await;
            match outcome {
                Ok(()) => removed.push(json!({ "storage": item.storage, "handle": item.handle })),
                // Already gone is what was asked for.
                Err(f) if f.code == "missing" => removed.push(json!({ "storage": item.storage, "handle": item.handle })),
                Err(f) => meter.fail(&kept.filename, f)?,
            }
            meter.end(start, kept.size);
        }
    }
    Ok(json!({ "removed": removed, "failed": meter.failed }))
}

async fn digest(storage: &Storage, handle: u64, meter: &mut Meter<'_>) -> Outcome<[u8; 32]> {
    let start = meter.bytes;
    let mut stream = storage.download(ObjectHandle(handle), ByteRange::Full).await?;
    let (size, mut read) = (stream.size(), 0);
    let mut hash = Sha256::new();
    while let Some(chunk) = stream.next_chunk().await {
        if meter.job.cancel.is_cancelled() {
            let _ = stream.cancel(mtp_rs::DEFAULT_CANCEL_TIMEOUT).await;
            return Err(Fail::cancelled());
        }
        let chunk = chunk?;
        hash.update(&chunk);
        read += chunk.len() as u64;
        meter.report(start + read, false);
    }
    if read < size {
        return Err(Fail::new("other", "The phone sent only part of the file."));
    }
    Ok(hash.finalize().into())
}
