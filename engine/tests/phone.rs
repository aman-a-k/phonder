//! Runs the engine against a simulated phone, through the same requests the app sends.

use std::fs;
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex};
use std::time::{Duration, UNIX_EPOCH};

use phonder_engine::Engine;
use serde_json::{json, Value};

type Answer = (Value, Option<Vec<u8>>);

struct Rig {
    engine: Arc<Engine>,
    log: Arc<Mutex<Vec<Answer>>>,
    phone: PathBuf,
    mac: PathBuf,
    id: String,
    storages: Vec<u64>,
    next: std::sync::atomic::AtomicU64,
    _dir: tempfile::TempDir,
}

impl Rig {
    async fn new(serial: &str, fill: impl Fn(&Path)) -> Rig {
        let dir = tempfile::tempdir().unwrap();
        let phone = dir.path().join("phone");
        let mac = dir.path().join("mac");
        for d in [phone.join("internal"), phone.join("sdcard"), mac.clone()] {
            fs::create_dir_all(d).unwrap();
        }
        fill(&phone.join("internal"));
        let log: Arc<Mutex<Vec<Answer>>> = Arc::default();
        let sink = log.clone();
        let engine = Engine::new(Arc::new(move |v, d| {
            sink.lock().unwrap().push((v, d.map(<[u8]>::to_vec)));
        }));
        let described = engine.attach_simulated(serial, &phone).await;
        let storages = described["storages"]
            .as_array()
            .unwrap()
            .iter()
            .map(|s| s["id"].as_u64().unwrap())
            .collect();
        Rig {
            engine,
            log,
            phone: phone.join("internal"),
            mac,
            id: described["id"].as_str().unwrap().into(),
            storages,
            next: 1.into(),
            _dir: dir,
        }
    }

    fn number(&self) -> u64 {
        self.next.fetch_add(1, std::sync::atomic::Ordering::SeqCst)
    }

    async fn ask(&self, mut request: Value) -> Result<Answer, Value> {
        let id = self.number();
        request["id"] = json!(id);
        if request["phone"].is_null() {
            request["phone"] = json!(self.id);
        }
        self.engine.clone().serve(request.to_string()).await;
        let log = self.log.lock().unwrap();
        let (v, d) = log
            .iter()
            .rev()
            .find(|(v, _)| v["id"] == json!(id) && (!v["ok"].is_null() || !v["error"].is_null() || v.get("ok").is_some()))
            .expect("every request is answered")
            .clone();
        if v["error"].is_null() { Ok((v["ok"].clone(), d)) } else { Err(v["error"].clone()) }
    }

    async fn list(&self, folder: u64) -> Vec<Value> {
        self.ask(json!({ "op": "list", "storage": self.storages[0], "folder": folder }))
            .await
            .unwrap()
            .0
            .as_array()
            .unwrap()
            .clone()
    }

    /// Finds an item by path and returns its handle.
    async fn at(&self, path: &str) -> u64 {
        let mut folder = 0;
        for part in path.split('/') {
            folder = self
                .list(folder)
                .await
                .iter()
                .find(|i| i["name"] == part)
                .unwrap_or_else(|| panic!("{path} is not on the phone"))["handle"]
                .as_u64()
                .unwrap();
        }
        folder
    }

    async fn item(&self, path: &str) -> Value {
        json!({ "storage": self.storages[0], "handle": self.at(path).await })
    }

    fn place(&self, folder: u64) -> Value {
        json!({ "phone": self.id, "storage": self.storages[0], "folder": folder })
    }
}

fn write(path: PathBuf, body: impl AsRef<[u8]>) {
    fs::create_dir_all(path.parent().unwrap()).unwrap();
    fs::write(path, body).unwrap();
}

fn read(path: impl AsRef<Path>) -> String {
    fs::read_to_string(path.as_ref()).unwrap_or_else(|e| panic!("{:?}: {e}", path.as_ref()))
}

/// Every name in a folder, hidden ones included, so leftovers show up.
fn names(dir: &Path) -> Vec<String> {
    let mut n: Vec<_> = fs::read_dir(dir)
        .unwrap()
        .map(|e| e.unwrap().file_name().to_string_lossy().into_owned())
        .collect();
    n.sort();
    n
}

#[tokio::test(flavor = "multi_thread")]
async fn lists_with_dates_and_sizes() {
    let rig = Rig::new("list", |p| {
        write(p.join("DCIM/a.jpg"), "12345");
        fs::File::options()
            .write(true)
            .open(p.join("DCIM/a.jpg"))
            .unwrap()
            .set_modified(UNIX_EPOCH + Duration::from_secs(1_710_513_022))
            .unwrap();
    })
    .await;
    assert_eq!(rig.storages.len(), 2);
    let top = rig.list(0).await;
    assert_eq!((&top[0]["name"], &top[0]["folder"]), (&json!("DCIM"), &json!(true)));
    let photo = &rig.list(top[0]["handle"].as_u64().unwrap()).await[0];
    assert_eq!(photo["size"], 5);
    assert_eq!(photo["modified"], 1_710_513_022);
}

#[tokio::test(flavor = "multi_thread")]
async fn downloads_a_folder_and_keeps_dates() {
    let rig = Rig::new("down", |p| {
        write(p.join("Trip/day 1/a.txt"), "a");
        write(p.join("Trip/b.bin"), vec![7u8; 3_000_000]);
        write(p.join("Trip/empty.txt"), "");
        fs::create_dir_all(p.join("Trip/nothing")).unwrap();
        fs::File::options()
            .write(true)
            .open(p.join("Trip/b.bin"))
            .unwrap()
            .set_modified(UNIX_EPOCH + Duration::from_secs(1_600_000_000))
            .unwrap();
    })
    .await;
    let r = rig
        .ask(json!({ "op": "download", "items": [rig.item("Trip").await], "to": rig.mac }))
        .await
        .unwrap()
        .0;
    assert_eq!(r["failed"], json!([]));
    let trip = rig.mac.join("Trip");
    assert_eq!(names(&trip), ["b.bin", "day 1", "empty.txt", "nothing"]);
    assert_eq!(read(trip.join("day 1/a.txt")), "a");
    assert_eq!(fs::read(trip.join("b.bin")).unwrap(), vec![7u8; 3_000_000]);
    let date = fs::metadata(trip.join("b.bin")).unwrap().modified().unwrap();
    assert_eq!(date, UNIX_EPOCH + Duration::from_secs(1_600_000_000));
    // The last progress report is complete.
    let log = rig.log.lock().unwrap();
    let last = log.iter().rev().find(|(v, _)| v["progress"].is_object()).unwrap();
    assert_eq!(last.0["progress"]["done"], 3_000_001);
    assert_eq!(last.0["progress"]["files"], 3);
}

#[tokio::test(flavor = "multi_thread")]
async fn download_clashes() {
    let rig = Rig::new("downclash", |p| write(p.join("a.txt"), "new")).await;
    write(rig.mac.join("a.txt"), "old");
    let item = rig.item("a.txt").await;
    let ask = |clash: &str| rig.ask(json!({ "op": "download", "items": [item], "to": rig.mac, "clash": clash }));
    ask("skip").await.unwrap();
    assert_eq!(read(rig.mac.join("a.txt")), "old");
    ask("keepBoth").await.unwrap();
    assert_eq!(read(rig.mac.join("a 2.txt")), "new");
    assert_eq!(read(rig.mac.join("a.txt")), "old");
    ask("replace").await.unwrap();
    assert_eq!(read(rig.mac.join("a.txt")), "new");
    assert_eq!(names(&rig.mac), ["a 2.txt", "a.txt"]);
}

#[tokio::test(flavor = "multi_thread")]
async fn uploads_a_folder_without_mac_clutter() {
    let rig = Rig::new("up", |p| fs::create_dir_all(p.join("Documents")).unwrap()).await;
    write(rig.mac.join("Work/notes: 1.txt"), "n");
    write(rig.mac.join("Work/.DS_Store"), "x");
    write(rig.mac.join("Work/deep/er/big.bin"), vec![3u8; 5_000_001]);
    write(rig.mac.join("Work/empty"), "");
    let docs = rig.at("Documents").await;
    let r = rig
        .ask(json!({ "op": "upload", "to": rig.place(docs), "items": [{ "path": rig.mac.join("Work") }] }))
        .await
        .unwrap()
        .0;
    assert_eq!(r["failed"], json!([]));
    let work = rig.phone.join("Documents/Work");
    assert_eq!(names(&work), ["deep", "empty", "notes_ 1.txt"]);
    assert_eq!(fs::read(work.join("deep/er/big.bin")).unwrap(), vec![3u8; 5_000_001]);
}

#[tokio::test(flavor = "multi_thread")]
async fn upload_clashes_and_merging() {
    let rig = Rig::new("upclash", |p| {
        write(p.join("Work/a.txt"), "old");
        write(p.join("Work/phone only.txt"), "keep me");
    })
    .await;
    write(rig.mac.join("Work/A.txt"), "new");
    write(rig.mac.join("Work/b.txt"), "b");
    let ask = |clash: &str| {
        rig.ask(json!({ "op": "upload", "to": rig.place(0), "clash": clash,
                        "items": [{ "path": rig.mac.join("Work") }] }))
    };
    let work = rig.phone.join("Work");
    ask("skip").await.unwrap();
    assert_eq!(names(&work), ["a.txt", "b.txt", "phone only.txt"]);
    assert_eq!(read(work.join("a.txt")), "old");
    ask("replace").await.unwrap();
    assert_eq!(names(&work), ["A.txt", "b.txt", "phone only.txt"]);
    assert_eq!(read(work.join("A.txt")), "new");
    ask("keepBoth").await.unwrap();
    assert_eq!(names(&rig.phone), ["Work", "Work 2"]);
    assert_eq!(names(&rig.phone.join("Work 2")), ["A.txt", "b.txt"]);
}

#[tokio::test(flavor = "multi_thread")]
async fn edits_items() {
    let rig = Rig::new("edit", |p| {
        write(p.join("a.txt"), "a");
        write(p.join("b.txt"), "b");
        write(p.join("Old/c.txt"), "c");
    })
    .await;
    let made = rig.ask(json!({ "op": "newFolder", "to": rig.place(0), "name": "Old" })).await.unwrap().0;
    assert_eq!(made["name"], "Old 2");
    let a = rig.at("a.txt").await;
    let rename = |name: &str| rig.ask(json!({ "op": "rename", "storage": rig.storages[0], "handle": a, "name": name }));
    assert_eq!(rename("B.TXT").await.unwrap_err()["code"], "exists");
    rename("A.txt").await.unwrap();
    rename("z.txt").await.unwrap();
    assert_eq!(names(&rig.phone), ["Old", "Old 2", "b.txt", "z.txt"]);
    let items = [rig.item("Old").await, rig.item("b.txt").await];
    rig.ask(json!({ "op": "delete", "items": items })).await.unwrap();
    assert_eq!(names(&rig.phone), ["Old 2", "z.txt"]);
}

#[tokio::test(flavor = "multi_thread")]
async fn moves_and_copies() {
    let rig = Rig::new("move", |p| {
        write(p.join("a.txt"), "top");
        write(p.join("Box/a.txt"), "boxed");
        write(p.join("Dir/in/x.txt"), "x");
    })
    .await;
    let boxed = rig.at("Box").await;
    let go = |item: Value, folder: u64, copy: bool, clash: &str| {
        rig.ask(json!({ "op": "relocate", "items": [item], "to": rig.place(folder), "copy": copy, "clash": clash }))
    };
    // Skipping a move leaves both sides alone.
    go(rig.item("a.txt").await, boxed, false, "skip").await.unwrap();
    assert_eq!(read(rig.phone.join("a.txt")), "top");
    assert_eq!(read(rig.phone.join("Box/a.txt")), "boxed");
    go(rig.item("a.txt").await, boxed, true, "keepBoth").await.unwrap();
    assert_eq!(read(rig.phone.join("Box/a 2.txt")), "top");
    go(rig.item("a.txt").await, boxed, false, "replace").await.unwrap();
    assert_eq!(read(rig.phone.join("Box/a.txt")), "top");
    assert_eq!(names(&rig.phone.join("Box")), ["a 2.txt", "a.txt"]);
    assert_eq!(names(&rig.phone), ["Box", "Dir"]);
    // A folder must not swallow itself.
    let inside = rig.at("Dir/in").await;
    let r = go(rig.item("Dir").await, inside, false, "keepBoth").await.unwrap().0;
    assert_eq!(r["failed"].as_array().unwrap().len(), 1);
    assert_eq!(read(rig.phone.join("Dir/in/x.txt")), "x");
    go(rig.item("Dir").await, boxed, false, "keepBoth").await.unwrap();
    assert_eq!(read(rig.phone.join("Box/Dir/in/x.txt")), "x");
    // To the SD card.
    let card = json!({ "phone": rig.id, "storage": rig.storages[1], "folder": 0 });
    rig.ask(json!({ "op": "relocate", "items": [rig.item("Box").await], "to": card })).await.unwrap();
    let sd = rig.phone.parent().unwrap().join("sdcard");
    assert_eq!(read(sd.join("Box/Dir/in/x.txt")), "x");
    assert!(names(&rig.phone).is_empty());
}

#[tokio::test(flavor = "multi_thread")]
async fn moving_onto_a_folder_merges() {
    let rig = Rig::new("merge", |p| {
        write(p.join("Work/a.txt"), "new");
        write(p.join("Box/Work/b.txt"), "b");
    })
    .await;
    let boxed = rig.at("Box").await;
    rig.ask(json!({ "op": "relocate", "items": [rig.item("Work").await], "to": rig.place(boxed), "clash": "replace" }))
        .await
        .unwrap();
    assert_eq!(names(&rig.phone.join("Box/Work")), ["a.txt", "b.txt"]);
    assert_eq!(names(&rig.phone), ["Box"]);
}

#[tokio::test(flavor = "multi_thread")]
async fn moving_a_folder_can_keep_both() {
    let rig = Rig::new("both", |p| {
        write(p.join("Work/a.txt"), "new");
        write(p.join("Box/Work/b.txt"), "b");
    })
    .await;
    let (boxed, item) = (rig.at("Box").await, rig.item("Work").await);
    let done = rig
        .ask(json!({ "op": "relocate", "items": [item.clone()], "to": rig.place(boxed), "clash": "keepBoth" }))
        .await
        .unwrap()
        .0;
    assert_eq!(names(&rig.phone.join("Box/Work")), ["b.txt"]);
    assert_eq!(names(&rig.phone.join("Box/Work 2")), ["a.txt"]);
    assert_eq!(names(&rig.phone), ["Box"]);
    assert_eq!(done["moved"], json!([{ "from": item["handle"], "handle": item["handle"], "name": "Work 2" }]));
}

#[tokio::test(flavor = "multi_thread")]
async fn moves_what_the_app_already_knows() {
    let rig = Rig::new("known", |p| {
        write(p.join("a.txt"), "new");
        write(p.join("Box/a.txt"), "old");
        write(p.join("Box/In/c.txt"), "c");
    })
    .await;
    let boxed = rig.at("Box").await;
    let mut item = rig.item("a.txt").await;
    item["known"] = json!({ "name": "a.txt", "folder": false, "parent": 0 });
    let done = rig.ask(json!({ "op": "relocate", "items": [item], "to": rig.place(boxed) })).await.unwrap().0;
    assert_eq!(done["moved"][0]["name"], "a 2.txt");
    assert_eq!(names(&rig.phone.join("Box")), ["In", "a 2.txt", "a.txt"]);

    // A folder still can't go inside itself.
    let mut own = rig.item("Box").await;
    own["known"] = json!({ "name": "Box", "folder": true, "parent": 0 });
    let inside = rig.at("Box/In").await;
    let done = rig.ask(json!({ "op": "relocate", "items": [own], "to": rig.place(inside) })).await.unwrap().0;
    assert_eq!(done["failed"].as_array().unwrap().len(), 1);
}

#[tokio::test(flavor = "multi_thread")]
async fn duplicates_like_finder() {
    let rig = Rig::new("dup", |p| {
        write(p.join("a.txt"), "a");
        write(p.join("Dir/x.txt"), "x");
    })
    .await;
    let items = [rig.item("a.txt").await, rig.item("Dir").await];
    rig.ask(json!({ "op": "duplicate", "items": items, "to": rig.place(0) })).await.unwrap();
    assert_eq!(names(&rig.phone), ["Dir", "Dir copy", "a copy.txt", "a.txt"]);
    assert_eq!(read(rig.phone.join("Dir copy/x.txt")), "x");
}

#[tokio::test(flavor = "multi_thread")]
async fn searches_measures_and_reads() {
    let rig = Rig::new("search", |p| {
        write(p.join("DCIM/Camera/Beach Day.jpg"), "0123456789");
        write(p.join("Android/data/beach.db"), "no");
        write(p.join("beach.txt"), "x");
    })
    .await;
    let r = rig
        .ask(json!({ "op": "search", "storage": rig.storages[0], "folder": 0, "text": "BEACH" }))
        .await
        .unwrap()
        .0;
    assert_eq!(r["count"], 2);
    let paths: Vec<_> = rig
        .log
        .lock()
        .unwrap()
        .iter()
        .filter(|(v, _)| v["found"].is_object())
        .map(|(v, _)| v["found"]["path"].as_array().unwrap().len())
        .collect();
    assert_eq!(paths, [0, 2]);
    let m = rig.ask(json!({ "op": "measure", "items": [rig.item("DCIM").await] })).await.unwrap().0;
    assert_eq!(m, json!({ "bytes": 10, "files": 1, "folders": 1 }));
    let photo = rig.at("DCIM/Camera/Beach Day.jpg").await;
    let part = rig
        .ask(json!({ "op": "read", "storage": rig.storages[0], "handle": photo, "offset": 3, "length": 4 }))
        .await
        .unwrap()
        .1;
    assert_eq!(part.unwrap(), b"3456");
}

#[tokio::test(flavor = "multi_thread")]
async fn cancelling_leaves_no_partial_file() {
    let rig = Arc::new(Rig::new("cancel", |p| write(p.join("big.bin"), vec![1u8; 300_000_000])).await);
    let item = rig.item("big.bin").await;
    let id = 9000;
    let request = json!({ "id": id, "op": "download", "phone": rig.id, "items": [item], "to": rig.mac });
    let running = tokio::spawn(rig.engine.clone().serve(request.to_string()));
    loop {
        tokio::time::sleep(Duration::from_millis(1)).await;
        if rig.log.lock().unwrap().iter().any(|(v, _)| v["id"] == id && v["progress"].is_object()) {
            break;
        }
    }
    rig.engine.clone().serve(json!({ "id": 9001, "op": "cancel", "target": id }).to_string()).await;
    running.await.unwrap();
    let log = rig.log.lock().unwrap();
    let end = log.iter().find(|(v, _)| v["id"] == id && v["error"].is_object());
    assert_eq!(end.expect("cancelled before it finished").0["error"]["code"], "cancelled");
    assert!(names(&rig.mac).is_empty());
}

#[tokio::test(flavor = "multi_thread")]
async fn unknown_phones_and_bad_requests_are_answered() {
    let rig = Rig::new("bad", |_| {}).await;
    let e = rig.ask(json!({ "op": "storages", "phone": "nope" })).await.unwrap_err();
    assert_eq!(e["code"], "disconnected");
    assert_eq!(rig.ask(json!({ "op": "explode" })).await.unwrap_err()["code"], "other");
}

#[tokio::test(flavor = "multi_thread")]
async fn finds_and_removes_only_exact_copies() {
    // Alike at the start, middle and end, but not in between.
    let big: Vec<u8> = (0..3_000_000u32).map(|n| (n % 251) as u8).collect();
    let mut other = big.clone();
    other[600_000] ^= 1;
    let rig = Rig::new("copies", |p| {
        write(p.join("keep.bin"), "");
        fs::write(p.join("keep.bin"), &big).unwrap();
        fs::write(p.join("keep (1).bin"), &big).unwrap();
        fs::write(p.join("almost.bin"), &other).unwrap();
        write(p.join("Dir/deep/x.txt"), "x");
        write(p.join("Android/data/secret.txt"), "s");
        write(p.join("Android/media/chat.txt"), "c");
    })
    .await;
    let before = rig.log.lock().unwrap().len();
    rig.ask(json!({ "op": "scan", "storage": rig.storages[0] })).await.unwrap();
    let seen: Vec<String> = rig.log.lock().unwrap()[before..]
        .iter()
        .flat_map(|(v, _)| {
            let text = v.to_string();
            ["x.txt", "chat.txt", "secret.txt"].into_iter().filter(move |n| text.contains(n)).map(String::from).collect::<Vec<_>>()
        })
        .collect();
    assert_eq!(seen.len(), 2, "{seen:?}");
    assert!(!seen.contains(&"secret.txt".to_string()));

    let (keep, copy, almost) = (rig.item("keep.bin").await, rig.item("keep (1).bin").await, rig.item("almost.bin").await);
    let prints = rig.ask(json!({ "op": "fingerprints", "items": [keep, copy, almost] })).await.unwrap().0;
    let print = |n: usize| prints["prints"][n]["print"].clone();
    assert_eq!(print(0), print(1));
    assert_eq!(print(0), print(2), "the samples can’t tell these apart");
    let done = rig
        .ask(json!({ "op": "removeCopies", "groups": [{ "keep": keep, "remove": [keep, copy, almost] }] }))
        .await
        .unwrap()
        .0;
    assert_eq!(done["removed"].as_array().unwrap().len(), 1);
    assert_eq!(done["failed"].as_array().unwrap().len(), 1);
    assert_eq!(names(&rig.phone), ["Android", "Dir", "almost.bin", "keep.bin"]);

    // Something else than what was chosen stays.
    let mut other = almost.clone();
    other["was"] = json!({ "name": "old.bin", "size": 3_000_000 });
    let done = rig.ask(json!({ "op": "delete", "items": [other] })).await.unwrap().0;
    assert_eq!(done["failed"].as_array().unwrap().len(), 1);
    other["was"]["name"] = json!("almost.bin");
    rig.ask(json!({ "op": "delete", "items": [other] })).await.unwrap();
    assert_eq!(names(&rig.phone), ["Android", "Dir", "keep.bin"]);
}
