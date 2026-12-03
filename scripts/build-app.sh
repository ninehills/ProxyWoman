#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
die() { echo "$*" >&2; exit 1; }
N=ProxyWoman H=proxywoman-mcp cfg="${1:-release}"
[[ $cfg == debug || $cfg == release ]] || { echo "usage: $0 [debug|release] [swift-build-options ...]" >&2; exit 64; }
[[ $# -gt 0 ]] && shift
ex=("$@") dirs=()
slice() {
  for p in "$N" "$H"; do swift build "$@" --product "$p" ${ex[@]+"${ex[@]}"}; done
  local d="$(swift build "$@" --product "$N" ${ex[@]+"${ex[@]}"} --show-bin-path)"
  [[ -f $d/$H ]] || die "Missing helper executable: $d/$H"
  dirs+=("$d")
}
if [[ $cfg == debug ]]; then slice
else
  for a in arm64 x86_64; do
    slice -c release --build-system native --arch "$a"
    for p in "$N" "$H"; do lipo "${dirs[${#dirs[@]}-1]}/$p" -verify_arch "$a"; done
  done
fi
src=Packages/Localization/Sources/Localization/Resources
shopt -s nullglob; export LC_ALL=C; lds=(); locs=""
while IFS= read -r d; do [[ -n $d ]] && lds+=("$d"); done < <(printf '%s\n' "$src"/*.lproj | LC_ALL=C sort)
[[ ${#lds[@]} -gt 0 ]] || die "No localization resources in $src"
for ld in "${lds[@]}"; do
  l="${ld##*/}"; l="${l%.lproj}"
  [[ -s $ld/Localizable.strings ]] || die "Missing localization strings for $l"
  if [[ -e $ld/Localizable.stringsdict ]]; then
    [[ -s $ld/Localizable.stringsdict ]] || die "Empty localization plural rules for $l"
    plutil -lint "$ld/Localizable.stringsdict" >/dev/null || die "Invalid localization plural rules for $l"
  fi
  locs+="<string>$l</string>"$'\n'
done
[[ -s $src/zh-Hans.lproj/Localizable.strings ]] || die "Missing zh-Hans resources"
for d in "${dirs[@]}"; do
  b="$d/${N}_Localization.bundle"; [[ -d $b ]] || die "Missing localization resource bundle: $b"
  r="$b"; [[ -d $b/Contents/Resources ]] && r="$b/Contents/Resources"
  for ld in "${lds[@]}"; do
    l="${ld##*/}"; l="${l%.lproj}"; low="$(printf '%s' "$l" | tr '[:upper:]' '[:lower:]')"
    [[ -s $r/$low.lproj/Localizable.strings || -s $r/$l.lproj/Localizable.strings ]] || die "Missing localization strings for $l in $b"
    if [[ -e $ld/Localizable.stringsdict ]]; then
      p=""; for c in "$r/$low.lproj/Localizable.stringsdict" "$r/$l.lproj/Localizable.stringsdict"; do [[ -f $c ]] && { p="$c"; break; }; done
      [[ -n $p ]] || die "Missing localization plural rules for $l in $b"
      [[ -s $p ]] && plutil -lint "$p" >/dev/null || die "Invalid localization plural rules for $l in $b"
    fi
  done
done
icons=(AppIcon.icns menubar-diamond.png menubar-diamond@2x.png)
for i in "${icons[@]}"; do [[ -s App/Resources/$i ]] || die "Missing icon: $i"; done
b="${dirs[0]}/${N}_Localization.bundle" eb="${dirs[0]}/$N" hb="${dirs[0]}/$H"
if [[ $cfg == release ]]; then
  mkdir -p build; stg="$(mktemp -d "$PWD/build/.universal.XXXXXX")"; trap 'rm -rf "$stg"' EXIT
  for bin in "$N" "$H"; do
    lipo -create "${dirs[0]}/$bin" "${dirs[1]}/$bin" -output "$stg/$bin"
    lipo "$stg/$bin" -verify_arch arm64; lipo "$stg/$bin" -verify_arch x86_64
  done
  eb="$stg/$N" hb="$stg/$H"
fi
app="build/$N.app"
rm -rf "$app" && mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
cp "$eb" "$app/Contents/MacOS/$N"; cp "$hb" "$app/Contents/MacOS/$H"
cp -R "$b" "$app/Contents/Resources/Localization.bundle"
cp "${icons[@]/#/App/Resources/}" "$app/Contents/Resources/"
cat > "$app/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0"><dict>
<key>CFBundleDevelopmentRegion</key><string>zh-Hans</string>
<key>CFBundleLocalizations</key><array>
$locs</array>
<key>CFBundleExecutable</key><string>$N</string><key>CFBundleIconFile</key><string>AppIcon</string>
<key>CFBundleIdentifier</key><string>dev.pwapp.mac</string><key>CFBundleInfoDictionaryVersion</key><string>6.0</string>
<key>CFBundleName</key><string>$N</string><key>CFBundlePackageType</key><string>APPL</string>
<key>CFBundleShortVersionString</key>
<string>0.1.4</string>
<key>CFBundleVersion</key><string>5</string><key>LSMinimumSystemVersion</key><string>14.0</string><key>NSHighResolutionCapable</key><true/>
<key>UTExportedTypeDeclarations</key><array><dict><key>UTTypeIdentifier</key><string>com.proxywoman.rules.action-card</string><key>UTTypeDescription</key><string>Rule action card</string><key>UTTypeConformsTo</key><array><string>public.data</string></array></dict></array>
</dict></plist>
PLIST
codesign --force --deep -s - "$app"
echo "Built $app ($cfg)"
