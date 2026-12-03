#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
die() { echo "$*" >&2; exit 1; }

name="ProxyWoman" helper="proxywoman-mcp" config="${1:-release}"
[[ "$config" == debug || "$config" == release ]] || { echo "usage: $0 [debug|release] [swift-build-options ...]" >&2; exit 64; }
[[ $# -gt 0 ]] && shift

bin_dirs=()
if [[ "$config" == debug ]]; then
  swift build --product "$name" "$@"
  swift build --product "$helper" "$@"
  dir="$(swift build --product "$name" "$@" --show-bin-path)"
  [[ -f "$dir/$helper" ]] || die "Missing helper executable: $dir/$helper"
  bin_dirs+=("$dir")
else
  for arch in arm64 x86_64; do
    base=(-c release --build-system native --arch "$arch")
    swift build "${base[@]}" --product "$name" "$@"
    swift build "${base[@]}" --product "$helper" "$@"
    dir="$(swift build "${base[@]}" --product "$name" "$@" --show-bin-path)"
    [[ -f "$dir/$helper" ]] || die "Missing helper executable: $dir/$helper"
    lipo "$dir/$name" -verify_arch "$arch"
    lipo "$dir/$helper" -verify_arch "$arch"
    bin_dirs+=("$dir")
  done
fi

src_res="Packages/Localization/Sources/Localization/Resources"
shopt -s nullglob
export LC_ALL=C
lang_dirs=()
while IFS= read -r d; do [[ -n "$d" ]] && lang_dirs+=("$d"); done < <(printf '%s\n' "$src_res"/*.lproj | LC_ALL=C sort)
[[ ${#lang_dirs[@]} -gt 0 ]] || die "No production localization resources found in $src_res"

localizations=""
for ldir in "${lang_dirs[@]}"; do
  lang="${ldir##*/}"; lang="${lang%.lproj}"
  [[ -s "$ldir/Localizable.strings" ]] || die "Missing localization strings for $lang"
  if [[ -e "$ldir/Localizable.stringsdict" ]]; then
    [[ -s "$ldir/Localizable.stringsdict" ]] || die "Empty localization plural rules for $lang"
    plutil -lint "$ldir/Localizable.stringsdict" >/dev/null || die "Invalid localization plural rules for $lang: $ldir/Localizable.stringsdict"
  fi
  localizations+="        <string>$lang</string>"$'\n'
done
[[ -s "$src_res/zh-Hans.lproj/Localizable.strings" ]] || die "Missing development language resources: zh-Hans"

for dir in "${bin_dirs[@]}"; do
  bundle="$dir/${name}_Localization.bundle"
  [[ -d "$bundle" ]] || die "Missing localization resource bundle: $bundle"
  root="$bundle"; [[ -d "$bundle/Contents/Resources" ]] && root="$bundle/Contents/Resources"
  for ldir in "${lang_dirs[@]}"; do
    lang="${ldir##*/}"; lang="${lang%.lproj}"
    low="$(printf '%s' "$lang" | tr '[:upper:]' '[:lower:]')"
    [[ -s "$root/$low.lproj/Localizable.strings" || -s "$root/$lang.lproj/Localizable.strings" ]] || die "Missing localization strings for $lang in $bundle"
    if [[ -e "$ldir/Localizable.stringsdict" ]]; then
      built=""
      for c in "$root/$low.lproj/Localizable.stringsdict" "$root/$lang.lproj/Localizable.stringsdict"; do [[ -f "$c" ]] && { built="$c"; break; }; done
      [[ -n "$built" ]] || die "Missing localization plural rules for $lang in $bundle"
      [[ -s "$built" ]] && plutil -lint "$built" >/dev/null || die "Invalid localization plural rules for $lang in $bundle: $built"
    fi
  done
done

icons=(AppIcon.icns menubar-diamond.png menubar-diamond@2x.png)
for icon in "${icons[@]}"; do [[ -s "App/Resources/$icon" ]] || die "Missing icon resource: App/Resources/$icon (run scripts/icon/make-icons.sh)"; done

bundle="${bin_dirs[0]}/${name}_Localization.bundle" exec_bin="${bin_dirs[0]}/$name" helper_bin="${bin_dirs[0]}/$helper"
if [[ "$config" == release ]]; then
  mkdir -p build
  stage="$(mktemp -d "$PWD/build/.universal.XXXXXX")"; trap 'rm -rf "$stage"' EXIT
  for bin in "$name" "$helper"; do
    lipo -create "${bin_dirs[0]}/$bin" "${bin_dirs[1]}/$bin" -output "$stage/$bin"
    lipo "$stage/$bin" -verify_arch arm64
    lipo "$stage/$bin" -verify_arch x86_64
  done
  exec_bin="$stage/$name" helper_bin="$stage/$helper"
fi

app="build/$name.app"
rm -rf "$app" && mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
cp "$exec_bin" "$app/Contents/MacOS/$name"
cp "$helper_bin" "$app/Contents/MacOS/$helper"
cp -R "$bundle" "$app/Contents/Resources/Localization.bundle"
cp "${icons[@]/#/App/Resources/}" "$app/Contents/Resources/"
cat > "$app/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleDevelopmentRegion</key><string>zh-Hans</string>
  <key>CFBundleLocalizations</key><array>
$localizations  </array>
  <key>CFBundleExecutable</key><string>$name</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>CFBundleIdentifier</key><string>dev.pwapp.mac</string>
  <key>CFBundleInfoDictionaryVersion</key><string>6.0</string>
  <key>CFBundleName</key><string>$name</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key>
  <string>0.1.4</string>
  <key>CFBundleVersion</key><string>5</string>
  <key>LSMinimumSystemVersion</key><string>14.0</string>
  <key>NSHighResolutionCapable</key><true/>
  <key>UTExportedTypeDeclarations</key><array><dict><key>UTTypeIdentifier</key><string>com.proxywoman.rules.action-card</string><key>UTTypeDescription</key><string>Rule action card</string><key>UTTypeConformsTo</key><array><string>public.data</string></array></dict></array>
</dict></plist>
PLIST
codesign --force --deep -s - "$app"
echo "Built $app ($config)"
