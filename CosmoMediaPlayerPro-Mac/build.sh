#!/bin/bash
# Builds "build/Cosmo Media Player Pro.app" from the Swift host here and upstream's web UI
# (../CosmoMediaPlayerPro-App/web), which is copied in unchanged. The version comes from
# upstream's project file, so a merged upstream release needs no edit here.
#
#   ARCHS="arm64 x86_64"   architectures to build (default: both, a universal app)
#   SIGN_ID="-"            codesign identity (default: ad-hoc)
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
upstream="$here/../CosmoMediaPlayerPro-App"
app="$here/build/Cosmo Media Player Pro.app"
archs=(${ARCHS:-arm64 x86_64})

"$here/check-upstream.sh"

version=$(sed -n 's:.*<Version>\(.*\)</Version>.*:\1:p' "$upstream/src/CosmoPlayer.csproj")
[ -n "$version" ] || { echo "could not read <Version> from upstream's CosmoPlayer.csproj" >&2; exit 1; }

rm -rf "$app" "$here/build/obj"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources" "$here/build/obj"

bins=()
for arch in "${archs[@]}"; do
  swiftc -O -swift-version 5 -target "$arch-apple-macos14.2" \
    -o "$here/build/obj/CosmoPlayer-$arch" "$here"/Sources/*.swift
  bins+=("$here/build/obj/CosmoPlayer-$arch")
done
lipo -create "${bins[@]}" -output "$app/Contents/MacOS/CosmoPlayer"

sed "s/__VERSION__/$version/g" "$here/Resources/Info.plist" > "$app/Contents/Info.plist"
cp "$here/Resources/shim.js" "$app/Contents/Resources/"
cp -R "$upstream/web" "$app/Contents/Resources/web"
# This fork's own defaults (defaults.txt) go into the copy; upstream's settings.js is untouched.
while read -r key value; do
  K="$key" V="$value" perl -0pi -e 's/^(\s*\Q$ENV{K}\E: \{ t: \x27\w+\x27, d: )[^,}\s]+/$1$ENV{V}/m or die' \
    "$app/Contents/Resources/web/js/settings.js" 2>/dev/null \
    || { echo "defaults.txt: no option '$key' in upstream's settings.js" >&2; exit 1; }
done < <(sed 's/#.*//' "$here/defaults.txt" | awk NF)
sips -s format icns "$upstream/src/app.ico" --out "$app/Contents/Resources/AppIcon.icns" >/dev/null
codesign --force --sign "${SIGN_ID:--}" "$app"

echo "built $app ($version, ${archs[*]})"
