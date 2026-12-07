#!/bin/bash
set -e
PROJ="$(cd "$(dirname "$0")" && pwd)"
# Shared version, read from the repo root — see streamer/app/build.gradle for the rationale.
VERSION="$(cat "$PROJ/../VERSION" | tr -d '[:space:]')"
SDK=$(xcrun --show-sdk-path)
MIN=11.0
BUILD="$PROJ/.build"
APP="$BUILD/EpocCamViewer.app"
MACOS="$APP/Contents/MacOS"
FW="$APP/Contents/Frameworks"
RES="$APP/Contents/Resources"

echo "==> Cleaning build dir"
rm -rf "$BUILD"
mkdir -p "$MACOS" "$FW" "$RES"

# NDI: base SDK by default. The Advanced SDK adds H.264 passthrough, but its development
# license stops delivering the stream after 30 minutes on desktop (silently — the sender
# keeps reporting success while receivers get nothing), so it is opt-in and must not be
# used for shows without a commercial license.
#   ./build.sh                      -> base SDK, SpeedHQ only, no time limit
#   USE_NDI_ADVANCED=1 ./build.sh   -> Advanced SDK, adds H.264 passthrough, 30-min trial
if [ "${USE_NDI_ADVANCED:-0}" = "1" ]; then
  NDI_SDK="/Library/NDI Advanced SDK for Apple"
  NDI_LIB="libndi_advanced.dylib"
  NDI_DEFINE="-DNDI_ADVANCED=1"
  echo "==> NDI: Advanced SDK (H.264 passthrough enabled — 30-MINUTE TRIAL LIMIT)"
else
  NDI_SDK="/Library/NDI SDK for Apple"
  NDI_LIB="libndi.dylib"
  NDI_DEFINE=""
  echo "==> NDI: base SDK (SpeedHQ only, no time limit)"
fi
if [ ! -f "$NDI_SDK/lib/macOS/$NDI_LIB" ]; then
  echo "!! NDI SDK not found at $NDI_SDK — install it from ndi.video" >&2
  exit 1
fi

echo "==> Copying $NDI_LIB"
cp "$NDI_SDK/lib/macOS/$NDI_LIB" "$FW/"
# Its install name is already @rpath/libndi.dylib, and the binary below is linked with
# an @executable_path/../Frameworks rpath, so no install_name_tool fixup is needed.

echo "==> Copying Syphon.framework"
cp -R "$PROJ/Frameworks/Syphon.framework" "$FW/"
install_name_tool -id \
  "@rpath/Syphon.framework/Versions/A/Syphon" \
  "$FW/Syphon.framework/Versions/A/Syphon"

echo "==> Compiling SyphonBridge.m (arm64 + x86_64)"
OBJDIR="$BUILD/obj"
mkdir -p "$OBJDIR/arm64" "$OBJDIR/x86_64"

for ARCH in arm64 x86_64; do
  clang \
    -arch $ARCH \
    -isysroot "$SDK" \
    -mmacosx-version-min=$MIN \
    -fobjc-arc \
    -fmodules \
    -F"$PROJ/Frameworks" \
    -I"$PROJ/Sources" \
    -c "$PROJ/Sources/SyphonBridge.m" \
    -o "$OBJDIR/$ARCH/SyphonBridge.o"

  clang \
    -arch $ARCH \
    -isysroot "$SDK" \
    -mmacosx-version-min=$MIN \
    -fobjc-arc \
    -fmodules \
    -F"$PROJ/Frameworks" \
    -I"$PROJ/Sources" \
    -I"$NDI_SDK/include" \
    $NDI_DEFINE \
    -c "$PROJ/Sources/NDIBridge.m" \
    -o "$OBJDIR/$ARCH/NDIBridge.o"
done

echo "==> Compiling Swift sources (arm64 + x86_64)"
SWIFT_SRCS=(
  "$PROJ/Sources/main.swift"
  "$PROJ/Sources/Protocol.swift"
  "$PROJ/Sources/VideoDecoder.swift"
  "$PROJ/Sources/Connection.swift"
  "$PROJ/Sources/Browser.swift"
  "$PROJ/Sources/VideoView.swift"
  "$PROJ/Sources/AppDelegate.swift"
)

for ARCH in arm64 x86_64; do
  swiftc \
    -target $ARCH-apple-macos$MIN \
    -sdk "$SDK" \
    -import-objc-header "$PROJ/BridgingHeader.h" \
    -F"$PROJ/Frameworks" \
    -Xlinker -rpath -Xlinker @executable_path/../Frameworks \
    "${SWIFT_SRCS[@]}" \
    "$OBJDIR/$ARCH/SyphonBridge.o" \
    "$OBJDIR/$ARCH/NDIBridge.o" \
    "$NDI_SDK/lib/macOS/$NDI_LIB" \
    -framework Cocoa \
    -framework AVFoundation \
    -framework CoreVideo \
    -framework CoreMedia \
    -framework VideoToolbox \
    -framework OpenGL \
    -framework IOSurface \
    -framework Network \
    -framework Syphon \
    -o "$OBJDIR/$ARCH/EpocCamViewer"
done

echo "==> Creating universal binary"
lipo -create \
  "$OBJDIR/arm64/EpocCamViewer" \
  "$OBJDIR/x86_64/EpocCamViewer" \
  -output "$MACOS/EpocCamViewer"

echo "==> Copying Info.plist"
cp "$PROJ/Resources/Info.plist" "$APP/Contents/Info.plist"
# Info.plist is a template: the version in it is a placeholder, stamped here so the bundle
# can never disagree with VERSION.
/usr/libexec/PlistBuddy -c "Set :CFBundleShortVersionString $VERSION" "$APP/Contents/Info.plist"
/usr/libexec/PlistBuddy -c "Set :CFBundleVersion $VERSION" "$APP/Contents/Info.plist"
echo "==> Version $VERSION"
cp "$PROJ/Resources/AppIcon.icns" "$RES/"

# Signing must be the LAST step: lipo, the PlistBuddy version stamp, install_name_tool and
# the icon copy all mutate the bundle, and any of them invalidates a signature made before
# them. The bundle used to ship unsigned, which worked only on machines that had already
# built or run it:
#   - lipo strips the ad-hoc signature the linker gives each arm64 slice, and unsigned arm64
#     code will not run at all on Apple Silicon;
#   - a bundle downloaded from a release is quarantined, and Gatekeeper rejects an unsigned
#     one outright;
#   - TCC keys permissions (Local Network, needed for mDNS discovery, and therefore for the
#     app to find any phone) to a code identity. An unsigned app has none, so the grant does
#     not stick — the app launches and silently discovers nothing.
# Nested code is signed before the bundle that contains it, which is why --deep is not used.
# SIGN_ID can be set to a Developer ID to produce a distributable build; the default "-" is
# an ad-hoc signature, which is enough for everything above except Gatekeeper on download.
SIGN_ID="${SIGN_ID:--}"
echo "==> Signing (${SIGN_ID})"
# Strictly inside-out, innermost Mach-O first. Signing a bundle validates the code nested
# inside it, so signing Syphon.framework (or Versions/A) while its own binary is unsigned
# fails with "code object is not signed at all / In subcomponent: .../Versions/A/Syphon",
# which reads like a verification error rather than an ordering mistake.
codesign --force --sign "$SIGN_ID" "$FW/Syphon.framework/Versions/A/Syphon"
codesign --force --sign "$SIGN_ID" "$FW/Syphon.framework/Versions/A"
codesign --force --sign "$SIGN_ID" "$FW/libndi.dylib"
codesign --force --sign "$SIGN_ID" "$APP"
codesign --verify --deep --strict "$APP" || { echo "!! signature failed to verify" >&2; exit 1; }

echo ""
lipo -info "$MACOS/EpocCamViewer"
echo "✓  Built: $APP"
echo "   Run:   open \"$APP\""
