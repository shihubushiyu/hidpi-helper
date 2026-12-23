#!/bin/bash
# 构建 HiDPI 助手.app —— 本机原生 swiftc 编译，不依赖 Xcode 工程或第三方库
set -euo pipefail

REPO_DIR="$(cd "$(dirname "$0")" && pwd)"
SRC_DIR="$REPO_DIR/src"
APP="$REPO_DIR/HiDPI 助手.app"
TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT

echo "== 编译 =="
rm -rf "$APP"
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$SRC_DIR/Info.plist" "$APP/Contents/Info.plist"
swiftc -O -swift-version 5 \
    -framework AppKit -framework CoreGraphics \
    "$SRC_DIR/main.swift" \
    -o "$APP/Contents/MacOS/HiDPIHelper"

echo "== 生成图标 =="
cat > "$TMP_DIR/mkicon.swift" <<'EOF'
import AppKit
let size = 1024
let img = NSImage(size: NSSize(width: size, height: size))
img.lockFocus()
let rect = NSRect(x: 0, y: 0, width: size, height: size)
let path = NSBezierPath(roundedRect: rect.insetBy(dx: 70, dy: 70), xRadius: 190, yRadius: 190)
let grad = NSGradient(colors: [NSColor(calibratedRed: 0.10, green: 0.30, blue: 0.85, alpha: 1),
                               NSColor(calibratedRed: 0.05, green: 0.62, blue: 0.80, alpha: 1)])!
grad.draw(in: path, angle: -90)
let scr = NSBezierPath(roundedRect: NSRect(x: 250, y: 360, width: 524, height: 330), xRadius: 28, yRadius: 28)
NSColor.white.setStroke(); scr.lineWidth = 26; scr.stroke()
let stand = NSBezierPath()
stand.move(to: NSPoint(x: 512, y: 360)); stand.line(to: NSPoint(x: 512, y: 288))
stand.move(to: NSPoint(x: 400, y: 288)); stand.line(to: NSPoint(x: 624, y: 288))
stand.lineWidth = 26; NSColor.white.setStroke(); stand.stroke()
let style = NSMutableParagraphStyle(); style.alignment = .center
let attrs: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 150, weight: .heavy),
                                            .foregroundColor: NSColor.white,
                                            .paragraphStyle: style]
("HiDPI" as NSString).draw(in: NSRect(x: 200, y: 420, width: 624, height: 190), withAttributes: attrs)
img.unlockFocus()
let rep = NSBitmapImageRep(data: img.tiffRepresentation!)!
let png = rep.representation(using: .png, properties: [:])!
try! png.write(to: URL(fileURLWithPath: CommandLine.arguments[1]))
EOF
if swift "$TMP_DIR/mkicon.swift" "$TMP_DIR/icon_1024.png" 2>/dev/null; then
    ICONSET="$TMP_DIR/HiDPI.iconset"
    mkdir -p "$ICONSET"
    for s in 16 32 128 256 512; do
        sips -z $s $s "$TMP_DIR/icon_1024.png" --out "$ICONSET/icon_${s}x${s}.png" >/dev/null
        d=$((s*2))
        sips -z $d $d "$TMP_DIR/icon_1024.png" --out "$ICONSET/icon_${s}x${s}@2x.png" >/dev/null
    done
    iconutil -c icns "$ICONSET" -o "$APP/Contents/Resources/AppIcon.icns"
    /usr/libexec/PlistBuddy -c "Add :CFBundleIconFile string AppIcon" "$APP/Contents/Info.plist"
    echo "图标已生成"
else
    echo "跳过图标（iconutil 不可用）"
fi

echo "== 签名（ad-hoc）=="
codesign --force --deep --sign - "$APP" >/dev/null

echo "== 完成：$APP =="
plutil -lint "$APP/Contents/Info.plist"