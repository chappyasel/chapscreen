#!/bin/zsh
# Build Chapscreen for iPhone, sign it with your team (Config.xcconfig), install it, and open it.
#
#   ios/install.sh [device-identifier]     the build number is the build time, so each install is distinguishable
#
# Defaults to the first connected iPhone. Run it on a Mac with your signing identity and the phone
# paired (USB, or the same Wi-Fi once paired).
set -euo pipefail
cd "${0:A:h}"

app=.build/device/Build/Products/Debug-iphoneos/Chapscreen.app
build() {
  xcodegen generate --quiet
  xcodebuild -project Chapscreen.xcodeproj -scheme Chapscreen -configuration Debug \
    -destination 'generic/platform=iOS' -derivedDataPath .build/device -allowProvisioningUpdates -quiet \
    CURRENT_PROJECT_VERSION=$(date +%Y%m%d%H%M) build
  /usr/bin/codesign --verify --deep --strict $app
}

device=${1:-$(xcrun devicectl list devices 2>/dev/null | awk '/iPhone/ && !/simulated/ && / (connected|available)/ { for (i = 1; i <= NF; i++) if ($i ~ /^[0-9A-F][0-9A-F]*-[0-9A-F]/) { print $i; exit } }')}
[[ -n $device ]] || { print -u2 "No connected iPhone found. Pass a device identifier."; exit 1; }

build
xcrun devicectl device install app --device $device $app
# Open the new build. A locked phone can't open it, so that only warns.
if xcrun devicectl device process launch --device $device --terminate-existing \
    $(plutil -extract CFBundleIdentifier raw -o - $app/Info.plist) >/dev/null 2>&1; then
  print "Installed and opened Chapscreen on $device."
else
  print "Installed on $device. It didn't open, likely because the phone is locked; open Chapscreen on the phone."
fi
