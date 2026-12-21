#!/bin/zsh
# Assemble Vitals.app à partir de Sources/main.swift, signée en local (ad hoc).
# --install la copie dans /Applications et la relance.
set -e
cd -- "${0:A:h}"
APP="build/Vitals.app"
CONTENTS="$APP/Contents"

rm -rf "$APP"
mkdir -p "$CONTENTS/MacOS" "$CONTENTS/Resources"
swift build -c release --product Vitals
cp .build/release/Vitals "$CONTENTS/MacOS/Vitals"
rm -rf build/AppIcon.iconset
swift Tools/make-icon.swift build/AppIcon.iconset
iconutil -c icns -o "$CONTENTS/Resources/AppIcon.icns" build/AppIcon.iconset

cat > "$CONTENTS/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleName</key><string>Vitals</string>
<key>CFBundleDisplayName</key><string>Vitals</string>
<key>CFBundleIdentifier</key><string>local.vitals</string>
<key>CFBundleVersion</key><string>1</string>
<key>CFBundleShortVersionString</key><string>1.0</string>
<key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleExecutable</key><string>Vitals</string>
<key>CFBundleIconFile</key><string>AppIcon</string>
<key>LSUIElement</key><true/>
<key>LSMinimumSystemVersion</key><string>14.0</string>
</dict></plist>
PLIST

codesign --force --sign - "$APP"
echo "$APP prête"

if [[ "$1" == "--install" ]]; then
  pkill -x Vitals && sleep 1 || true
  rm -rf /Applications/Vitals.app
  cp -R "$APP" /Applications/
  open /Applications/Vitals.app
  echo "Installée dans /Applications et lancée"
fi
