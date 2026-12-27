//! Failures, in terms the app can explain to a person.

use serde_json::{json, Value};

#[derive(Debug, Clone)]
pub struct Fail {
    pub code: &'static str,
    pub message: String,
}

pub type Outcome<T> = Result<T, Fail>;

impl Fail {
    pub fn new(code: &'static str, message: impl Into<String>) -> Self {
        Fail { code, message: message.into() }
    }

    pub fn cancelled() -> Self {
        Fail::new("cancelled", "Cancelled.")
    }

    pub fn to_json(&self) -> Value {
        json!({ "code": self.code, "message": self.message })
    }

    /// Whether carrying on with the next file would only fail the same way.
    pub fn ends_job(&self) -> bool {
        matches!(self.code, "cancelled" | "disconnected" | "phoneFull" | "macFull")
    }
}

impl From<mtp_rs::Error> for Fail {
    fn from(e: mtp_rs::Error) -> Self {
        use mtp_rs::Error as E;
        match e {
            E::NotFound | E::StaleHandle => {
                Fail::new("missing", "The item is no longer on the phone.")
            }
            E::AccessDenied => Fail::new("denied", "The phone doesn’t allow this here."),
            E::ExclusiveAccess => Fail::new("inUse", "Another app is using the phone."),
            E::Unsupported => Fail::new("unsupported", "This phone doesn’t support that."),
            E::Busy => Fail::new("busy", "The phone is busy. Try again in a moment."),
            E::StorageFull => Fail::new("phoneFull", "The phone doesn’t have enough free space."),
            E::Cancelled => Fail::cancelled(),
            E::Disconnected | E::NoDevice | E::DeviceReset => {
                Fail::new("disconnected", "The phone was disconnected.")
            }
            E::Timeout | E::NoAnswer | E::NoAnswerAfterData => Fail::new(
                "timeout",
                "The phone stopped responding. Unlock it, or unplug it and plug it in again.",
            ),
            E::NameTooLong { .. } => Fail::new("name", "The name is too long for the phone."),
            E::AlreadyExists => {
                Fail::new("exists", "An item with that name already exists there.")
            }
            other => Fail::new("other", format!("The phone reported a problem ({other}).")),
        }
    }
}

impl From<mtp_rs::UploadError> for Fail {
    fn from(e: mtp_rs::UploadError) -> Self {
        e.source.into()
    }
}

impl From<std::io::Error> for Fail {
    fn from(e: std::io::Error) -> Self {
        use std::io::ErrorKind as K;
        match e.kind() {
            K::NotFound => Fail::new("missing", "The item is no longer on this Mac."),
            K::PermissionDenied => Fail::new(
                "macDenied",
                "Phonder doesn’t have permission to use that folder on this Mac.",
            ),
            K::StorageFull => Fail::new("macFull", "This Mac doesn’t have enough free space."),
            _ => Fail::new("macError", format!("This Mac reported a problem ({e}).")),
        }
    }
}
