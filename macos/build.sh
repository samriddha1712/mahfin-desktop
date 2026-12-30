#!/usr/bin/env bash
# Builds Mahfin.app (native macOS) into macos/build/. Run on a Mac with
# Homebrew's mpv and dylibbundler installed — CI does exactly that
# (.github/workflows/build-macos-native.yml); nothing is built locally.
#
#   VERSION=1.2.0 macos/build.sh
#
# With MPV_KIT set, libmpv comes from there and not from Homebrew: a folder
# with include/mpv/*.h, Frameworks/ (libmpv and all it needs, already pointed
# at @executable_path/../Frameworks) and cacert.pem. The Intel build uses it.
set -euo pipefail
cd "$(dirname "$0")"

VERSION="${VERSION:-$(cat ../VERSION)}"
ARCH="$(uname -m)"
if [ -n "${MPV_KIT:-}" ]; then
  MPV_FLAGS=(-I "$MPV_KIT/include" -Xlinker "$MPV_KIT/Frameworks/libmpv.2.dylib")
else
  BREW="$(brew --prefix)"
  MPV_FLAGS=(-I "$BREW/include" -L "$BREW/lib" -lmpv)
fi
OUT=build
APP="$OUT/Mahfin.app"

rm -rf "$OUT"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources" "$APP/Contents/Frameworks"

# One module, compiled in one go. libmpv comes in through the bridging header,
# which is all a Swift app needs to call a C library.
swiftc -O -whole-module-optimization \
  -target "${ARCH}-apple-macos12.0" \
  -module-name Mahfin -parse-as-library -Xcc -DGL_SILENCE_DEPRECATION \
  -import-objc-header Sources/Bridging.h \
  "${MPV_FLAGS[@]}" \
  -framework AppKit -framework WebKit -framework OpenGL -framework QuartzCore -framework AVKit \
  -framework AVFoundation -framework CoreMedia -framework VideoToolbox -framework Network \
  -Xlinker -rpath -Xlinker @executable_path/../Frameworks \
  Sources/*.swift Sources/Native/*.swift \
  -o "$APP/Contents/MacOS/Mahfin"

sed "s/@VERSION@/${VERSION}/g" Resources/Info.plist.in > "$APP/Contents/Info.plist"
cp Resources/mahfin.icns "$APP/Contents/Resources/"
cp Sources/Bridge.js "$APP/Contents/Resources/"
# Mahfin's fonts for the native pages (OFL; licences beside them).
cp -R Resources/Fonts "$APP/Contents/Resources/Fonts"
# mpv verifies https against this list (a copied-in libmpv cannot use the
# keychain). Homebrew's, else the system's own LibreSSL bundle.
if [ -n "${MPV_KIT:-}" ]; then
  cp "$MPV_KIT/cacert.pem" "$APP/Contents/Resources/cacert.pem"
elif [ -f "$BREW/etc/ca-certificates/cert.pem" ]; then
  cp "$BREW/etc/ca-certificates/cert.pem" "$APP/Contents/Resources/cacert.pem"
else
  cp /etc/ssl/cert.pem "$APP/Contents/Resources/cacert.pem"
fi

# libmpv and everything it links, copied in with their install names rewritten
# to @executable_path/../Frameworks, so the app runs on a Mac with no Homebrew.
if [ -n "${MPV_KIT:-}" ]; then
  cp "$MPV_KIT"/Frameworks/*.dylib "$APP/Contents/Frameworks/"
  chmod u+w "$APP/Contents/Frameworks"/*.dylib
else
  dylibbundler --overwrite-dir --bundle-deps --create-dir \
    --fix-file "$APP/Contents/MacOS/Mahfin" \
    --dest-dir "$APP/Contents/Frameworks" \
    --install-path @executable_path/../Frameworks/ \
    >/dev/null
fi

# dylibbundler points every search path a library had at the same folder, so one
# that had two now has the same one twice. macOS 15 and up refuse to load that
# when it was linked with the 15.4 SDK or later, as Homebrew's now are, and the
# app closes on opening (macOS 27 lets it pass, which is how 1.3.22 went out).
twice() { otool -l "$1" | awk '/cmd LC_RPATH/{getline; getline; print $2}' | sort | uniq -d | head -1; }
for binary in "$APP/Contents/MacOS/Mahfin" "$APP/Contents/Frameworks"/*.dylib; do
  for _ in 1 2 3 4 5 6 7 8; do
    path="$(twice "$binary")"
    [ -n "$path" ] || break
    install_name_tool -delete_rpath "$path" "$binary" 2>/dev/null
  done
  [ -z "$(twice "$binary")" ] || { echo "error: $binary still has a search path twice"; exit 1; }
done

# Nothing may be left pointing outside the app: that opens on the machine that
# built it and nowhere else.
for binary in "$APP/Contents/MacOS/Mahfin" "$APP/Contents/Frameworks"/*.dylib; do
  while read -r lib _; do
    case "$lib" in
      /usr/lib/*|/System/*) ;;
      @executable_path/../Frameworks/*)
        [ -f "$APP/Contents/Frameworks/${lib##*/}" ] || { echo "error: $binary needs ${lib##*/}, which is not in the app"; exit 1; } ;;
      *) echo "error: $binary points outside the app: $lib"; exit 1 ;;
    esac
  done < <(otool -L "$binary" | tail -n +2)
done

# Ad-hoc signature, innermost first. Without an Apple Developer ID this is the
# most that can be done; Gatekeeper still asks on first open.
find "$APP/Contents/Frameworks" -name '*.dylib' -exec codesign --force -s - {} +
codesign --force -s - "$APP"
codesign --verify --strict --verbose=2 "$APP"

du -sh "$APP"
echo "built $APP ($VERSION, $ARCH)"
