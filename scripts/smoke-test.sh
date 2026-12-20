#!/bin/bash
# Stage 4: Bounded Linux CI smoke test for the packaged Capyloon desktop .deb.
#
# Runs 3 independent clean launches with fresh disposable profiles under
# Xvfb + D-Bus + software rendering:
#   1. Unpacks and verifies the .deb payload and shared libraries (no postinst systemd autostart).
#   2. Starts api-daemon + ipfsd and verifies HTTP + vhost + appscmd UDS responses.
#   3. Installs the synthetic CSP-compliant test app via appscmd.
#   4. Boots b2g in mobile portrait form factor (480x854) and captures shell.png (non-blank).
#   5. Opens the test app from the shell, captures before-click.png, verifies deterministic
#      BLUE marker (+ content log marker).
#   6. Sends a real X11 click via xdotool, captures after-click.png, verifies deterministic
#      GREEN marker + image delta (+ content log marker).
#   7. Fails on blank screen, marker mismatch, process crash, or bounded timeout.
set -euo pipefail

ROOT="${GITHUB_WORKSPACE:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"
# shellcheck source=../pins.env
source "$ROOT/pins.env"
DEB_DIR="${DEB_DIR:-$ROOT/work/deb-artifact}"
OUT_DIR="${SMOKE_OUT_DIR:-$ROOT/output/smoke-test}"
LAUNCH_COUNT="${LAUNCH_COUNT:-3}"
PER_RUN_TIMEOUT="${PER_RUN_TIMEOUT:-180}"
DISPLAY_NUM="${SMOKE_DISPLAY_NUM:-99}"
WIN_W=480
WIN_H=854

mkdir -p "$OUT_DIR"

echo "==== locate and verify packaged .deb ===="
DEB_PATH=$(find "$DEB_DIR" -maxdepth 3 -type f -name "capyloon-desktop_*.deb" | head -1 || true)
[ -n "$DEB_PATH" ] || { echo "ERROR: capyloon-desktop_*.deb not found under $DEB_DIR" >&2; exit 1; }
echo "Found package: $DEB_PATH"

SHA_MANIFEST=$(find "$DEB_DIR" -maxdepth 3 -type f -name "deb-sha256.txt" | head -1 || true)
if [ -n "$SHA_MANIFEST" ]; then
    EXPECTED_SHA=$(awk '{print $1; exit}' "$SHA_MANIFEST")
    ACTUAL_SHA=$(sha256sum "$DEB_PATH" | awk '{print $1}')
    [ "$ACTUAL_SHA" = "$EXPECTED_SHA" ] || {
        echo "ERROR: .deb SHA-256 mismatch (expected=$EXPECTED_SHA actual=$ACTUAL_SHA)" >&2
        exit 1
    }
    echo "Verified .deb SHA-256: $ACTUAL_SHA"
fi

dpkg-deb --info "$DEB_PATH" | tee "$OUT_DIR/deb-info.txt"
dpkg-deb --contents "$DEB_PATH" > "$OUT_DIR/deb-contents.txt"

echo "==== install headless runtime & Xvfb test prerequisites ===="
sudo apt-get update -qq
sudo apt-get install -y -qq \
    libgtk-3-0 libasound2 libdbus-glib-1-2 libxt6 libpulse0 \
    libegl1 libgl1-mesa-dri libglx-mesa0 libgles2 \
    xvfb openbox dbus-x11 x11-utils xdotool imagemagick \
    python3 python3-pil curl fonts-dejavu-core fonts-liberation

echo "==== unpack .deb payload to /opt/capyloon (without systemd postinst autostart) ===="
sudo dpkg-deb -x "$DEB_PATH" /

for req in \
    /opt/capyloon/start.sh \
    /opt/capyloon/b2g/b2g \
    /opt/capyloon/b2g/libmozsandbox.so \
    /opt/capyloon/api-daemon/api-daemon \
    /opt/capyloon/api-daemon/appscmd \
    /opt/capyloon/b2ghald/b2ghald \
    /opt/capyloon/ipfsd/ipfsd \
    /opt/capyloon/webapps/system/application.zip \
    /opt/capyloon/webapps/homescreen/application.zip ; do
    [ -e "$req" ] || { echo "ERROR: missing unpacked file $req" >&2; exit 1; }
done

echo "==== verify desktop patch is present in /opt/capyloon/start.sh ===="
grep -q "MOZ_ENABLE_WAYLAND=1" /opt/capyloon/start.sh || {
    echo "ERROR: desktop integration patch missing from /opt/capyloon/start.sh" >&2
    exit 1
}

echo "==== verify Phase A1 patched b2g/omni.ja inside unpacked .deb ===="
SMOKE_OMNI_STATUS=$(python3 "$ROOT/scripts/patch-omni-ja.py" \
    --omni /opt/capyloon/b2g/omni.ja \
    --patch "$ROOT/$GECKO_PATCH_12" \
    --expected-patch-sha256 "$GECKO_PATCH_12_SHA256" \
    --expected-after-sha256 "$GECKO_CONTENT_PERMISSION_PATCHED_SHA256" \
    --metadata-out "$OUT_DIR/omni-ja-check.json" \
    --check-only | python3 -c 'import json, sys; print(json.load(sys.stdin)["status"])')
[ "$SMOKE_OMNI_STATUS" = "already_patched" ] || {
    echo "ERROR: unpacked /opt/capyloon/b2g/omni.ja is not patched (status=$SMOKE_OMNI_STATUS)" >&2
    exit 1
}
echo "Verified patched /opt/capyloon/b2g/omni.ja ($GECKO_CONTENT_PERMISSION_PATCHED_SHA256)"

echo "==== verify shared library dependencies ===="
MISSING_B2G=$(LD_LIBRARY_PATH=/opt/capyloon/b2g ldd /opt/capyloon/b2g/b2g | grep "not found" || true)
MISSING_DAEMON=$(ldd /opt/capyloon/api-daemon/api-daemon | grep "not found" || true)
if [ -n "$MISSING_B2G" ] || [ -n "$MISSING_DAEMON" ]; then
    echo "ERROR: missing shared libraries:" >&2
    echo "$MISSING_B2G" >&2
    echo "$MISSING_DAEMON" >&2
    exit 1
fi
echo "All shared libraries resolved."

run_single_launch() {
    local run_idx="$1"
    local run_dir="$OUT_DIR/run-${run_idx}"
    local run_home
    run_home=$(mktemp -d "/tmp/capyloon-smoke-run${run_idx}.XXXXXX")
    mkdir -p "$run_dir" "$run_home/.capyloon/profile" "$run_home/.capyloon/api-daemon" \
        "$run_home/.capyloon/ipfsd" "$run_home/.config/openbox" "$run_home/run"
    chmod 700 "$run_home/run"

    echo "============================================================"
    echo "==== Smoke Launch ${run_idx}/${LAUNCH_COUNT} (HOME=${run_home}) ===="
    echo "============================================================"

    # Clean stale sockets from any prior run
    rm -f /tmp/api-daemon-socket /tmp/apps_service_uds.sock /tmp/ipfsd.http \
        /tmp/b2gkiller_hints /tmp/prochints.dat /tmp/sideloaded_application.zip

    # Prepare disposable openbox config: borderless, full-bleed 480x854 at (0,0)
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

    # Prepare disposable api-daemon & ipfsd configs
    sed -e "s#__HOME__#${run_home}#g" /opt/capyloon/api-daemon/config.toml \
        > "$run_home/.capyloon/api-daemon-config.toml"
    sed -e "s#__HOME__#${run_home}#g" /opt/capyloon/ipfsd/config.toml \
        > "$run_home/.capyloon/ipfsd-config.toml"

    # Prepare disposable default-settings.json with ftu.done=true so shell boots straight to homescreen
    python3 -c '
import json, sys
with open("/opt/capyloon/api-daemon/default-settings.json", "r", encoding="utf-8") as f:
    raw = f.read()
# Handle trailing comma in upstream default-settings.json cleanly
import re
cleaned = re.sub(r",\s*([}\]])", r"\1", raw)
data = json.loads(cleaned)
data["ftu.done"] = True
with open(sys.argv[1], "w", encoding="utf-8") as out:
    json.dump(data, out, indent=2)
' "$run_home/.capyloon/default-settings.json"

    # Prepare disposable Gecko profile with software WebRender + stdout console logging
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

    # Inner driver script executed inside dbus-run-session with hard timeout
    cat > "$run_home/driver.sh" <<'DRIVER_EOF'
#!/bin/bash
set -euo pipefail

RUN_IDX="$1"
RUN_DIR="$2"
RUN_HOME="$3"
ROOT="$4"
DISPLAY_NUM="$5"
WIN_W="$6"
WIN_H="$7"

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

cleanup_run() {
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
trap cleanup_run EXIT INT TERM

check_alive() {
    if [ -n "$DAEMON_PID" ] && ! kill -0 "$DAEMON_PID" 2>/dev/null; then
        echo "ERROR: api-daemon crashed during run ${RUN_IDX}" >&2
        return 1
    fi
    if [ -n "$B2G_PID" ] && ! kill -0 "$B2G_PID" 2>/dev/null; then
        echo "ERROR: b2g crashed during run ${RUN_IDX}" >&2
        return 1
    fi
    return 0
}

echo "[run-${RUN_IDX}] Starting Xvfb ${DISPLAY} (${WIN_W}x${WIN_H}x24)..."
Xvfb "${DISPLAY}" -screen 0 "${WIN_W}x${WIN_H}x24" -nolisten tcp -ac \
    >"$RUN_DIR/xvfb.log" 2>&1 &
XVFB_PID=$!

for _ in $(seq 1 30); do
    if xdpyinfo -display "$DISPLAY" >/dev/null 2>&1; then
        break
    fi
    sleep 0.2
done
xdpyinfo -display "$DISPLAY" >/dev/null 2>&1 || { echo "ERROR: Xvfb failed to start" >&2; exit 1; }

echo "[run-${RUN_IDX}] Starting borderless openbox..."
openbox --config-file "$RUN_HOME/.config/openbox/rc.xml" >"$RUN_DIR/openbox.log" 2>&1 &
WM_PID=$!
sleep 0.5

echo "[run-${RUN_IDX}] Starting api-daemon and ipfsd..."
export DEFAULT_SETTINGS="$RUN_HOME/.capyloon/default-settings.json"
(
    cd "$RUN_HOME/.capyloon/api-daemon"
    exec /opt/capyloon/api-daemon/api-daemon "$RUN_HOME/.capyloon/api-daemon-config.toml"
) >"$RUN_DIR/api-daemon.log" 2>&1 &
DAEMON_PID=$!

/opt/capyloon/ipfsd/ipfsd --cfg "$RUN_HOME/.capyloon/ipfsd-config.toml" \
    >"$RUN_DIR/ipfsd.log" 2>&1 &
IPFSD_PID=$!

DAEMON_READY=0
for _ in $(seq 1 60); do
    check_alive
    if [ -S /tmp/api-daemon-socket ] && [ -S /tmp/apps_service_uds.sock ] && \
       curl --compressed -fsS --max-time 2 http://127.0.0.1:8081/api/v1/shared/core.js >/dev/null 2>&1; then
        DAEMON_READY=1
        break
    fi
    sleep 0.5
done
[ "$DAEMON_READY" -eq 1 ] || { echo "ERROR: api-daemon did not become ready within 30s" >&2; exit 1; }

echo "[run-${RUN_IDX}] Verifying api-daemon HTTP and vhost responses..."
curl --compressed -fsS --max-time 5 --resolve homescreen.localhost:8081:127.0.0.1 \
    http://homescreen.localhost:8081/index.html >/dev/null

echo "[run-${RUN_IDX}] Launching b2g (${WIN_W}x${WIN_H}, fresh disposable profile)..."
/opt/capyloon/b2g/b2g --type=desktop "--size=${WIN_W}x${WIN_H}" \
    -profile "$RUN_HOME/.capyloon/profile/" >"$RUN_DIR/gecko.log" 2>&1 &
B2G_PID=$!

SHELL_READY=0
WIN_ID=""
for i in $(seq 1 120); do
    check_alive
    if [ -z "$WIN_ID" ]; then
        WIN_ID=$(xdotool search --onlyvisible --pid "$B2G_PID" 2>/dev/null | head -1 || true)
        if [ -z "$WIN_ID" ]; then
            WIN_ID=$(xdotool search --onlyvisible --name "Capyloon" 2>/dev/null | head -1 || true)
        fi
    fi
    if [ -n "$WIN_ID" ] && grep -q "hideLogo transitionend" "$RUN_DIR/gecko.log" 2>/dev/null; then
        if grep -q "XAC: Homescreen received ready!" "$RUN_DIR/gecko.log" 2>/dev/null || [ "$i" -ge 40 ]; then
            SHELL_READY=1
            break
        fi
    fi
    sleep 0.5
done

if [ "$SHELL_READY" -ne 1 ]; then
    echo "ERROR: shell did not reach ready state within 60s (WIN_ID=${WIN_ID})" >&2
    import -window root "$RUN_DIR/shell-timeout.png" || true
    exit 1
fi

sleep 2
check_alive
echo "[run-${RUN_IDX}] Capturing shell frame (WIN_ID=${WIN_ID})..."
import -window root "$RUN_DIR/shell.png"
SHELL_METRICS=$(python3 "$ROOT/scripts/verify-frames.py" check-shell "$RUN_DIR/shell.png")
echo "[run-${RUN_IDX}] Shell frame verified: ${SHELL_METRICS}"

echo "[run-${RUN_IDX}] Waiting for api-daemon AppsService Running state via appscmd..."
APPS_READY=0
for _ in $(seq 1 40); do
    check_alive
    if /opt/capyloon/api-daemon/appscmd --socket /tmp/apps_service_uds.sock --json list \
        > "$RUN_DIR/appscmd-initial.json" 2>/dev/null && [ -s "$RUN_DIR/appscmd-initial.json" ]; then
        APPS_READY=1
        break
    fi
    sleep 0.5
done
[ "$APPS_READY" -eq 1 ] || { echo "ERROR: appscmd list failed (AppsService did not reach Running)" >&2; exit 1; }

python3 -c '
import json, sys
apps = json.load(open(sys.argv[1]))
names = {a["name"] for a in apps}
assert {"system", "homescreen"} <= names, f"Missing core apps: {names}"
print(f"appscmd initial list OK ({len(apps)} apps)")
' "$RUN_DIR/appscmd-initial.json"

echo "[run-${RUN_IDX}] Installing synthetic smoke test app via appscmd..."
/opt/capyloon/api-daemon/appscmd --socket /tmp/apps_service_uds.sock install "$ROOT/tests/smoke-app" \
    >"$RUN_DIR/appscmd-install.log" 2>&1
/opt/capyloon/api-daemon/appscmd --socket /tmp/apps_service_uds.sock --json list \
    > "$RUN_DIR/appscmd-after-install.json"

SMOKE_APP_URL=$(python3 -c '
import json, sys, urllib.parse
apps = json.load(open(sys.argv[1]))
match = [a for a in apps if a.get("name") == "smoketest"]
names = [a.get("name") for a in apps]
assert match, f"smoketest not found in {names}"
manifest_url = match[0]["manifest_url"]
u = urllib.parse.urlparse(manifest_url)
print(f"{u.scheme}://{u.netloc}/index.html")
' "$RUN_DIR/appscmd-after-install.json")
SMOKE_HOST=$(python3 -c 'import sys, urllib.parse; print(urllib.parse.urlparse(sys.argv[1]).hostname)' "$SMOKE_APP_URL")
echo "[run-${RUN_IDX}] Resolved smoke test app URL: ${SMOKE_APP_URL}"

curl --compressed -fsS --max-time 5 --resolve "${SMOKE_HOST}:8081:127.0.0.1" "$SMOKE_APP_URL" \
    | grep -q "SMOKE READY" || { echo "ERROR: smoke-app HTTP verification failed" >&2; exit 1; }

open_via_ctrl_t() {
    xdotool windowactivate --sync "$WIN_ID" 2>/dev/null || true
    xdotool mousemove 240 120 click 1
    sleep 0.5
    xdotool key --clearmodifiers ctrl+t
    sleep 1.0
    xdotool type --clearmodifiers --delay 25 "$SMOKE_APP_URL"
    sleep 0.5
    xdotool key --clearmodifiers Return
}

open_via_search_bar_click() {
    xdotool windowactivate --sync "$WIN_ID" 2>/dev/null || true
    xdotool mousemove 240 790 click 1
    sleep 1.0
    xdotool key --clearmodifiers ctrl+a BackSpace
    xdotool type --clearmodifiers --delay 25 "$SMOKE_APP_URL"
    sleep 0.5
    xdotool key --clearmodifiers Return
}

wait_for_before_state() {
    local max_iters="$1"
    for tick in $(seq 1 "$max_iters"); do
        check_alive
        if grep -q "SMOKE_MARKER:BEFORE_CLICK" "$RUN_DIR/gecko.log" 2>/dev/null; then
            return 0
        fi
        if [ "$((tick % 4))" -eq 0 ]; then
            import -window root "$RUN_DIR/probe-before.png" 2>/dev/null || true
            if [ -f "$RUN_DIR/probe-before.png" ] && \
               python3 "$ROOT/scripts/verify-frames.py" check-before "$RUN_DIR/probe-before.png" >/dev/null 2>&1; then
                return 0
            fi
        fi
        sleep 0.5
    done
    return 1
}

echo "[run-${RUN_IDX}] Opening test app from shell via Ctrl+t..."
open_via_ctrl_t
if ! wait_for_before_state 30; then
    echo "[run-${RUN_IDX}] Ctrl+t attempt did not reach app yet; saving debug frame and retrying via search bar click..."
    import -window root "$RUN_DIR/open-attempt1.png" || true
    open_via_search_bar_click
    if ! wait_for_before_state 30; then
        echo "ERROR: test app did not open within timeout" >&2
        import -window root "$RUN_DIR/before-timeout.png" || true
        exit 1
    fi
fi

sleep 1.5
check_alive
import -window root "$RUN_DIR/before-click.png"
BEFORE_METRICS=$(python3 "$ROOT/scripts/verify-frames.py" check-before "$RUN_DIR/before-click.png")
BEFORE_LOG_SEEN=$(grep -q "SMOKE_MARKER:BEFORE_CLICK" "$RUN_DIR/gecko.log" && echo "true" || echo "false")
echo "[run-${RUN_IDX}] Before-click frame verified (log_marker=${BEFORE_LOG_SEEN}): ${BEFORE_METRICS}"

echo "[run-${RUN_IDX}] Clicking test app button at (240, 427)..."
xdotool mousemove 240 427 click 1

AFTER_READY=0
for tick in $(seq 1 30); do
    check_alive
    if grep -q "SMOKE_MARKER:AFTER_CLICK" "$RUN_DIR/gecko.log" 2>/dev/null; then
        AFTER_READY=1
        break
    fi
    if [ "$((tick % 3))" -eq 0 ]; then
        import -window root "$RUN_DIR/probe-after.png" 2>/dev/null || true
        if [ -f "$RUN_DIR/probe-after.png" ] && \
           python3 "$ROOT/scripts/verify-frames.py" check-after "$RUN_DIR/before-click.png" "$RUN_DIR/probe-after.png" >/dev/null 2>&1; then
            AFTER_READY=1
            break
        fi
    fi
    sleep 0.5
done

if [ "$AFTER_READY" -ne 1 ]; then
    echo "ERROR: post-click UI marker not observed within timeout" >&2
    import -window root "$RUN_DIR/after-timeout.png" || true
    exit 1
fi

sleep 1.5
check_alive
import -window root "$RUN_DIR/after-click.png"
AFTER_METRICS=$(python3 "$ROOT/scripts/verify-frames.py" check-after "$RUN_DIR/before-click.png" "$RUN_DIR/after-click.png")
AFTER_LOG_SEEN=$(grep -q "SMOKE_MARKER:AFTER_CLICK" "$RUN_DIR/gecko.log" && echo "true" || echo "false")
echo "[run-${RUN_IDX}] After-click frame verified (log_marker=${AFTER_LOG_SEEN}): ${AFTER_METRICS}"

rm -f "$RUN_DIR/probe-before.png" "$RUN_DIR/probe-after.png"

echo "[run-${RUN_IDX}] Verifying Phase A2 Linux content sandboxing (Seccomp: 2, NoNewPrivs: 1)..."
python3 "$ROOT/scripts/verify-sandbox.py" \
    --b2g-pid "$B2G_PID" \
    --gecko-log "$RUN_DIR/gecko.log" \
    --out "$RUN_DIR/sandbox-check.json" \
    --min-content-procs 2 \
    --require-comm homescreen \
    --require-comm smoketest \
    --require-enforced

if grep -iE "ContentPermissionPrompt.*(Error|Exception|SyntaxError|ReferenceError|TypeError)" "$RUN_DIR/gecko.log" >/dev/null 2>&1; then
    echo "ERROR: ContentPermissionPrompt JS/load error detected in gecko.log" >&2
    grep -iE "ContentPermissionPrompt" "$RUN_DIR/gecko.log" >&2 || true
    exit 1
fi

python3 -c '
import json, sys
sandbox = json.load(open(sys.argv[9]))
out = {
    "run": int(sys.argv[1]),
    "status": "passed",
    "smoke_app_url": sys.argv[2],
    "before_log_marker": sys.argv[3] == "true",
    "after_log_marker": sys.argv[4] == "true",
    "shell": json.loads(sys.argv[5]),
    "before_click": json.loads(sys.argv[6]),
    "after_click": json.loads(sys.argv[7]),
    "sandbox": sandbox["summary"],
}
with open(sys.argv[8], "w", encoding="utf-8") as f:
    json.dump(out, f, indent=2)
' "$RUN_IDX" "$SMOKE_APP_URL" "$BEFORE_LOG_SEEN" "$AFTER_LOG_SEEN" \
  "$SHELL_METRICS" "$BEFORE_METRICS" "$AFTER_METRICS" "$RUN_DIR/result.json" \
  "$RUN_DIR/sandbox-check.json"

echo "[run-${RUN_IDX}] PASSED cleanly!"
DRIVER_EOF

    chmod +x "$run_home/driver.sh"

    local rc=0
    timeout --kill-after=15 "$PER_RUN_TIMEOUT" \
        dbus-run-session -- bash "$run_home/driver.sh" \
            "$run_idx" "$run_dir" "$run_home" "$ROOT" "$DISPLAY_NUM" "$WIN_W" "$WIN_H" \
        || rc=$?

    rm -rf "$run_home"
    if [ "$rc" -ne 0 ]; then
        echo "ERROR: Smoke launch ${run_idx} failed with exit code ${rc}" >&2
        echo "--- tail gecko.log ---" >&2
        tail -n 40 "$run_dir/gecko.log" >&2 || true
        echo "--- tail api-daemon.log ---" >&2
        tail -n 40 "$run_dir/api-daemon.log" >&2 || true
        return "$rc"
    fi
    return 0
}

PASSED=0
for i in $(seq 1 "$LAUNCH_COUNT"); do
    run_single_launch "$i"
    PASSED=$((PASSED + 1))
done

python3 -c '
import glob, json, sys
out_dir = sys.argv[1]
results = [json.load(open(p)) for p in sorted(glob.glob(f"{out_dir}/run-*/result.json"))]
summary = {
    "status": "passed" if len(results) == int(sys.argv[2]) else "failed",
    "launches_expected": int(sys.argv[2]),
    "launches_passed": len(results),
    "runs": results,
}
with open(f"{out_dir}/summary.json", "w", encoding="utf-8") as f:
    json.dump(summary, f, indent=2)
print(json.dumps(summary, indent=2))
' "$OUT_DIR" "$LAUNCH_COUNT"

echo "==== All ${PASSED}/${LAUNCH_COUNT} clean Xvfb launches PASSED ===="
