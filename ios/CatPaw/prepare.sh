#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
npm ci --prefix fetch --ignore-scripts --no-fund --no-audit
node fetch/build.cjs
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
curl -fsSL --retry 3 https://github.com/nodejs-mobile/nodejs-mobile/releases/download/v18.20.4/nodejs-mobile-v18.20.4-ios.zip -o "$tmp/node.zip"
curl -fsSL --retry 3 https://raw.githubusercontent.com/nodejs-mobile/nodejs-mobile/v18.20.4/LICENSE -o "$tmp/NodeMobile-License.txt"
(
  cd "$tmp"
  echo '8c5ca3a0d1e38de7f182a5642593e82593b820efd375a14b3ecafc4bcfee620e  node.zip' | shasum -a 256 -c -
  echo '66233b87054d6bca9b0c2f23b027bb2caf1ebd961a6f981616d098dade33af34  NodeMobile-License.txt' | shasum -a 256 -c -
)
mkdir -p vendor
ditto -x -k "$tmp/node.zip" vendor
cp "$tmp/NodeMobile-License.txt" vendor/
