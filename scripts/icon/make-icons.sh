#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/../.."

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

swift scripts/icon/render-icon.swift "$work"
mkdir -p App/Resources docs/brand
iconutil -c icns "$work/AppIcon.iconset" -o App/Resources/AppIcon.icns
cp "$work/brand/appicon-light-1024.png" docs/brand/
cp "$work/brand/menubar-diamond.png" "$work/brand/menubar-diamond@2x.png" App/Resources/
echo "Wrote App/Resources/AppIcon.icns, menubar-diamond*.png, and docs/brand/appicon-light-1024.png"
