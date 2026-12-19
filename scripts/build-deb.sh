#!/bin/bash
# Stage 3: Build the Capyloon desktop .deb via pinned Nutria's jackady builder,
# using normalized artifacts produced by Stage 1 & 2 (served strictly over
# loopback 127.0.0.1 and stopped cleanly on exit).
#
# Stage 1 milestone omits ISO and plymouth boot-theme packaging by default
# (set BUILD_PLYMOUTH=1 to opt into plymouth packaging later).
# Produces:
#   output/capyloon-desktop_<ver>_amd64.deb
#   output/deb-sha256.txt
#   output/nutria-source-revision.txt
set -euo pipefail

ROOT="${GITHUB_WORKSPACE:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"
# shellcheck source=../pins.env
source "$ROOT/pins.env"

ARTIFACTS_IN="${ARTIFACTS_DIR:-$ROOT/work/artifacts}"
SERVE_DIR="$ROOT/work/artifacts-normalized"
HTTP_HOST="127.0.0.1"
HTTP_PORT="${ARTIFACTS_HTTP_PORT:-18080}"
HTTP_PID=""

cleanup() {
    local rc=$?
    if [ -n "$HTTP_PID" ] && kill -0 "$HTTP_PID" 2>/dev/null; then
        echo "==== stopping loopback artifact HTTP server (pid=$HTTP_PID) ===="
        kill "$HTTP_PID" 2>/dev/null || true
        wait "$HTTP_PID" 2>/dev/null || true
    fi
    exit "$rc"
}
trap cleanup EXIT INT TERM

mkdir -p "$ROOT/output" "$ROOT/work"
rm -rf "$SERVE_DIR"
mkdir -p "$SERVE_DIR"

echo "==== normalize extracted artifact paths from $ARTIFACTS_IN ===="
[ -d "$ARTIFACTS_IN" ] || { echo "ERROR: artifacts input dir not found: $ARTIFACTS_IN" >&2; exit 1; }
find "$ARTIFACTS_IN" -maxdepth 3 -type f | sort

REQUIRED_FILES=(
    "b2g-123.0.en-US.linux-x86_64.tar.bz2"
    "api-daemon-${TARGET_TRIPLE}.tar.xz"
    "b2ghald-${TARGET_TRIPLE}.tar.xz"
    "ipfsd-${TARGET_TRIPLE}.tar.xz"
)

for f in "${REQUIRED_FILES[@]}"; do
    MATCH=$(find "$ARTIFACTS_IN" -type f -name "$f" | head -1 || true)
    if [ -z "$MATCH" ]; then
        echo "ERROR: required artifact not found under $ARTIFACTS_IN: $f" >&2
        exit 1
    fi
    ln -sf "$MATCH" "$SERVE_DIR/$f"
done

# Copy any checksum/revision manifests if present and verify archive digests.
while IFS= read -r manifest; do
    [ -n "$manifest" ] || continue
    echo "Verifying checksums from $manifest ..."
    while read -r expected_hash rel_path; do
        [ -n "${expected_hash:-}" ] || continue
        base=$(basename "$rel_path")
        if [ -f "$SERVE_DIR/$base" ]; then
            actual_hash=$(sha256sum "$SERVE_DIR/$base" | awk '{print $1}')
            if [ "$actual_hash" != "$expected_hash" ]; then
                echo "ERROR: SHA-256 mismatch for $base (expected=$expected_hash actual=$actual_hash)" >&2
                exit 1
            fi
            echo "  OK $base ($actual_hash)"
        fi
    done < "$manifest"
done < <(find "$ARTIFACTS_IN" -type f \( -name "gecko-sha256.txt" -o -name "daemon-sha256.txt" \) | sort)

echo "==== normalized artifacts ready ===="
ls -la "$SERVE_DIR"

echo "==== serve normalized artifacts strictly on ${HTTP_HOST}:${HTTP_PORT} ===="
python3 -m http.server --bind "$HTTP_HOST" --directory "$SERVE_DIR" "$HTTP_PORT" \
    >"$ROOT/work/artifact-http.log" 2>&1 &
HTTP_PID=$!

READY=0
for _ in $(seq 1 30); do
    if ! kill -0 "$HTTP_PID" 2>/dev/null; then
        echo "ERROR: loopback HTTP server exited prematurely" >&2
        cat "$ROOT/work/artifact-http.log" >&2 || true
        exit 1
    fi
    if curl -fsSI "http://${HTTP_HOST}:${HTTP_PORT}/b2g-123.0.en-US.linux-x86_64.tar.bz2" >/dev/null 2>&1; then
        READY=1
        break
    fi
    sleep 0.5
done
[ "$READY" -eq 1 ] || {
    echo "ERROR: loopback HTTP server did not become ready on ${HTTP_HOST}:${HTTP_PORT}" >&2
    cat "$ROOT/work/artifact-http.log" >&2 || true
    exit 1
}
echo "Loopback HTTP server ready (pid=$HTTP_PID)"

echo "==== checkout pinned nutria ($NUTRIA_COMMIT) ===="
cd "$ROOT/work"
bash "$ROOT/scripts/git-checkout-pinned.sh" "$NUTRIA_REPO" "$ROOT/work/nutria" "$NUTRIA_COMMIT"
cd "$ROOT/work/nutria"

ACTUAL_NUTRIA=$(git rev-parse HEAD)
[ "$ACTUAL_NUTRIA" = "$NUTRIA_COMMIT" ] || {
    echo "ERROR: nutria HEAD mismatch ($ACTUAL_NUTRIA != $NUTRIA_COMMIT)" >&2
    exit 1
}
echo "$ACTUAL_NUTRIA" > "$ROOT/output/nutria-source-revision.txt"

echo "==== install pinned Rust toolchain for nutria ($RUST_NUTRIA) ===="
rustup toolchain install "$RUST_NUTRIA" --profile minimal 2>&1 | tail -1
export RUSTUP_TOOLCHAIN="$RUST_NUTRIA"
rustc --version

echo "==== verify & apply desktop (x86_64) integration patch cleanly ===="
PATCH_FILE="$ROOT/patches/nutria-start-sh-desktop.patch"
[ -f "$PATCH_FILE" ] || { echo "ERROR: missing patch $PATCH_FILE" >&2; exit 1; }
git apply --check "$PATCH_FILE" || {
    echo "ERROR: desktop patch does not apply cleanly to nutria @ $NUTRIA_COMMIT" >&2
    exit 1
}
git apply "$PATCH_FILE"
echo "Desktop patch applied cleanly"

echo "==== write loopback prebuilts override ===="
cat > prebuilts-ci.json <<EOF
{
  "${TARGET_TRIPLE}": {
    "b2g": "http://${HTTP_HOST}:${HTTP_PORT}/b2g-123.0.en-US.linux-x86_64.tar.bz2",
    "api-daemon": "http://${HTTP_HOST}:${HTTP_PORT}/api-daemon-${TARGET_TRIPLE}.tar.xz",
    "b2ghald": "http://${HTTP_HOST}:${HTTP_PORT}/b2ghald-${TARGET_TRIPLE}.tar.xz",
    "ipfsd": "http://${HTTP_HOST}:${HTTP_PORT}/ipfsd-${TARGET_TRIPLE}.tar.xz"
  }
}
EOF
export NUTRIA_PREBUILTS_JSON="$PWD/prebuilts-ci.json"

echo "==== jackady: update prebuilts ===="
./jackady update-prebuilts --target "$TARGET_TRIPLE"

# jackady update-prebuilts can exit 0 on download errors; verify every expected unpacked file!
for expected in \
    "prebuilts/env" \
    "prebuilts/b2g/b2g" \
    "prebuilts/${TARGET_TRIPLE}/api-daemon" \
    "prebuilts/${TARGET_TRIPLE}/appscmd" \
    "prebuilts/${TARGET_TRIPLE}/b2ghald" \
    "prebuilts/${TARGET_TRIPLE}/b2ghalctl" \
    "prebuilts/${TARGET_TRIPLE}/ipfsd" \
    "prebuilts/http_root/api/v1/shared/core.js.gz" ; do
    [ -f "$expected" ] || {
        echo "ERROR: jackady update-prebuilts did not produce $expected" >&2
        exit 1
    }
done
echo "Verified all unpacked prebuilt binaries and http_root"

echo "==== jackady: clean ===="
./jackady clean

echo "==== jackady: build deb (device=desktop) ===="
./jackady deb --device desktop

echo "==== collect & verify deb ===="
ls -la builder/output/debian/
DEB_SRC=$(ls -1 builder/output/debian/capyloon-desktop_*.deb 2>/dev/null | head -1 || true)
if [ -z "$DEB_SRC" ]; then
    echo "ERROR: capyloon-desktop_*.deb not found" >&2
    find builder/output -name "*.deb" >&2 || true
    exit 1
fi
DEB_NAME=$(basename "$DEB_SRC")
cp -v "$DEB_SRC" "$ROOT/output/$DEB_NAME"

dpkg-deb --info "$ROOT/output/$DEB_NAME"
dpkg-deb --contents "$ROOT/output/$DEB_NAME" > "$ROOT/work/deb-contents.txt"
head -40 "$ROOT/work/deb-contents.txt"

(cd "$ROOT/output" && sha256sum "$DEB_NAME" > deb-sha256.txt)
cat "$ROOT/output/deb-sha256.txt"

echo "==== Stage 1 complete (ISO and plymouth boot-theme intentionally omitted) ===="
ls -la "$ROOT/output"
