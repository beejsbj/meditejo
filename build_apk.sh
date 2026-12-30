#!/bin/zsh

# Exit on error
set -e

cd "$(dirname "$0")"
source ./tools/meditejo/local_apk.sh
require_local_signing

echo "🧹 Cleaning project..."
flutter clean

# Extract version number from pubspec.yaml
VERSION=$(grep '^version:' pubspec.yaml | awk '{print $2}' | cut -d'+' -f1)
echo "📱 Building APK for version $VERSION..."

DEST_APK="build/app/outputs/apk/prod/release/meditejo-${VERSION}.apk"
build_local_apk "$DEST_APK" --target-platform android-arm64
echo "✅ Signed APK verified at $(pwd)/$DEST_APK"

# Open Finder and reveal the APK
open -R "$DEST_APK"

# Open Telegram app
open -a "Telegram"

echo "📤 Finder opened at APK location, and Telegram launched"
