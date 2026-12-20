#!/usr/bin/env bash
# Build a self-contained dist/Beatmatch.app.
# Needs Xcode or the Command Line Tools (Swift). No Homebrew, no pkg-config.
# Rubber Band is compiled into the binary from Vendor/rubberband.
set -euo pipefail

cd "$(dirname "$0")/.."
ROOT="$(pwd)"

if [[ "$(uname -s)" != "Darwin" ]]; then
  echo "scripts/build_app.sh builds the macOS app. On Linux, run: swift test" >&2
  exit 1
fi

if ! command -v swift >/dev/null 2>&1; then
  echo "swift was not found. Install Xcode or the Command Line Tools (xcode-select --install)." >&2
  exit 1
fi

if ! command -v otool >/dev/null 2>&1; then
  echo "otool was not found. It ships with the Command Line Tools." >&2
  exit 1
fi

echo "Building Beatmatch (release). Rubber Band 4.0.0 is compiled in."
swift build -c release --product Beatmatch

APP="${ROOT}/dist/Beatmatch.app"
rm -rf "${APP}"
mkdir -p "${APP}/Contents/MacOS" "${APP}/Contents/Resources"
cp "${ROOT}/.build/release/Beatmatch" "${APP}/Contents/MacOS/Beatmatch"
cp "${ROOT}/packaging/Info.plist" "${APP}/Contents/Info.plist"
if [[ -f "${ROOT}/Assets/AppIcon.icns" ]]; then
  cp "${ROOT}/Assets/AppIcon.icns" "${APP}/Contents/Resources/AppIcon.icns"
fi
chmod +x "${APP}/Contents/MacOS/Beatmatch"

BIN="${APP}/Contents/MacOS/Beatmatch"
echo "otool -L ${BIN}"
otool -L "${BIN}"

bad=0
while IFS= read -r line; do
  dep="${line%% (*}"
  dep="${dep#"${dep%%[![:space:]]*}"}"
  dep="${dep%"${dep##*[![:space:]]}"}"
  [[ -z "${dep}" ]] && continue
  case "${dep}" in
    *:|*"${BIN}") continue ;;
    /usr/lib/*|/System/*) ;;
    *)
      echo "External library linked into the app: ${dep}" >&2
      bad=1
      ;;
  esac
done < <(otool -L "${BIN}")

if [[ "${bad}" -ne 0 ]]; then
  echo "The app must not link Homebrew or other non-system libraries." >&2
  exit 1
fi

codesign --force --deep --sign - "${APP}"
touch "${APP}"
echo "Built ${APP}"
echo "Launch it with: open \"${APP}\""
