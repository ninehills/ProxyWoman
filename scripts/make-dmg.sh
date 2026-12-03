#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
die() { echo "error: $*" >&2; exit 1; }

name="ProxyWoman" allow_dirty=0
for arg in "$@"; do [[ "$arg" == --allow-dirty ]] && allow_dirty=1 || { echo "usage: $0 [--allow-dirty]" >&2; exit 64; }; done
if [[ "$allow_dirty" -ne 1 && -n "$(git status --porcelain)" ]]; then
  git status --short >&2
  die "working tree has uncommitted changes; pass --allow-dirty to override."
fi

bash scripts/build-app.sh release -Xswiftc -warnings-as-errors
app="build/$name.app"
[[ -d "$app" ]] || die "$app was not produced"
version="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$app/Contents/Info.plist")"
[[ "$version" =~ ^[0-9]+(\.[0-9]+)*([-+][0-9A-Za-z.-]+)?$ ]] || die "unexpected version '$version'"
archs="$(lipo -archs "$app/Contents/MacOS/$name")"
for req in arm64 x86_64; do [[ " $archs " == *" $req "* ]] || die "expected universal binary, got: $archs"; done
codesign --verify --deep --strict "$app"

dist="dist"; mkdir -p "$dist"
stage_root="$(mktemp -d "$PWD/$dist/.stage.XXXXXX")"; trap 'rm -rf "$stage_root"' EXIT
built=()
for pair in "arm64:arm" "x86_64:intel"; do
  arch="${pair%%:*}" label="${pair#*:}"
  dmg_name="$name-$version-$label.dmg" dmg="$dist/$dmg_name"
  rm -f "$dmg" "$dmg.sha256"
  stage="$stage_root/$label"; mkdir -p "$stage"
  ditto --arch "$arch" "$app" "$stage/$name.app"
  codesign --force --deep -s - "$stage/$name.app"
  while IFS= read -r -d '' bin; do
    lipo -info "$bin" >/dev/null 2>&1 && [[ "$(lipo -archs "$bin")" != "$arch" ]] && die "$bin arch mismatch"
  done < <(find "$stage/$name.app/Contents/MacOS" -type f -perm -u+x -print0)
  codesign --verify --deep --strict "$stage/$name.app"
  ln -s /Applications "$stage/Applications"
  hdiutil create -volname "$name $version" -srcfolder "$stage" -fs HFS+ -format UDZO -imagekey zlib-level=9 -ov "$dmg" >/dev/null
  hdiutil verify "$dmg" >/dev/null
  (cd "$dist" && shasum -a 256 "$dmg_name" > "$dmg_name.sha256" && shasum -a 256 -c "$dmg_name.sha256" >/dev/null)
  built+=("$arch $dmg")
done

dirty_note=""; [[ -n "$(git status --porcelain)" ]] && dirty_note=" (dirty tree)"
echo "Release artifacts: $version ($(git rev-parse --short HEAD)$dirty_note)"
for entry in "${built[@]}"; do
  dmg="${entry#* }"
  echo "  ${entry%% *}: $dmg ($(du -h "$dmg" | cut -f1 | tr -d ' ')) sha256 $(cut -d' ' -f1 "$dmg.sha256")"
done
