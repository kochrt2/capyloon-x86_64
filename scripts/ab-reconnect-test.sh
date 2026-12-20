#!/bin/bash
# Phase A1: Controlled A/B Xvfb test comparing unpatched baseline .deb vs
# Phase A1 reliability .deb (api-daemon 43fe4642 + bc28ea51, Nutria patch 11
# handle-invalidation/observer recovery, Gecko patch 12 ContentPermissionPrompt
# in b2g/omni.ja) across a real 10s api-daemon restart while Contacts is open.
set -euo pipefail

ROOT="${GITHUB_WORKSPACE:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"
# shellcheck source=../pins.env
source "$ROOT/pins.env"
BASELINE_DEB_DIR="${BASELINE_DEB_DIR:-$ROOT/work/baseline-deb}"
PATCHED_DEB_DIR="${PATCHED_DEB_DIR:-$ROOT/work/patched-deb}"
OUT_DIR="${AB_OUT_DIR:-$ROOT/output/ab-reconnect}"
OUTAGE_SECONDS="${OUTAGE_SECONDS:-10}"
PER_ARM_TIMEOUT="${PER_ARM_TIMEOUT:-240}"
DISPLAY_NUM="${AB_DISPLAY_NUM:-98}"
WIN_W=480
WIN_H=854

mkdir -p "$OUT_DIR"

BASELINE_DEB=$(find "$BASELINE_DEB_DIR" -maxdepth 3 -type f -name "capyloon-desktop_*.deb" | head -1 || true)
PATCHED_DEB=$(find "$PATCHED_DEB_DIR" -maxdepth 3 -type f -name "capyloon-desktop_*.deb" | head -1 || true)
[ -n "$BASELINE_DEB" ] || { echo "ERROR: baseline .deb not found under $BASELINE_DEB_DIR" >&2; exit 1; }
[ -n "$PATCHED_DEB" ] || { echo "ERROR: patched .deb not found under $PATCHED_DEB_DIR" >&2; exit 1; }

echo "Baseline .deb: $BASELINE_DEB"
echo "Patched  .deb: $PATCHED_DEB"

echo "==== install runtime & Xvfb test prerequisites ===="
sudo apt-get update -qq
sudo apt-get install -y -qq \
    libgtk-3-0 libasound2 libdbus-glib-1-2 libxt6 libpulse0 \
    libegl1 libgl1-mesa-dri libglx-mesa0 libgles2 \
    xvfb openbox dbus-x11 x11-utils xdotool imagemagick \
    python3 python3-pil curl fonts-dejavu-core fonts-liberation

command -v node >/dev/null 2>&1 || { echo "ERROR: node is required for verify-session-js.mjs" >&2; exit 1; }
node --version

run_arm() {
    local arm="$1"
    local deb_path="$2"
    local arm_dir="$OUT_DIR/$arm"
    local run_home
    run_home=$(mktemp -d "/tmp/capyloon-ab-${arm}.XXXXXX")
    mkdir -p "$arm_dir" "$run_home/.capyloon/profile" "$run_home/.capyloon/api-daemon" \
        "$run_home/.capyloon/ipfsd" "$run_home/.config/openbox" "$run_home/run" "$run_home/shared-js"
    chmod 700 "$run_home/run"

    echo "============================================================"
    echo "==== Phase A1 A/B Arm: ${arm} ($(basename "$deb_path")) ===="
    echo "============================================================"

    # Clean unpack into /opt/capyloon with zero cross-arm contamination
    sudo rm -rf /opt/capyloon
    sudo dpkg-deb -x "$deb_path" /

    local deb_sha session_gz_sha session_js_sha
    deb_sha=$(sha256sum "$deb_path" | awk '{print $1}')
    session_gz_sha=$(sha256sum /opt/capyloon/api-daemon/http_root/api/v1/shared/session.js.gz | awk '{print $1}')

    # Decompress built shared JS from the unpacked .deb and verify session.js directly
    for gz in /opt/capyloon/api-daemon/http_root/api/v1/shared/*.js.gz; do
        base=$(basename "$gz" .gz)
        gzip -dc "$gz" > "$run_home/shared-js/$base"
    done
    cp "$run_home/shared-js/session.js" "$arm_dir/session.js"
    session_js_sha=$(sha256sum "$arm_dir/session.js" | awk '{print $1}')
    echo "[${arm}] session.js SHA-256:    ${session_js_sha}"
    echo "[${arm}] session.js.gz SHA-256: ${session_gz_sha}"

    # Verify b2g/omni.ja ContentPermissionPrompt.sys.mjs state for this arm
    python3 "$ROOT/scripts/patch-omni-ja.py" \
        --omni /opt/capyloon/b2g/omni.ja \
        --patch "$ROOT/$GECKO_PATCH_12" \
        --expected-patch-sha256 "$GECKO_PATCH_12_SHA256" \
        --expected-after-sha256 "$GECKO_CONTENT_PERMISSION_PATCHED_SHA256" \
        --metadata-out "$arm_dir/omni-ja-check.json" \
        --check-only >/dev/null
    python3 -c '
import json, sys
arm, check_path, unpatched_sha, patched_sha = sys.argv[1:5]
r = json.load(open(check_path))
if arm == "baseline":
    assert r["status"] == "patched", f"baseline omni.ja unexpectedly already patched: {r}"
    assert r["entry_before_sha256"] == unpatched_sha, f"baseline omni.ja sha mismatch: {r}"
elif arm == "patched":
    assert r["status"] == "already_patched", f"patched omni.ja missing patch 12: {r}"
    assert r["entry_before_sha256"] == patched_sha, f"patched omni.ja sha mismatch: {r}"
st = r["status"]
sha12 = r["entry_before_sha256"][:12]
print(f"[{arm}] b2g/omni.ja ContentPermissionPrompt check OK (status={st}, sha={sha12})")
' "$arm" "$arm_dir/omni-ja-check.json" "$GECKO_CONTENT_PERMISSION_UNPATCHED_SHA256" "$GECKO_CONTENT_PERMISSION_PATCHED_SHA256"

    node "$ROOT/scripts/verify-session-js.mjs" "$run_home/shared-js" | tee "$arm_dir/session-js-check.json"

    # Assert expected baseline vs patched properties before running live Xvfb test
    python3 -c '
import json, sys
arm = sys.argv[1]
r = json.load(open(sys.argv[2]))
delays = [d["coerced_ms"] for d in r["scheduled_delays"]]
if arm == "baseline":
    assert not r["has_unregister_method"], "baseline unexpectedly has unRegisterObjects"
    assert all(d["delay_type"] == "function" for d in r["scheduled_delays"]), f"baseline unexpected delays: {r}"
elif arm == "patched":
    assert r["has_unregister_method"], "patched missing unRegisterObjects (43fe4642)"
    assert r["register_with_unregister_token"], "patched missing FinalizationRegistry unregister token (43fe4642)"
    assert r["unregister_called_on_disconnect"], "patched did not call unregister on disconnect (43fe4642)"
    assert r["connected_cleared_without_callback"], "patched did not clear connected without callback (bc28ea51)"
    assert delays == [1000, 2000, 4000, 8000, 8000], f"patched backoff mismatch: {delays}"
unreg = r["unregister_called_on_disconnect"]
print(f"[{arm}] Built session.js verification OK (delays={delays}, unregister={unreg})")
' "$arm" "$arm_dir/session-js-check.json"

    rm -f /tmp/api-daemon-socket /tmp/apps_service_uds.sock /tmp/ipfsd.http \
        /tmp/b2gkiller_hints /tmp/prochints.dat /tmp/sideloaded_application.zip

    cat > "$run_home/.config/openbox/rc.xml" <<'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<openbox_config xmlns="http://openbox.org/3.4/rc">
  <applications>
    <application class="*">
      <decor>no</decor>
      <position force="yes"><x>0</x><y>0</y></position>
      <maximized>yes</maximized>
      <focus>yes</focus>
    </application>
  </applications>
</openbox_config>
EOF

    sed -e "s#__HOME__#${run_home}#g" /opt/capyloon/api-daemon/config.toml \
        > "$run_home/.capyloon/api-daemon-config.toml"
    sed -e "s#__HOME__#${run_home}#g" /opt/capyloon/ipfsd/config.toml \
        > "$run_home/.capyloon/ipfsd-config.toml"

    python3 -c '
import json, re, sys
raw = open("/opt/capyloon/api-daemon/default-settings.json", encoding="utf-8").read()
data = json.loads(re.sub(r",\s*([}\]])", r"\1", raw))
data["ftu.done"] = True
with open(sys.argv[1], "w", encoding="utf-8") as out:
    json.dump(data, out, indent=2)
' "$run_home/.capyloon/default-settings.json"

    cp /opt/capyloon/b2g/defaults/pref/user.js "$run_home/.capyloon/profile/user.js"
    cat >> "$run_home/.capyloon/profile/user.js" <<'EOF'

// Headless Xvfb software rendering & deterministic CI logging
user_pref("gfx.webrender.software", true);
user_pref("layers.acceleration.disabled", true);
user_pref("gfx.x11-egl.force-disabled", true);
user_pref("devtools.console.stdout.content", true);
user_pref("devtools.console.stdout.chrome", true);
user_pref("browser.dom.window.dump.enabled", true);
EOF

    cat > "$run_home/driver.sh" <<'DRIVER_EOF'
#!/bin/bash
set -euo pipefail

ARM="$1"
ARM_DIR="$2"
RUN_HOME="$3"
ROOT="$4"
DISPLAY_NUM="$5"
WIN_W="$6"
WIN_H="$7"
OUTAGE_SECONDS="$8"
DEB_NAME="$9"
DEB_SHA="${10}"
SESSION_JS_SHA="${11}"
SESSION_GZ_SHA="${12}"

export HOME="$RUN_HOME"
export XDG_CONFIG_HOME="$RUN_HOME/.config"
export XDG_CACHE_HOME="$RUN_HOME/.cache"
export XDG_DATA_HOME="$RUN_HOME/.local/share"
export XDG_RUNTIME_DIR="$RUN_HOME/run"
export DISPLAY=":${DISPLAY_NUM}"
export MOZ_ENABLE_WAYLAND=0
export GDK_BACKEND=x11
export LIBGL_ALWAYS_SOFTWARE=1
export GALLIUM_DRIVER=llvmpipe
export MOZ_ACCELERATED=0
unset MOZ_DISABLE_CONTENT_SANDBOX
export MOZ_CRASHREPORTER_DISABLE=1
export RUST_LOG=info

XVFB_PID=""
WM_PID=""
DAEMON_PID=""
IPFSD_PID=""
B2G_PID=""

now_ms() {
    python3 -c 'import time; print(int(time.time() * 1000))'
}

cleanup_arm() {
    local rc=$?
    for pid in "$B2G_PID" "$DAEMON_PID" "$IPFSD_PID" "$WM_PID" "$XVFB_PID"; do
        if [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null; then
            kill "$pid" 2>/dev/null || true
        fi
    done
    sleep 1
    for pid in "$B2G_PID" "$DAEMON_PID" "$IPFSD_PID" "$WM_PID" "$XVFB_PID"; do
        if [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null; then
            kill -9 "$pid" 2>/dev/null || true
        fi
    done
    wait 2>/dev/null || true
    rm -f /tmp/api-daemon-socket /tmp/apps_service_uds.sock /tmp/ipfsd.http \
        /tmp/b2gkiller_hints /tmp/prochints.dat /tmp/sideloaded_application.zip
    exit "$rc"
}
trap cleanup_arm EXIT INT TERM

start_api_daemon() {
    local log_file="$1"
    export DEFAULT_SETTINGS="$RUN_HOME/.capyloon/default-settings.json"
    (
        cd "$RUN_HOME/.capyloon/api-daemon"
        exec /opt/capyloon/api-daemon/api-daemon "$RUN_HOME/.capyloon/api-daemon-config.toml"
    ) >"$log_file" 2>&1 &
    DAEMON_PID=$!

    local ready=0
    for _ in $(seq 1 60); do
        if ! kill -0 "$DAEMON_PID" 2>/dev/null; then
            echo "ERROR: api-daemon exited prematurely ($log_file)" >&2
            return 1
        fi
        if [ -S /tmp/api-daemon-socket ] && [ -S /tmp/apps_service_uds.sock ] && \
           curl --compressed -fsS --max-time 2 http://127.0.0.1:8081/api/v1/shared/session.js >/dev/null 2>&1; then
            ready=1
            break
        fi
        sleep 0.5
    done
    [ "$ready" -eq 1 ] || { echo "ERROR: api-daemon failed readiness ($log_file)" >&2; return 1; }
}

echo "[${ARM}] Starting Xvfb ${DISPLAY} (${WIN_W}x${WIN_H}x24) and openbox..."
Xvfb "${DISPLAY}" -screen 0 "${WIN_W}x${WIN_H}x24" -nolisten tcp -ac >"$ARM_DIR/xvfb.log" 2>&1 &
XVFB_PID=$!
for _ in $(seq 1 30); do
    xdpyinfo -display "$DISPLAY" >/dev/null 2>&1 && break
    sleep 0.2
done
openbox --config-file "$RUN_HOME/.config/openbox/rc.xml" >"$ARM_DIR/openbox.log" 2>&1 &
WM_PID=$!
sleep 0.5

echo "[${ARM}] Starting api-daemon (phase 1) and ipfsd..."
start_api_daemon "$ARM_DIR/api-daemon-phase1.log"
/opt/capyloon/ipfsd/ipfsd --cfg "$RUN_HOME/.capyloon/ipfsd-config.toml" >"$ARM_DIR/ipfsd.log" 2>&1 &
IPFSD_PID=$!

echo "[${ARM}] Launching b2g with millisecond-timestamped gecko.log..."
mkfifo "$RUN_HOME/gecko.fifo"
python3 -u -c '
import sys, time
with open(sys.argv[1], "r", encoding="utf-8", errors="replace") as fin, \
     open(sys.argv[2], "w", encoding="utf-8") as fout:
    for line in fin:
        fout.write(f"[{int(time.time() * 1000)}] {line}")
        fout.flush()
' "$RUN_HOME/gecko.fifo" "$ARM_DIR/gecko.log" &
LOGGER_PID=$!

/opt/capyloon/b2g/b2g --type=desktop "--size=${WIN_W}x${WIN_H}" \
    -profile "$RUN_HOME/.capyloon/profile/" >"$RUN_HOME/gecko.fifo" 2>&1 &
B2G_PID=$!

WIN_ID=""
SHELL_READY=0
for i in $(seq 1 120); do
    kill -0 "$B2G_PID" 2>/dev/null || { echo "ERROR: b2g crashed during boot" >&2; exit 1; }
    if [ -z "$WIN_ID" ]; then
        WIN_ID=$(xdotool search --onlyvisible --pid "$B2G_PID" 2>/dev/null | head -1 || true)
        [ -n "$WIN_ID" ] || WIN_ID=$(xdotool search --onlyvisible --name "Capyloon" 2>/dev/null | head -1 || true)
    fi
    if [ -n "$WIN_ID" ] && grep -q "hideLogo transitionend" "$ARM_DIR/gecko.log" 2>/dev/null; then
        if grep -q "XAC: Homescreen received ready!" "$ARM_DIR/gecko.log" 2>/dev/null || [ "$i" -ge 40 ]; then
            SHELL_READY=1
            break
        fi
    fi
    sleep 0.5
done
[ "$SHELL_READY" -eq 1 ] || { echo "ERROR: shell did not reach ready state" >&2; exit 1; }
sleep 1.5
import -window root "$ARM_DIR/shell.png"

echo "[${ARM}] Opening Contacts app (http://contacts.localhost:8081/index.html)..."
xdotool windowactivate --sync "$WIN_ID" 2>/dev/null || true
xdotool mousemove 240 120 click 1
sleep 0.4
xdotool key --clearmodifiers ctrl+t
sleep 1.0
xdotool type --clearmodifiers --delay 20 "http://contacts.localhost:8081/index.html"
sleep 0.4
xdotool key --clearmodifiers Return

CONTACTS_READY=0
for _ in $(seq 1 50); do
    kill -0 "$B2G_PID" 2>/dev/null || { echo "ERROR: b2g crashed opening Contacts" >&2; exit 1; }
    if grep -q "Contacts list updated: 0 contacts" "$ARM_DIR/gecko.log" 2>/dev/null; then
        CONTACTS_READY=1
        break
    fi
    sleep 0.5
done
if [ "$CONTACTS_READY" -ne 1 ]; then
    echo "[${ARM}] Ctrl+t fallback: clicking homescreen search bar..."
    xdotool mousemove 240 790 click 1
    sleep 0.8
    xdotool key --clearmodifiers ctrl+a BackSpace
    xdotool type --clearmodifiers --delay 20 "http://contacts.localhost:8081/index.html"
    sleep 0.4
    xdotool key --clearmodifiers Return
    for _ in $(seq 1 40); do
        if grep -q "Contacts list updated: 0 contacts" "$ARM_DIR/gecko.log" 2>/dev/null; then
            CONTACTS_READY=1
            break
        fi
        sleep 0.5
    done
fi
[ "$CONTACTS_READY" -eq 1 ] || {
    import -window root "$ARM_DIR/contacts-open-timeout.png" || true
    echo "ERROR: Contacts app did not initialize" >&2
    exit 1
}
sleep 1.0
import -window root "$ARM_DIR/contacts-initial.png"

add_contact_via_ui() {
    local contact_name="$1"
    local contact_phone="$2"
    local contact_email="$3"
    local form_png="$4"

    # Open the New Contact drawer (#action-add-contact exact center at 410, 767)
    xdotool windowactivate --sync "$WIN_ID" 2>/dev/null || true
    xdotool mousemove 410 767 click 1
    sleep 1.5

    # Click drawer title to ensure focus inside drawer, then Tab into Name/Phone/Email
    xdotool mousemove 240 50 click 1
    sleep 0.3
    xdotool key --clearmodifiers Tab
    sleep 0.3
    xdotool type --clearmodifiers --delay 20 "$contact_name"
    sleep 0.2
    xdotool key --clearmodifiers Tab
    sleep 0.2
    xdotool type --clearmodifiers --delay 20 "$contact_phone"
    sleep 0.2
    xdotool key --clearmodifiers Tab
    sleep 0.2
    xdotool type --clearmodifiers --delay 20 "$contact_email"
    sleep 0.4
    import -window root "$form_png"

    # Submit via Ok button (#add-contact-ok exact center at 436, 777)
    xdotool mousemove 436 777 click 1
    sleep 0.8
}

echo "[${ARM}] Adding synthetic contact #1 (Alice Baseline) BEFORE api-daemon restart..."
add_contact_via_ui "Alice Baseline" "555-0100" "alice@example.invalid" "$ARM_DIR/contacts-add-form-before.png"

BEFORE_SAVED=0
for _ in $(seq 1 20); do
    if grep -q "Contacts list updated: 1 contacts" "$ARM_DIR/gecko.log" 2>/dev/null; then
        BEFORE_SAVED=1
        break
    fi
    sleep 0.5
done
if [ "$BEFORE_SAVED" -ne 1 ]; then
    # Fallback: Tab from email -> select -> switch -> cancel -> ok -> Return
    echo "[${ARM}] Ok click fallback via keyboard Tab x4 + Return..."
    xdotool key --clearmodifiers Tab Tab Tab Tab Return
    for _ in $(seq 1 20); do
        if grep -q "Contacts list updated: 1 contacts" "$ARM_DIR/gecko.log" 2>/dev/null; then
            BEFORE_SAVED=1
            break
        fi
        sleep 0.5
    done
fi
sleep 1.0
import -window root "$ARM_DIR/contacts-before-restart.png"
[ "$BEFORE_SAVED" -eq 1 ] || { echo "ERROR: Failed to save Alice Baseline before restart" >&2; exit 1; }
echo "[${ARM}] Verified 1 contact saved BEFORE api-daemon restart."

echo "[${ARM}] Stopping api-daemon for ${OUTAGE_SECONDS}s while Contacts remains open..."
OUTAGE_START_MS=$(now_ms)
kill -TERM "$DAEMON_PID" 2>/dev/null || true
wait "$DAEMON_PID" 2>/dev/null || true
DAEMON_PID=""
rm -f /tmp/api-daemon-socket /tmp/apps_service_uds.sock

sleep "$OUTAGE_SECONDS"
kill -0 "$B2G_PID" 2>/dev/null || { echo "ERROR: b2g crashed during api-daemon outage" >&2; exit 1; }

echo "[${ARM}] Restarting api-daemon (phase 2)..."
OUTAGE_END_MS=$(now_ms)
start_api_daemon "$ARM_DIR/api-daemon-phase2.log"

echo "[${ARM}] Waiting up to 25s for Contacts WebSocket reconnect ack..."
RECONNECTED=0
for _ in $(seq 1 50); do
    kill -0 "$B2G_PID" 2>/dev/null || { echo "ERROR: b2g crashed after api-daemon restart" >&2; exit 1; }
    if python3 -c '
import re, sys
cutoff = int(sys.argv[2])
for line in open(sys.argv[1], encoding="utf-8", errors="replace"):
    m = re.match(r"^\[(\d+)\]\s*(.*)$", line)
    if m and int(m.group(1)) >= cutoff and "WSTransport[contacts.localhost:8081] Got ack:" in m.group(2) and "true" in m.group(2):
        sys.exit(0)
sys.exit(1)
' "$ARM_DIR/gecko.log" "$OUTAGE_END_MS"; then
        RECONNECTED=1
        break
    fi
    sleep 0.5
done
echo "[${ARM}] Contacts WebSocket reconnected after restart: ${RECONNECTED}"
if [ "$ARM" = "patched" ]; then
    # Wait for Nutria ContactsManager._handleSessionReconnected() observer + refresh
    for _ in $(seq 1 20); do
        if python3 -c '
import re, sys
cutoff = int(sys.argv[2])
for line in open(sys.argv[1], encoding="utf-8", errors="replace"):
    m = re.match(r"^\[(\d+)\]\s*(.*)$", line)
    if m and int(m.group(1)) >= cutoff and "Contacts list updated:" in m.group(2):
        sys.exit(0)
sys.exit(1)
' "$ARM_DIR/gecko.log" "$OUTAGE_END_MS"; then
            break
        fi
        sleep 0.5
    done
    sleep 1.5
else
    sleep 3.0
fi
import -window root "$ARM_DIR/contacts-after-reconnect.png"

echo "[${ARM}] Testing already-open Contacts WITHOUT reload: adding Bob AfterRestart (555-0101)..."
POST_ADD_START_MS=$(now_ms)
add_contact_via_ui "Bob AfterRestart" "555-0101" "bob@example.invalid" "$ARM_DIR/contacts-add-form-after.png"
if [ "$ARM" = "patched" ]; then
    LIVE_SAVED=0
    for _ in $(seq 1 30); do
        kill -0 "$B2G_PID" 2>/dev/null || { echo "ERROR: b2g crashed after adding Bob AfterRestart" >&2; exit 1; }
        if python3 -c '
import re, sys
cutoff = int(sys.argv[2])
for line in open(sys.argv[1], encoding="utf-8", errors="replace"):
    m = re.match(r"^\[(\d+)\]\s*(.*)$", line)
    if m and int(m.group(1)) >= cutoff and "Contacts list updated: 2 contacts" in m.group(2):
        sys.exit(0)
sys.exit(1)
' "$ARM_DIR/gecko.log" "$POST_ADD_START_MS"; then
            LIVE_SAVED=1
            break
        fi
        sleep 0.5
    done
    sleep 1.5
    import -window root "$ARM_DIR/contacts-after-restart-add-attempt.png"
    cp "$ARM_DIR/contacts-after-restart-add-attempt.png" "$ARM_DIR/contacts-after-restart-live.png"
    echo "[${ARM}] Bob AfterRestart live save observed (count=2, no reload): ${LIVE_SAVED}"
    echo "[${ARM}] Verifying Phase A2 Linux content sandboxing on live homescreen+contacts processes..."
    python3 "$ROOT/scripts/verify-sandbox.py" \
        --b2g-pid "$B2G_PID" \
        --gecko-log "$ARM_DIR/gecko.log" \
        --out "$ARM_DIR/sandbox-check.json" \
        --min-content-procs 2 \
        --require-comm homescreen \
        --require-comm contacts \
        --require-enforced
else
    # Wait 8s on baseline arm to observe stale-handle failure
    sleep 8.0
    import -window root "$ARM_DIR/contacts-after-restart-add-attempt.png"
    echo "[${ARM}] Recording baseline (unsandboxed) /proc sandbox telemetry for A/B comparison..."
    python3 "$ROOT/scripts/verify-sandbox.py" \
        --b2g-pid "$B2G_PID" \
        --gecko-log "$ARM_DIR/gecko.log" \
        --out "$ARM_DIR/sandbox-check.json" \
        --min-content-procs 1
fi

echo "[${ARM}] Reloading Contacts (Ctrl+r) to test fresh ApiDaemon recovery..."
RELOAD_START_MS=$(now_ms)
xdotool windowactivate --sync "$WIN_ID" 2>/dev/null || true
xdotool key --clearmodifiers ctrl+r
for _ in $(seq 1 30); do
    if python3 -c '
import re, sys
cutoff = int(sys.argv[2])
for line in open(sys.argv[1], encoding="utf-8", errors="replace"):
    m = re.match(r"^\[(\d+)\]\s*(.*)$", line)
    if m and int(m.group(1)) >= cutoff and "Contacts list updated:" in m.group(2):
        sys.exit(0)
sys.exit(1)
' "$ARM_DIR/gecko.log" "$RELOAD_START_MS"; then
        break
    fi
    sleep 0.5
done
sleep 1.5
import -window root "$ARM_DIR/contacts-after-reload.png"

python3 -c '
import json, sys
meta = {
    "arm": sys.argv[1],
    "deb_name": sys.argv[2],
    "deb_sha256": sys.argv[3],
    "session_js_sha256": sys.argv[4],
    "session_js_gz_sha256": sys.argv[5],
    "reconnected_flag": sys.argv[6] == "1",
    "timestamps_ms": {
        "outage_start_ms": int(sys.argv[7]),
        "outage_end_ms": int(sys.argv[8]),
        "post_add_start_ms": int(sys.argv[9]),
        "reload_start_ms": int(sys.argv[10]),
    },
}
with open(sys.argv[11], "w", encoding="utf-8") as f:
    json.dump(meta, f, indent=2)
' "$ARM" "$DEB_NAME" "$DEB_SHA" "$SESSION_JS_SHA" "$SESSION_GZ_SHA" \
  "$RECONNECTED" "$OUTAGE_START_MS" "$OUTAGE_END_MS" "$POST_ADD_START_MS" "$RELOAD_START_MS" \
  "$ARM_DIR/meta.json"

echo "[${ARM}] Arm completed cleanly."
DRIVER_EOF

    chmod +x "$run_home/driver.sh"

    local rc=0
    timeout --kill-after=15 "$PER_ARM_TIMEOUT" \
        dbus-run-session -- bash "$run_home/driver.sh" \
            "$arm" "$arm_dir" "$run_home" "$ROOT" "$DISPLAY_NUM" "$WIN_W" "$WIN_H" \
            "$OUTAGE_SECONDS" "$(basename "$deb_path")" "$deb_sha" "$session_js_sha" "$session_gz_sha" \
        || rc=$?

    rm -rf "$run_home"
    if [ "$rc" -ne 0 ]; then
        echo "ERROR: A/B arm '${arm}' failed with exit code ${rc}" >&2
        tail -n 40 "$arm_dir/gecko.log" >&2 || true
        tail -n 40 "$arm_dir/api-daemon-phase2.log" >&2 || true
        return "$rc"
    fi
}

run_arm "baseline" "$BASELINE_DEB"
run_arm "patched" "$PATCHED_DEB"

echo "==== Generating Phase A2 A/B comparison summary & enforcing assertions ===="
python3 "$ROOT/scripts/analyze-ab-reconnect.py" \
    --assert-phase-a2 \
    "$OUT_DIR/baseline" "$OUT_DIR/patched" "$OUT_DIR/ab-summary.json"
diff -u "$OUT_DIR/baseline/session.js" "$OUT_DIR/patched/session.js" > "$OUT_DIR/session.js.diff" || true
cat "$OUT_DIR/session.js.diff"
