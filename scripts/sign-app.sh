#!/usr/bin/env bash
#
# Signs a built Strata.app for distribution, with everything inside it.
#
# Xcode signs a framework it embeds but not the programs inside that, and Sparkle has
# several; notarization refuses an app holding anything signed by somebody else.
#
#   sign-app.sh "Developer ID Application: …" path/to/Strata.app

set -euo pipefail
IDENTITY="$1"
APP="$2"
ENTITLEMENTS="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/Strata/Strata.entitlements"
SPARKLE="$APP/Contents/Frameworks/Sparkle.framework"

# An ad-hoc signature (-) has nothing to timestamp, and can't load a framework under the
# hardened runtime. That's for trying this out, never for a release.
OPTIONS=(--force --sign "$IDENTITY")
[[ "$IDENTITY" == "-" ]] || OPTIONS+=(--timestamp --options runtime)

# From the inside out: each signature covers the ones within it.
for PART in XPCServices/Downloader.xpc XPCServices/Installer.xpc Autoupdate Updater.app; do
    codesign "${OPTIONS[@]}" --preserve-metadata=entitlements "$SPARKLE/Versions/B/$PART"
done
codesign "${OPTIONS[@]}" "$SPARKLE"
codesign "${OPTIONS[@]}" --entitlements "$ENTITLEMENTS" "$APP"
codesign --verify --deep --strict --verbose=2 "$APP"
