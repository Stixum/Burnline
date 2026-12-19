#!/usr/bin/env bash
set -euo pipefail

APP_NAME="Burnline"
BUILD_DIR="build"
APP="${BUILD_DIR}/${APP_NAME}.app"

cd "$(dirname "$0")"

# Refuses a built product that is missing, or that this build did not write.
# The path lookup in `build_products` is the fix; this is the gate, so the same
# mistake fails loudly however it next comes about (a renamed product, another
# change of output directory, a build that did nothing). Positive control: the
# 1.6.7 binary that shipped as 1.6.8 fails it.
#
# Usage: require_fresh_product <product> <marker>
# `<marker>` is a file made after the old products were deleted and before the
# build began; the product must be newer. Comparing products with their sources
# refused a product SwiftPM rightly had not relinked: the helper after an
# app-only change (1.10), or anything after a comment-only edit, a `touch`, or
# a checkout back to built content. `BuildScriptTests` drives this.
REMEDY="    Check \`swift build -c release --show-bin-path\`, or remove .build and run the build again."
require_fresh_product() {
  local product="$1" marker="${2:-}"
  if [ -z "${marker}" ] || [ ! -f "${marker}" ]; then
    echo "!!! No build marker for ${product}. Refusing to judge it fresh." >&2
    echo "${REMEDY}" >&2
    exit 1
  fi
  if [ ! -f "${product}" ]; then
    echo "!!! ${product} was not built. Refusing to assemble a bundle without it." >&2
    echo "${REMEDY}" >&2
    exit 1
  fi
  if [ ! "${product}" -nt "${marker}" ]; then
    echo "!!! ${product} is older than this build." >&2
    echo "    It is not a build of these sources. Refusing to assemble a bundle from it." >&2
    echo "${REMEDY}" >&2
    exit 1
  fi
}

# Builds both products and sets PRODUCTS to the directory holding them.
#
# 🔴 Delete first, then build, then require each product to be newer than a
# marker made between the two. A deleted product cannot be skipped, so SwiftPM
# relinks it whatever changed or did not (both architectures, measured by the
# tower's review of #9). And a product found anywhere but where this build
# wrote is refused: the 1.6.8 directory that held the 1.6.7 binary would now
# hold nothing, or something older than the marker.
build_products() {
  # Universal only when releasing. Two architectures roughly doubles build time,
  # which is not worth paying on every local iteration — but shipping arm64-only
  # would hand Intel Mac users a signed, notarized DMG whose app cannot launch,
  # with nothing on screen explaining why. macOS 14 still supports 2018-2020
  # Intel machines, so "requires macOS 14" and "Apple silicon only" are not the
  # same statement.
  local flags=(-c release) marker
  if [ "${BURNLINE_UNIVERSAL:-}" = "1" ]; then
    echo "==> Building universal release binaries (arm64 + x86_64)"
    flags+=(--arch arm64 --arch x86_64)
  else
    echo "==> Building release binaries (native arch)"
  fi

  # 🔴 Ask SwiftPM where it puts them; never name the directory here. This used
  # to hardcode .build/apple/Products/Release, which is where the old build
  # system wrote multi-arch output. When SwiftPM's default build system changed
  # it began writing to .build/out/Products/Release, the old directory stayed
  # on disk holding the previous release's binaries, and 1.6.8 shipped the
  # 1.6.7 executable under a 1.6.8 Info.plist: universal, signed, notarized,
  # and none of the release's code in it. Every gate passed.
  PRODUCTS=$(swift build "${flags[@]}" --show-bin-path)
  # An empty answer would make the paths below absolute ("/Burnline").
  if [ -z "${PRODUCTS}" ]; then
    echo "!!! SwiftPM gave no bin path. Refusing to build without knowing where the products go." >&2
    echo "${REMEDY}" >&2
    exit 1
  fi
  rm -f "${PRODUCTS}/${APP_NAME}" "${PRODUCTS}/BurnlineStatusline"
  # Under .build, one fixed name: a refusal or a failed build leaves at most
  # this one file behind, where nothing else looks.
  mkdir -p .build
  marker=".build/burnline-build-marker"
  : > "${marker}"
  # File times can be coarser than a fast build; start strictly after the marker.
  sleep 1
  swift build "${flags[@]}" --product "${APP_NAME}"
  swift build "${flags[@]}" --product BurnlineStatusline
  require_fresh_product "${PRODUCTS}/${APP_NAME}" "${marker}"
  require_fresh_product "${PRODUCTS}/BurnlineStatusline" "${marker}"
  rm -f "${marker}"
}

# Build + assemble, with no signing. Factored out so `release.sh` can produce a
# byte-identical bundle and then apply its own stricter signing, rather than
# duplicating these steps and drifting from them.
assemble_bundle() {
  build_products

  echo "==> Generating icon"
  swift Tools/make-icon.swift
  iconutil -c icns "${BUILD_DIR}/${APP_NAME}.iconset" -o "${BUILD_DIR}/${APP_NAME}.icns"

  echo "==> Assembling bundle"
  rm -rf "${APP}"
  mkdir -p "${APP}/Contents/MacOS" "${APP}/Contents/Resources"
  cp "${PRODUCTS}/${APP_NAME}" "${APP}/Contents/MacOS/${APP_NAME}"
  # The statusline helper ships inside the bundle for two reasons: it is then
  # versioned with the app and reachable by an update, and settings.json can point
  # at a path that moves with the app. Its bash predecessor lived in ~/.claude and
  # could never be updated by anything the app did.
  cp "${PRODUCTS}/BurnlineStatusline" "${APP}/Contents/MacOS/burnline-statusline"
  # Xcode would do this with an embed build phase and a "Code Sign on Copy"
  # checkbox. There is no Xcode project, so the framework is copied by hand and
  # the executable carries an @executable_path/../Frameworks rpath (set in
  # Package.swift) to find it at runtime. Miss this and the app dies at launch
  # with `Library not loaded: @rpath/Sparkle.framework`.
  SPARKLE=$(find .build/artifacts -name "Sparkle.framework" -maxdepth 6 | head -1)
  if [ -z "${SPARKLE}" ]; then
    echo "!!! Sparkle.framework not found; run 'swift package resolve'." >&2
    exit 1
  fi
  mkdir -p "${APP}/Contents/Frameworks"
  rm -rf "${APP}/Contents/Frameworks/Sparkle.framework"
  # -R preserves the framework's symlink farm; copying it flat breaks the
  # Versions/Current indirection the rpath resolves through.
  cp -R "${SPARKLE}" "${APP}/Contents/Frameworks/"
  cp "Resources/Info.plist" "${APP}/Contents/Info.plist"
  cp "${BUILD_DIR}/${APP_NAME}.icns" "${APP}/Contents/Resources/${APP_NAME}.icns"
}

# Sparkle is four levels of nested code, all of which must be signed before the
# framework that contains them. ⚠️ `XPCServices` IS present in the shipped
# framework (Downloader.xpc, Installer.xpc) — Sparkle's docs say they are only
# *used* by sandboxed apps, but they are still nested code and notarization
# rejects them unsigned. Verified against Sparkle 2.9.6 on 2026-08-27.
sign_sparkle() {
  local identity="$1" framework="${APP}/Contents/Frameworks/Sparkle.framework"
  local ts=(--timestamp)
  # An ad-hoc signature cannot carry a trusted timestamp.
  [ "${identity}" = "-" ] && ts=()
  [ -d "${framework}" ] || return 0
  local versioned="${framework}/Versions/Current"
  for xpc in "${versioned}/XPCServices/"*.xpc; do
    [ -e "${xpc}" ] || continue
    codesign --force --options runtime "${ts[@]}" --sign "${identity}" "${xpc}"
  done
  for nested in "${versioned}/Updater.app" "${versioned}/Autoupdate"; do
    [ -e "${nested}" ] || continue
    codesign --force --options runtime "${ts[@]}" --sign "${identity}" "${nested}"
  done
  codesign --force --options runtime "${ts[@]}" --sign "${identity}" "${framework}"
}

# `release.sh` sources this file to reuse assemble_bundle and sign_sparkle.
# Everything below is the interactive path and must not run on source.
if [ "${1:-}" = "--assemble-only" ]; then
  assemble_bundle
  exit 0
fi
if [ "${BURNLINE_BUILD_LIB:-}" = "1" ]; then
  return 0 2>/dev/null || exit 0
fi

assemble_bundle

echo "==> Signing"
# Inside-out, always: nested code first, the .app last. Signing the container
# before its contents invalidates the container's seal, and that is the single
# most common cause of a notarization rejection.

IDENTITY=$(security find-identity -v -p codesigning 2>/dev/null \
  | grep "Developer ID Application" | head -1 | awk '{print $2}' || true)
if [ -n "${IDENTITY}" ]; then
  echo "    Developer ID: ${IDENTITY}"
  sign_sparkle "${IDENTITY}"
  codesign --force --options runtime --timestamp \
    --sign "${IDENTITY}" "${APP}/Contents/MacOS/burnline-statusline"
  codesign --force --options runtime --timestamp --sign "${IDENTITY}" "${APP}"
else
  echo "    No Developer ID found; signing ad-hoc (hardened runtime on)."
  # Hardened runtime works fine alongside an ad-hoc signature — verified
  # 2026-08-11, flags 0x10002(adhoc,runtime). It blocks DYLD injection and
  # debugger attach.
  #
  # ⚠️ This used to be filed as cheap hygiene, reasoning that the app holds no
  # secrets so anything able to inject already runs as the user. Sparkle
  # changed the premise (2026-08-27): the bundle now loads an embedded
  # framework and the updater downloads and executes code. Library validation
  # under the hardened runtime is what keeps a substituted framework out, so
  # this now closes a real hole rather than a theoretical one.
  #
  # No --timestamp here: an ad-hoc signature cannot carry a trusted timestamp.
  sign_sparkle -
  codesign --force --options runtime --sign - "${APP}/Contents/MacOS/burnline-statusline"
  codesign --force --options runtime --sign - "${APP}"
fi

if [ "${1:-}" = "--install" ]; then
  echo "==> Installing to /Applications"
  pkill -f "/Applications/${APP_NAME}.app" 2>/dev/null || true
  sleep 1
  rm -rf "/Applications/${APP_NAME}.app"
  cp -R "${APP}" /Applications/
  # Drop the staging copy: two registered bundles make a bare `open -a Burnline`
  # ambiguous, and it can resolve to this build directory instead.
  rm -rf "${APP}"
  echo "    Installed. Launch with: open -a ${APP_NAME}"
else
  echo "==> Built at ${APP} (pass --install to copy to /Applications)"
  echo
  echo "    ⚠️  Launchable, and it carries the installed app's own bundle id, so"
  echo "        it shares one Application Support directory with it. Two copies"
  echo "        running means two writers on the high-water mark, scan cache,"
  echo "        settings and history archive. The single-instance guard makes the"
  echo "        newcomer exit, but a bare 'open -a ${APP_NAME}' can still resolve"
  echo "        here, and a copy left running is restored at your next login."
  echo "        Delete it when you are done:  rm -rf ${APP}"
fi
