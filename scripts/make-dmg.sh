#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
die() { echo "error: $*" >&2; exit 1; }
N=ProxyWoman d=0
for a in "$@"; do [[ $a == --allow-dirty ]] && d=1 || { echo "usage: $0 [--allow-dirty]" >&2; exit 64; }; done
[[ $d -eq 1 || -z "$(git status --porcelain)" ]] || { git status --short >&2; die "dirty tree; pass --allow-dirty"; }
bash scripts/build-app.sh release -Xswiftc -warnings-as-errors
app="build/$N.app"; [[ -d $app ]] || die "$app missing"
ver="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$app/Contents/Info.plist")"
[[ $ver =~ ^[0-9]+(\.[0-9]+)*([-+][0-9A-Za-z.-]+)?$ ]] || die "bad version '$ver'"
archs="$(lipo -archs "$app/Contents/MacOS/$N")"
for r in arm64 x86_64; do [[ " $archs " == *" $r "* ]] || die "not universal: $archs"; done
cs() { codesign --verify --deep --strict "$1"; }
cs "$app"; mkdir -p dist; root="$(mktemp -d "$PWD/dist/.stage.XXXXXX")"; trap 'rm -rf "$root"' EXIT
for pair in arm64:arm x86_64:intel; do
  arch="${pair%%:*}" lbl="${pair#*:}" dn="$N-$ver-${pair#*:}.dmg"
  dmg="dist/$dn" stg="$root/$lbl"
  rm -f "$dmg" "$dmg.sha256"; mkdir -p "$stg"
  ditto --arch "$arch" "$app" "$stg/$N.app"
  codesign --force --deep -s - "$stg/$N.app"
  while IFS= read -r -d '' b; do lipo -info "$b" >/dev/null 2>&1 && [[ "$(lipo -archs "$b")" != $arch ]] && die "$b arch mismatch"; done < <(find "$stg/$N.app/Contents/MacOS" -type f -perm -u+x -print0)
  cs "$stg/$N.app"; ln -s /Applications "$stg/Applications"
  hdiutil create -volname "$N $ver" -srcfolder "$stg" -fs HFS+ -format UDZO -imagekey zlib-level=9 -ov "$dmg" >/dev/null
  hdiutil verify "$dmg" >/dev/null
  (cd dist && shasum -a 256 "$dn" > "$dn.sha256" && shasum -a 256 -c "$dn.sha256" >/dev/null)
  echo "  $arch: $dmg ($(du -h "$dmg" | cut -f1 | tr -d ' ')) $(cut -d' ' -f1 "$dmg.sha256")"
done
