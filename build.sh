#!/bin/zsh
# Build a Release copy of Seestar Studio and install it into ~/Applications.
set -e
cd "$(dirname "$0")"
command -v xcodegen >/dev/null || { echo "Install xcodegen first: brew install xcodegen"; exit 1; }
xcodegen generate --quiet
xcodebuild -project SeestarStudio.xcodeproj -scheme SeestarStudio -configuration Release \
  -derivedDataPath build -destination 'platform=macOS' build | grep -E "error:|BUILD" || true
mkdir -p ~/Applications
rm -rf ~/Applications/"Seestar Studio.app"
mv build/Build/Products/Release/SeestarStudio.app ~/Applications/"Seestar Studio.app"   # move, so only one copy exists
echo "Installed ~/Applications/Seestar Studio.app"
[[ "$1" == "--no-open" ]] || open ~/Applications/"Seestar Studio.app"
