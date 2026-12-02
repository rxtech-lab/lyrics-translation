#!/bin/bash
set -euo pipefail

: "${SIGNING_CERTIFICATE_NAME:?SIGNING_CERTIFICATE_NAME is required}"
APP_PATH="${APP_PATH:-output/output.xcarchive/Products/Applications/LyricStudio.app}"
FRAMEWORK="$APP_PATH/Contents/Frameworks/Sparkle.framework/Versions/B"
TOOLCHAINS="$APP_PATH/Contents/Resources/MotionSwift_MotionCompiler.bundle/Contents/Resources/Resources/Toolchains"
SIGNING_WORK_DIR="$(mktemp -d "${RUNNER_TEMP:-${TMPDIR:-/tmp}}/lyricstudio-sign.XXXXXXXX")"
trap 'rm -rf "$SIGNING_WORK_DIR"' EXIT

retry_codesign() {
  local attempt
  for attempt in 1 2 3; do
    if codesign --force --options runtime --timestamp --sign "$SIGNING_CERTIFICATE_NAME" "$@"; then
      return 0
    fi
    if [ "$attempt" -lt 3 ]; then sleep 15; fi
  done
  return 1
}

sign_compiler_archive() {
  local archive="$1" executable="$2" unpacked
  unpacked="$(mktemp -d "$SIGNING_WORK_DIR/toolchain.XXXXXXXX")"
  tar -xzf "$archive" -C "$unpacked"
  retry_codesign "$unpacked/$executable"
  codesign --verify --strict "$unpacked/$executable"
  tar -czf "$SIGNING_WORK_DIR/${archive##*/}" -C "$unpacked" package
  mv "$SIGNING_WORK_DIR/${archive##*/}" "$archive"
}

# Sign inside out. Preserve the Downloader's own entitlements and the app's
# archived provisioning entitlements; do not propagate app entitlements to helpers.
retry_codesign "$FRAMEWORK/XPCServices/Installer.xpc"
retry_codesign --preserve-metadata=entitlements "$FRAMEWORK/XPCServices/Downloader.xpc"
retry_codesign "$FRAMEWORK/Autoupdate"
retry_codesign "$FRAMEWORK/Updater.app"
retry_codesign "$APP_PATH/Contents/Frameworks/Sparkle.framework"
# The compiler launches executables extracted from these sealed resources.
# Sign them before resealing the app so they can run under hardened runtime.
for archive in "$TOOLCHAINS"/esbuild-darwin-*.tgz; do
  sign_compiler_archive "$archive" package/bin/esbuild
done
for archive in "$TOOLCHAINS"/typescript-typescript-darwin-*.tgz; do
  sign_compiler_archive "$archive" package/lib/tsc
done
retry_codesign --preserve-metadata=entitlements "$APP_PATH"
codesign --verify --deep --strict --verbose=2 "$APP_PATH"
