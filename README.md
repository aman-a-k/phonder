<img src="art/icon.png" width="96" alt="">

# Phonder

A Finder-style Mac app for the files on your Android phone. Plug the phone in over USB and browse it in
icons, list, columns or gallery, with drag and drop, Quick Look, search, tabs and Finder's shortcuts.
Nothing has to be installed on the phone.

Its Overview shows what takes up space: large files, duplicates (also under other names), cache, and
suggestions for what can go. Duplicates are compared byte for byte before one is deleted.

**[Download](https://github.com/aman-a-k/phonder/releases/latest)** · [Website](https://phonder.vercel.app)

Needs macOS 13 or later, on Apple silicon or Intel.

## Opening it the first time

Phonder isn't notarized by Apple, so macOS blocks it once. Drag it to Applications, open it, then go to
**System Settings → Privacy & Security** and click **Open Anyway**.

## Connecting a phone

1. Use a cable that carries data. Many only charge.
2. Unlock the phone.
3. Swipe down, tap the USB notification and choose **File transfer** (also called **Manage files** or **MTP**).

Phonder says so if the phone is only charging, is locked, or is in use by another app.

## Deleting

Phones have no Trash over USB, so ⌘⌫ moves items to a folder named **Deleted** on the phone, without asking. They keep
using space there until you empty it.

| Keys | |
| --- | --- |
| ⌘⌫ | Move to Deleted. In the Deleted folder: delete for good |
| ⌘Z | Undo the move |
| ⇧⌘⌫ | Empty the Deleted folder |
| ⌥⌘⌫ | Delete immediately, without moving to Deleted |

Right-click an item in Deleted and choose **Put Back** to return it to where it was.

## What it can't do

- Undo **Delete Immediately** or **Empty Deleted**. Phones have no Trash over USB.
- Open `Android/data` and `Android/obb`. Android keeps them private from every USB app.
- Paste into Finder. Drag items there or use **Save to Mac** (⌘S) instead.
- Connect over Wi-Fi.

## How it works

- `engine/` is a Rust library that finds phones and copies files, built on [mtp-rs](https://github.com/vdavid/mtp-rs).
  macOS starts a helper (`ptpcamerad`) that claims every phone as if it were a camera. The engine stops it when it is
  in the way. macOS starts it again whenever a camera app needs it.
- `app/` is the AppKit app. It talks to the engine in JSON through
  [two C functions](app/Sources/CPhonder/include/phonder_engine.h).
- `site/` is the website.

## Building

With Xcode and [Rust](https://rustup.rs) installed:

```sh
./scripts/build.sh          # makes dist/Phonder.app, .dmg and .zip
cargo test --manifest-path engine/Cargo.toml
```

To try the app without a phone, point it at a folder of made-up contents:

```sh
pip install pillow numpy piexif
python3 scripts/demo.py /tmp/demo
PHONDER_DEMO=/tmp/demo dist/Phonder.app/Contents/MacOS/Phonder
```

Adding `PHONDER_SELFTEST=/tmp/report` makes the app test itself against that folder and take pictures of every view.
It quits when done. Every push does this on a Mac, and pushing a tag such as `v1.0.1` publishes a release.

## License

[MIT](LICENSE)
