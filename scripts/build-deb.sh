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

echo "==== verify/patch b2g/omni.ja with Phase A1 Gecko patch ($GECKO_PATCH_12) ===="
B2G_TAR="$SERVE_DIR/b2g-123.0.en-US.linux-x86_64.tar.bz2"
OMNI_CHECK_DIR="$ROOT/work/b2g-omni-check"
rm -rf "$OMNI_CHECK_DIR"
mkdir -p "$OMNI_CHECK_DIR"
tar -xjf "$B2G_TAR" -C "$OMNI_CHECK_DIR" b2g/omni.ja
OMNI_STATUS=$(python3 "$ROOT/scripts/patch-omni-ja.py" \
    --omni "$OMNI_CHECK_DIR/b2g/omni.ja" \
    --patch "$ROOT/$GECKO_PATCH_12" \
    --expected-patch-sha256 "$GECKO_PATCH_12_SHA256" \
    --expected-after-sha256 "$GECKO_CONTENT_PERMISSION_PATCHED_SHA256" \
    --metadata-out "$ROOT/output/omni-ja-patch.json" \
    --check-only | python3 -c 'import json, sys; print(json.load(sys.stdin)["status"])')
rm -rf "$OMNI_CHECK_DIR"

if [ "$OMNI_STATUS" = "already_patched" ]; then
    echo "b2g/omni.ja already contains patched ContentPermissionPrompt.sys.mjs ($GECKO_CONTENT_PERMISSION_PATCHED_SHA256); no repack needed."
elif [ "$OMNI_STATUS" = "patched" ]; then
    echo "Repacking reused Gecko tarball with patched b2g/omni.ja..."
    B2G_REPACK_DIR="$ROOT/work/b2g-repack"
    rm -rf "$B2G_REPACK_DIR"
    mkdir -p "$B2G_REPACK_DIR"
    tar -xjf "$B2G_TAR" -C "$B2G_REPACK_DIR"
    python3 "$ROOT/scripts/patch-omni-ja.py" \
        --omni "$B2G_REPACK_DIR/b2g/omni.ja" \
        --patch "$ROOT/$GECKO_PATCH_12" \
        --expected-patch-sha256 "$GECKO_PATCH_12_SHA256" \
        --expected-after-sha256 "$GECKO_CONTENT_PERMISSION_PATCHED_SHA256" \
        --metadata-out "$ROOT/output/omni-ja-patch.json"
    rm -f "$B2G_TAR"
    tar -cjf "$B2G_TAR" -C "$B2G_REPACK_DIR" b2g
    rm -rf "$B2G_REPACK_DIR"
    echo "Repacked $B2G_TAR (sha256=$(sha256sum "$B2G_TAR" | awk '{print $1}'))"
else
    echo "ERROR: unexpected omni.ja patch status: $OMNI_STATUS" >&2
    exit 1
fi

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

echo "==== verify & apply Phase A1 Nutria reconnect patch ($NUTRIA_PATCH_11) ===="
NUTRIA_A1_PATCH="$ROOT/$NUTRIA_PATCH_11"
[ -f "$NUTRIA_A1_PATCH" ] || { echo "ERROR: missing Nutria patch $NUTRIA_A1_PATCH" >&2; exit 1; }
ACTUAL_NUTRIA_PATCH_SHA=$(sha256sum "$NUTRIA_A1_PATCH" | awk '{print $1}')
if [ "$ACTUAL_NUTRIA_PATCH_SHA" != "$NUTRIA_PATCH_11_SHA256" ]; then
    echo "ERROR: Nutria patch SHA-256 mismatch (expected=$NUTRIA_PATCH_11_SHA256 actual=$ACTUAL_NUTRIA_PATCH_SHA)" >&2
    exit 1
fi
git apply --check "$NUTRIA_A1_PATCH" || {
    echo "ERROR: $NUTRIA_PATCH_11 does not apply cleanly to nutria @ $NUTRIA_COMMIT" >&2
    exit 1
}
git apply "$NUTRIA_A1_PATCH"
PATCHED_API_DAEMON_JS_SHA=$(sha256sum apps/shared/js/api_daemon.js | awk '{print $1}')
PATCHED_CONTENT_MGR_JS_SHA=$(sha256sum apps/shared/js/content_manager.js | awk '{print $1}')
PATCHED_CONTACTS_MAIN_JS_SHA=$(sha256sum apps/contacts/js/main.js | awk '{print $1}')
echo "Phase A1 Nutria patch applied cleanly ($ACTUAL_NUTRIA_PATCH_SHA)"
echo "  apps/shared/js/api_daemon.js:      $PATCHED_API_DAEMON_JS_SHA"
echo "  apps/shared/js/content_manager.js: $PATCHED_CONTENT_MGR_JS_SHA"
echo "  apps/contacts/js/main.js:          $PATCHED_CONTACTS_MAIN_JS_SHA"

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

echo "==== verify Phase A1 payloads inside packaged .deb ===="
DEB_VERIFY_DIR="$ROOT/work/deb-verify"
rm -rf "$DEB_VERIFY_DIR"
mkdir -p "$DEB_VERIFY_DIR"
dpkg-deb -x "$ROOT/output/$DEB_NAME" "$DEB_VERIFY_DIR"

# 1. Verify patched api-daemon session.js inside .deb
ACTUAL_SESSION_JS_SHA=$(gzip -dc "$DEB_VERIFY_DIR/opt/capyloon/api-daemon/http_root/api/v1/shared/session.js.gz" | sha256sum | awk '{print $1}')
[ "$ACTUAL_SESSION_JS_SHA" = "$API_DAEMON_SESSION_JS_PATCHED_SHA256" ] || {
    echo "ERROR: .deb session.js SHA-256 mismatch (expected=$API_DAEMON_SESSION_JS_PATCHED_SHA256 actual=$ACTUAL_SESSION_JS_SHA)" >&2
    exit 1
}
echo "  OK .deb session.js ($ACTUAL_SESSION_JS_SHA)"

# 2. Verify patched Nutria shared/application.zip and contacts/application.zip inside .deb
python3 -c '
import hashlib, sys, zipfile
verify_dir, exp_api, exp_cm, exp_contacts = sys.argv[1:5]
with zipfile.ZipFile(f"{verify_dir}/opt/capyloon/webapps/shared/application.zip") as z:
    got_api = hashlib.sha256(z.read("js/api_daemon.js")).hexdigest()
    got_cm = hashlib.sha256(z.read("js/content_manager.js")).hexdigest()
assert got_api == exp_api, f"shared api_daemon.js mismatch: {got_api} != {exp_api}"
assert got_cm == exp_cm, f"shared content_manager.js mismatch: {got_cm} != {exp_cm}"
with zipfile.ZipFile(f"{verify_dir}/opt/capyloon/webapps/contacts/application.zip") as z:
    got_contacts = hashlib.sha256(z.read("js/main.js")).hexdigest()
assert got_contacts == exp_contacts, f"contacts main.js mismatch: {got_contacts} != {exp_contacts}"
print(f"  OK .deb shared/application.zip (api_daemon.js={got_api[:12]}, content_manager.js={got_cm[:12]})")
print(f"  OK .deb contacts/application.zip (main.js={got_contacts[:12]})")
' "$DEB_VERIFY_DIR" "$PATCHED_API_DAEMON_JS_SHA" "$PATCHED_CONTENT_MGR_JS_SHA" "$PATCHED_CONTACTS_MAIN_JS_SHA"

# 3. Verify patched Gecko ContentPermissionPrompt.sys.mjs inside .deb b2g/omni.ja
DEB_OMNI_STATUS=$(python3 "$ROOT/scripts/patch-omni-ja.py" \
    --omni "$DEB_VERIFY_DIR/opt/capyloon/b2g/omni.ja" \
    --patch "$ROOT/$GECKO_PATCH_12" \
    --expected-patch-sha256 "$GECKO_PATCH_12_SHA256" \
    --expected-after-sha256 "$GECKO_CONTENT_PERMISSION_PATCHED_SHA256" \
    --check-only | python3 -c 'import json, sys; print(json.load(sys.stdin)["status"])')
[ "$DEB_OMNI_STATUS" = "already_patched" ] || {
    echo "ERROR: .deb b2g/omni.ja is not patched (status=$DEB_OMNI_STATUS)" >&2
    exit 1
}
echo "  OK .deb b2g/omni.ja ContentPermissionPrompt.sys.mjs ($GECKO_CONTENT_PERMISSION_PATCHED_SHA256)"

# 4. Verify Phase A2 Gecko content sandbox library is present inside .deb
[ -f "$DEB_VERIFY_DIR/opt/capyloon/b2g/libmozsandbox.so" ] || {
    echo "ERROR: .deb missing /opt/capyloon/b2g/libmozsandbox.so (Phase A2 sandbox build required)" >&2
    exit 1
}
LIBMOZSANDBOX_SHA=$(sha256sum "$DEB_VERIFY_DIR/opt/capyloon/b2g/libmozsandbox.so" | awk '{print $1}')
echo "  OK .deb b2g/libmozsandbox.so ($LIBMOZSANDBOX_SHA)"
rm -rf "$DEB_VERIFY_DIR"

{
    printf 'phase-a2-security\n'
    printf 'api-daemon-patch-43fe4642 %s %s\n' "$API_DAEMON_PATCH_43FE4642" "$API_DAEMON_PATCH_43FE4642_SHA256"
    printf 'api-daemon-patch-bc28ea51 %s %s\n' "$API_DAEMON_PATCH_BC28EA51" "$API_DAEMON_PATCH_BC28EA51_SHA256"
    printf 'api-daemon-session.js %s\n' "$ACTUAL_SESSION_JS_SHA"
    printf 'nutria-patch-11 %s %s\n' "$NUTRIA_PATCH_11" "$ACTUAL_NUTRIA_PATCH_SHA"
    printf 'nutria-api_daemon.js %s\n' "$PATCHED_API_DAEMON_JS_SHA"
    printf 'nutria-content_manager.js %s\n' "$PATCHED_CONTENT_MGR_JS_SHA"
    printf 'nutria-contacts-main.js %s\n' "$PATCHED_CONTACTS_MAIN_JS_SHA"
    printf 'gecko-patch-12 %s %s\n' "$GECKO_PATCH_12" "$GECKO_PATCH_12_SHA256"
    printf 'gecko-ContentPermissionPrompt.sys.mjs %s\n' "$GECKO_CONTENT_PERMISSION_PATCHED_SHA256"
    printf 'gecko-libmozsandbox.so %s\n' "$LIBMOZSANDBOX_SHA"
} > "$ROOT/output/phase-a1-patches.txt"
cp "$ROOT/output/phase-a1-patches.txt" "$ROOT/output/phase-a2-security-manifest.txt"
cat "$ROOT/output/phase-a2-security-manifest.txt"

echo "==== Phase A1 packaging complete (ISO and plymouth boot-theme intentionally omitted) ===="
ls -la "$ROOT/output"
