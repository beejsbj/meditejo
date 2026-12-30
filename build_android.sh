#!/bin/zsh

# Exit on error
set -e

cd "$(dirname "$0")"
source ./tools/meditejo/local_apk.sh

# Build the APK using the existing script
./build_apk.sh

# Get the package name from the app
PACKAGE_NAME="io.github.beejsbj.meditejo"

# Get the first connected device
DEVICE_SERIAL=$(adb devices | grep -v "List" | head -n 1 | cut -f1)

if [ -z "$DEVICE_SERIAL" ]; then
    echo "❌ No device connected"
    exit 1
fi

# echo "📱 Using device: $DEVICE_SERIAL"
# echo "🗑️ Uninstalling old app..."
# mcp droidmind uninstall-app --serial "$DEVICE_SERIAL" --package "$PACKAGE_NAME"

echo "📦 Installing new APK..."
verify_local_apk "$LOCAL_RELEASE_APK"
mcp droidmind install-app --serial "$DEVICE_SERIAL" --apk-path "$LOCAL_RELEASE_APK" --grant-permissions true --reinstall true

echo "🚀 Starting app..."
mcp droidmind start-app --serial "$DEVICE_SERIAL" --package "$PACKAGE_NAME"

echo "✅ Deployment complete!"
