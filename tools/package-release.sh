#!/usr/bin/env bash
# Build and package batteries-included release zips: plugin + Blackmagic RAW
# runtime in the per-OS deps folder next to it — ready to drop into a plugin
# directory. Requires tools/extract-sdk.sh to have run (runtime libraries).
set -euo pipefail

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
RUNTIME="$REPO/third_party/braw/runtime"
OUT="$REPO/zig-out/release-zips"
VER=$(grep -m1 '\.version' "$REPO/build.zig.zon" | sed 's/.*"\(.*\)".*/\1/')

for f in linux-x86_64/libBlackmagicRawAPI.so windows-x86_64/BlackmagicRawAPI.dll \
    macos-universal/BlackmagicRawAPI.framework/BlackmagicRawAPI; do
    [ -f "$RUNTIME/$f" ] || { echo "error: $RUNTIME/$f missing - run tools/extract-sdk.sh --force first" >&2; exit 1; }
done
command -v 7z >/dev/null || { echo "error: 7z is required" >&2; exit 1; }

echo "== building release artifacts ($VER) =="
(cd "$REPO" && zig build release)

rm -rf "$OUT"
mkdir -p "$OUT"

write_notice() {
    cat > "$1/NOTICE.txt" <<'NOTE'
This folder contains the Blackmagic RAW API Libraries,
Copyright Blackmagic Design Pty. Ltd.
Redistributed together with the brawsource plugin under the
Blackmagic RAW SDK Developer License, clause 1.1(d)
(https://www.blackmagicdesign.com/developer).
NOTE
}

package() { # <label> <deps-dir-name> <runtime-src...>
    local label="$1" deps="$2"
    shift 2
    local stage="$OUT/stage/$label"
    mkdir -p "$stage/$deps"
    find "$REPO/zig-out/release/$label" -type f ! -name "*.pdb" -exec cp {} "$stage/" \;
    local src
    for src in "$@"; do
        cp -r "$src" "$stage/$deps/"
    done
    write_notice "$stage/$deps"
    # An empty manifest stops VapourSynth R74+ from loading the SDK libraries
    # as plugins.
    [[ "$label" != vapoursynth-* ]] || echo "[VapourSynth Manifest V1]" > "$stage/$deps/manifest.vs"
    # SDK license + attribution documents live next to the SDK libraries
    cp "$REPO/third_party/braw/sdk/Documents/License.rtf" \
       "$REPO/third_party/braw/sdk/Documents/Third Party Licenses.rtf" "$stage/$deps/"
    cp -r "$REPO/THIRD_PARTY_LICENSES" "$stage/"
    cp "$REPO/README.md" "$REPO/LICENSE" "$REPO/THIRD_PARTY_NOTICES.md" "$stage/"
    (cd "$stage" && 7z a -tzip -mx=9 "$OUT/brawsource-$VER-$label.zip" ./* >/dev/null)
    echo "packaged brawsource-$VER-$label.zip"
}

package vapoursynth-linux-x86_64 blackmagic_linux_deps "$RUNTIME/linux-x86_64/."
package vapoursynth-linux-x86_64-v3 blackmagic_linux_deps "$RUNTIME/linux-x86_64/."
package vapoursynth-windows-x86_64 blackmagic_win_deps "$RUNTIME/windows-x86_64/."
package vapoursynth-windows-x86_64-v3 blackmagic_win_deps "$RUNTIME/windows-x86_64/."
package vapoursynth-macos-x86_64 blackmagic_mac_deps "$RUNTIME/macos-universal/BlackmagicRawAPI.framework"
package vapoursynth-macos-arm64 blackmagic_mac_deps "$RUNTIME/macos-universal/BlackmagicRawAPI.framework"
package avisynth-windows-x86_64 blackmagic_win_deps "$RUNTIME/windows-x86_64/."
package avisynth-windows-x86_64-v3 blackmagic_win_deps "$RUNTIME/windows-x86_64/."

(cd "$OUT" && sha256sum brawsource-*.zip > SHA256SUMS.txt && cat SHA256SUMS.txt)
echo "release zips in $OUT"
