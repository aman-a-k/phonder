//! Phonder's engine: finds phones on USB, and lists, copies and edits what is on them.
//!
//! The app talks to it in JSON through two C functions (see `app/Sources/CPhonder/include/phonder_engine.h`).

mod devices;
mod fail;
mod names;
mod ops;
mod scan;
mod transfer;

use std::collections::HashMap;
use std::ffi::{c_char, CStr};
use std::path::PathBuf;
use std::sync::{Arc, Mutex, OnceLock};

use mtp_rs::CancelToken;
use serde::Deserialize;
use serde_json::{json, Value};

pub use devices::Phone;
pub use fail::{Fail, Outcome};

/// Receives every answer and event: JSON, plus an optional binary payload.
pub type Sink = Arc<dyn Fn(Value, Option<&[u8]>) + Send + Sync>;

pub struct Engine {
    pub(crate) sink: Sink,
    pub(crate) phones: Mutex<HashMap<String, Arc<Phone>>>,
    pub(crate) reconnect: Mutex<Vec<String>>,
    running: Mutex<HashMap<u64, CancelToken>>,
}

#[derive(Deserialize)]
struct Envelope {
    id: u64,
    #[serde(flatten)]
    request: ops::Request,
}

/// What a request can use while it runs.
#[derive(Clone)]
pub struct Job {
    pub id: u64,
    pub cancel: CancelToken,
    pub sink: Sink,
}

impl Job {
    pub fn check(&self) -> Outcome<()> {
        if self.cancel.is_cancelled() {
            Err(Fail::cancelled())
        } else {
            Ok(())
        }
    }

    pub fn update(&self, mut body: Value) {
        body["id"] = json!(self.id);
        (self.sink)(body, None);
    }
}

impl Engine {
    pub fn new(sink: Sink) -> Arc<Self> {
        Arc::new(Engine {
            sink,
            phones: Mutex::default(),
            reconnect: Mutex::default(),
            running: Mutex::default(),
        })
    }

    pub fn emit(&self, event: Value) {
        (self.sink)(event, None);
    }

    pub(crate) fn phone(&self, id: &str) -> Outcome<Arc<Phone>> {
        self.phones
            .lock()
            .unwrap()
            .get(id)
            .cloned()
            .ok_or_else(|| Fail::new("disconnected", "The phone was disconnected."))
    }

    /// Runs one request and sends its answer.
    pub async fn serve(self: Arc<Self>, text: String) {
        let Envelope { id, request } = match serde_json::from_str(&text) {
            Ok(e) => e,
            Err(e) => {
                let id = serde_json::from_str::<Value>(&text)
                    .ok()
                    .and_then(|v| v["id"].as_u64());
                let fail = Fail::new("other", format!("Bad request: {e}"));
                self.emit(json!({ "id": id, "error": fail.to_json() }));
                return;
            }
        };
        if let ops::Request::Cancel { target } = request {
            if let Some(token) = self.running.lock().unwrap().get(&target) {
                token.cancel();
            }
            return;
        }
        let job = Job { id, cancel: CancelToken::new(), sink: self.sink.clone() };
        self.running.lock().unwrap().insert(id, job.cancel.clone());
        let phone_id = request.phone().map(str::to_owned);
        let outcome = ops::run(&self, &job, request).await;
        self.running.lock().unwrap().remove(&id);
        match outcome {
            Ok((value, data)) => {
                (self.sink)(json!({ "id": id, "ok": value }), data.as_deref())
            }
            Err(fail) => {
                if fail.code == "disconnected" {
                    if let Some(p) = phone_id {
                        self.drop_phone(&p);
                    }
                }
                self.emit(json!({ "id": id, "error": fail.to_json() }));
            }
        }
    }
}

// The C interface.

type Callback = extern "C" fn(*const u8, usize, *const u8, usize);

static ENGINE: OnceLock<(tokio::runtime::Runtime, Arc<Engine>)> = OnceLock::new();

/// # Safety
/// `demo_dir` must be null or a valid C string.
#[no_mangle]
pub unsafe extern "C" fn phonder_start(callback: Callback, demo_dir: *const c_char) {
    let demo = (!demo_dir.is_null())
        .then(|| PathBuf::from(CStr::from_ptr(demo_dir).to_string_lossy().into_owned()));
    ENGINE.get_or_init(|| {
        let runtime = tokio::runtime::Builder::new_multi_thread()
            .worker_threads(4)
            .thread_name("phonder-engine")
            .enable_all()
            .build()
            .expect("the engine's threads could not be started");
        let sink: Sink = Arc::new(move |value, data| {
            let text = value.to_string();
            let (ptr, len) = data.map_or((std::ptr::null(), 0), |d| (d.as_ptr(), d.len()));
            callback(text.as_ptr(), text.len(), ptr, len);
        });
        let engine = Engine::new(sink);
        if let Some(dir) = demo {
            devices::register_demo("DEMO0001", &dir, true);
        }
        runtime.spawn(devices::watch(engine.clone()));
        (runtime, engine)
    });
}

/// # Safety
/// `json` must be a valid C string.
#[no_mangle]
pub unsafe extern "C" fn phonder_send(json: *const c_char) {
    let text = CStr::from_ptr(json).to_string_lossy().into_owned();
    if let Some((runtime, engine)) = ENGINE.get() {
        runtime.spawn(engine.clone().serve(text));
    }
}
