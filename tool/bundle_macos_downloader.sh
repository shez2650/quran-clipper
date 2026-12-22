#!/bin/bash
set -euo pipefail
app="$1"
tools="$app/Contents/Resources/tools"
mkdir -p "$tools/licenses"
get_verified() {
  curl -fL --retry 3 "$1" -o "$2"
  printf '%s  %s\n' "$3" "$2" | shasum -a 256 -c -
}
get_verified 'https://github.com/yt-dlp/yt-dlp/releases/download/2026.10.26/yt-dlp_macos' \
  "$tools/yt-dlp_macos" '0f922c15ccc0b83eefa1c8bc9104e434318c4bf16e408e1ee93b7745a6efe0aa'
for arch in aarch64 x86_64; do
  case "$arch" in
    aarch64) hash='9f0bf660393da2eaff044cdc7444cb08c73f235849b61d224d825a194ce7c98e' ;;
    x86_64) hash='4b2f5edd2639b7470f034238b321d7002d8dfb4726d8558f52c17afac370eb2c' ;;
  esac
  get_verified "https://github.com/denoland/deno/releases/download/v2.9.8/deno-$arch-apple-darwin.zip" \
    "$tools/deno-$arch.zip" "$hash"
  mkdir -p "$tools/$arch"
  ditto -x -k "$tools/deno-$arch.zip" "$tools/$arch"
  rm "$tools/deno-$arch.zip"
done
lipo -create "$tools/aarch64/deno" "$tools/x86_64/deno" -output "$tools/deno"
rm -r "$tools/aarch64" "$tools/x86_64"
chmod 755 "$tools/deno" "$tools/yt-dlp_macos"
curl -fL 'https://raw.githubusercontent.com/yt-dlp/yt-dlp/2026.10.26/LICENSE' -o "$tools/licenses/yt-dlp-LICENSE"
curl -fL 'https://raw.githubusercontent.com/yt-dlp/yt-dlp/2026.10.26/THIRD_PARTY_LICENSES.txt' -o "$tools/licenses/yt-dlp-THIRD_PARTY_LICENSES.txt"
curl -fL 'https://raw.githubusercontent.com/denoland/deno/v2.9.8/LICENSE.md' -o "$tools/licenses/deno-LICENSE.md"
cp docs/macos-android-downloader.md "$tools/README.md"
test "$("$tools/yt-dlp_macos" --ignore-config --version)" = '2026.10.26'
