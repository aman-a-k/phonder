#!/bin/bash
# Builds dist/Phonder.app, plus a .dmg and a .zip, for Apple silicon and Intel Macs.
# Needs Xcode (or its command line tools) and Rust.
set -euo pipefail
cd "$(dirname "$0")/.."

VERSION="${VERSION:-1.0.3}"
export MACOSX_DEPLOYMENT_TARGET=13.0
APP=dist/Phonder.app
rm -rf dist
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources" dist/parts

for arch in arm64 x86_64; do
  rust=$([ "$arch" = arm64 ] && echo aarch64-apple-darwin || echo x86_64-apple-darwin)
  rustup target add "$rust" >/dev/null 2>&1 || true
  cargo build --release --locked --manifest-path engine/Cargo.toml --target "$rust"
  swift build -c release --package-path app --scratch-path "app/.build-$arch" \
    --triple "$arch-apple-macosx13.0" -Xlinker "-L$PWD/engine/target/$rust/release"
  cp "app/.build-$arch/$arch-apple-macosx/release/Phonder" "dist/parts/Phonder-$arch"
done
lipo -create dist/parts/Phonder-* -output "$APP/Contents/MacOS/Phonder"
strip -x "$APP/Contents/MacOS/Phonder"

icons=dist/parts/Phonder.iconset
mkdir -p "$icons"
for size in 16 32 128 256 512; do
  sips -z $size $size art/icon.png --out "$icons/icon_${size}x${size}.png" >/dev/null
  sips -z $((size * 2)) $((size * 2)) art/icon.png --out "$icons/icon_${size}x${size}@2x.png" >/dev/null
done
iconutil -c icns "$icons" -o "$APP/Contents/Resources/Phonder.icns"

sed "s/@VERSION@/$VERSION/g" app/Info.plist > "$APP/Contents/Info.plist"
cp LICENSE "$APP/Contents/Resources/"
# An ad hoc signature: enough to run on Apple silicon, but not notarized by Apple.
codesign --force --sign "${SIGN_IDENTITY:--}" "$APP"
codesign --verify --strict "$APP"

mkdir dist/parts/disk
cp -R "$APP" dist/parts/disk/
ln -s /Applications dist/parts/disk/Applications
hdiutil create -quiet -volname Phonder -srcfolder dist/parts/disk -format UDZO dist/Phonder.dmg
ditto -c -k --keepParent "$APP" dist/Phonder.zip
rm -rf dist/parts
ls -lh dist
