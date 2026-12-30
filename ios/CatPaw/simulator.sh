#!/bin/bash
# Exercise the embedded NodeMobile worker path with local fixtures only.
set -euo pipefail
cd "$(dirname "$0")"
sdk="$(xcrun --sdk iphonesimulator --show-sdk-path)"
frameworks="$PWD/vendor/NodeMobile.xcframework/ios-arm64_x86_64-simulator"
tmp=$(mktemp -d)
device=$(xcrun simctl list devices available -j | python3 -c '
import sys,json
print(next(d["udid"] for key,items in json.load(sys.stdin)["devices"].items()
           if ".iOS-" in key for d in items if d["name"].startswith("iPhone")))')
trap 'xcrun simctl shutdown "$device" || true; rm -rf "$tmp"' EXIT
xcrun simctl bootstatus "$device" -b
cat > "$tmp/main.c" <<'C'
#include <NodeMobile/NodeMobile.h>
int main(int argc, char **argv) { return node_start(argc, argv); }
C
xcrun --sdk iphonesimulator clang -isysroot "$sdk" -target "$(uname -m)-apple-ios26.0-simulator" \
    -F "$frameworks" -framework NodeMobile -Wl,-rpath,"$frameworks" "$tmp/main.c" -o "$tmp/host"
cat > "$tmp/launch" <<'SH'
#!/bin/bash
exec xcrun simctl spawn "$DEVICE_ID" "$SIM_HOST" "$@"
SH
chmod +x "$tmp/launch"
DEVICE_ID="$device" SIM_HOST="$tmp/host" CATPAW_TEST_NODE="$tmp/launch" node --test Host.test.cjs
