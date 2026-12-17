#!/bin/bash
set -euo pipefail
bundle="$TARGET_BUILD_DIR/$CONTENTS_FOLDER_PATH/XPCServices/CodexBridge.xpc"
mkdir -p "$bundle/Contents/MacOS"
xcrun --sdk macosx swiftc -O -swift-version 6 -target arm64-apple-macos15.0 \
    -module-cache-path "$PROJECT_TEMP_DIR/BridgeModules" \
    "$SRCROOT/CodexBridge/main.swift" "$SRCROOT/MeetingNotes/Projects/CodexProtocol.swift" \
    -o "$bundle/Contents/MacOS/CodexBridge"
identity="${EXPANDED_CODE_SIGN_IDENTITY:--}"
requirement="identifier \"$PRODUCT_BUNDLE_IDENTIFIER\""
if [[ "$identity" =~ ^[a-fA-F0-9]{40}$ ]]; then
  requirement="$requirement and certificate leaf = H\"$identity\""
fi
cat > "$bundle/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>$PRODUCT_BUNDLE_IDENTIFIER.CodexBridge</string>
<key>CFBundleName</key><string>CodexBridge</string>
<key>CFBundleExecutable</key><string>CodexBridge</string>
<key>CFBundlePackageType</key><string>XPC!</string>
<key>CFBundleVersion</key><string>$CURRENT_PROJECT_VERSION</string>
<key>CFBundleShortVersionString</key><string>$MARKETING_VERSION</string>
<key>MeetingNotesClient</key><string>$requirement</string>
<key>XPCService</key><dict><key>ServiceType</key><string>Application</string></dict>
</dict></plist>
PLIST
codesign --force --options runtime --sign "$identity" "$bundle"
