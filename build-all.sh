#!/bin/bash
# Builds both halves at the shared version. They are released as a matched pair because the
# wire protocol between them changes with almost every feature, so building one alone is
# almost never what you want.
set -e
ROOT="$(cd "$(dirname "$0")" && pwd)"
VERSION="$(cat "$ROOT/VERSION" | tr -d '[:space:]')"
OUT="$ROOT/dist"
GRADLE="${GRADLE:-$HOME/.gradle/wrapper/dists/gradle-9.6.1-bin/4ticwg1pgcbps2hj28r8so764/gradle-9.6.1/bin/gradle}"

echo "==> ExMachino $VERSION"
rm -rf "$OUT" && mkdir -p "$OUT"

echo "==> Building streamer (Android)"
( cd "$ROOT/streamer" && "$GRADLE" assembleDebug -q )
cp "$ROOT/streamer/app/build/outputs/apk/debug/epoccam-streamer.apk" \
   "$OUT/exmachino-streamer-v$VERSION.apk"

echo "==> Building viewer (macOS)"
( cd "$ROOT/viewer" && ./build.sh >/dev/null )
# ditto, not zip. `zip -r` FOLLOWS symlinks, and Syphon.framework is built the standard
# versioned way: Versions/Current -> A, and Headers/Resources/Syphon at the top level are
# symlinks into it. zip turned each of those into a real copy, so the released archive held
# three copies of the Mach-O and no symlinks — and a framework whose layout has been
# flattened like that no longer matches its own code signature, so the extracted app was
# broken before it ever launched. ditto is Apple's prescribed way to archive a bundle: it
# preserves symlinks, resource forks and extended attributes.
( cd "$ROOT/viewer/.build" \
  && ditto -c -k --sequesterRsrc --keepParent EpocCamViewer.app \
       "$OUT/exmachino-viewer-v$VERSION.zip" )
# Verify what actually ships, not what was built: unpack the archive somewhere clean and
# check the signature there. This is the only step that would have caught the zip bug.
VERIFY="$(mktemp -d)"
ditto -x -k "$OUT/exmachino-viewer-v$VERSION.zip" "$VERIFY"
codesign --verify --deep --strict "$VERIFY/EpocCamViewer.app" \
  || { echo "!! the ARCHIVED app fails signature verification" >&2; exit 1; }
test -L "$VERIFY/EpocCamViewer.app/Contents/Frameworks/Syphon.framework/Versions/Current" \
  || { echo "!! framework symlinks were flattened by the archiver" >&2; exit 1; }
rm -rf "$VERIFY"
echo "    archived app verifies"

echo "==> Artifacts in dist/"
ls -lh "$OUT" | tail -n +2 | awk '{print "    "$9"  "$5}'
