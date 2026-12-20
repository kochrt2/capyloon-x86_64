#!/bin/bash
# Stage 1: Build pinned Gecko (b2g) for x86_64 Linux from capyloon/gecko-b2g source.
# Produces: output/b2g-123.0.en-US.linux-x86_64.tar.bz2
set -euo pipefail

ROOT="${GITHUB_WORKSPACE:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"
# shellcheck source=../pins.env
source "$ROOT/pins.env"

mkdir -p "$ROOT/output"
cd "$ROOT"

echo "==== disk before build ===="
df -h / || true

echo "==== checkout pinned gecko-b2g ($GECKO_COMMIT) ===="
bash "$ROOT/scripts/git-checkout-pinned.sh" "$GECKO_REPO" "$ROOT/gecko" "$GECKO_COMMIT" "$GECKO_BRANCH"
cd "$ROOT/gecko"

ACTUAL_GECKO=$(git rev-parse HEAD)
[ "$ACTUAL_GECKO" = "$GECKO_COMMIT" ] || {
    echo "ERROR: gecko HEAD mismatch ($ACTUAL_GECKO != $GECKO_COMMIT)" >&2
    exit 1
}

echo "==== verify & apply Phase A1 Gecko patch (12-gecko-content-permission-session.patch) ===="
GECKO_PATCH_PATH="$ROOT/$GECKO_PATCH_12"
[ -f "$GECKO_PATCH_PATH" ] || { echo "ERROR: missing Gecko patch $GECKO_PATCH_PATH" >&2; exit 1; }
ACTUAL_GECKO_PATCH_SHA=$(sha256sum "$GECKO_PATCH_PATH" | awk '{print $1}')
if [ "$ACTUAL_GECKO_PATCH_SHA" != "$GECKO_PATCH_12_SHA256" ]; then
    echo "ERROR: Gecko patch SHA-256 mismatch (expected=$GECKO_PATCH_12_SHA256 actual=$ACTUAL_GECKO_PATCH_SHA)" >&2
    exit 1
fi
git apply --check "$GECKO_PATCH_PATH" || {
    echo "ERROR: $GECKO_PATCH_12 does not apply cleanly to gecko-b2g @ $GECKO_COMMIT" >&2
    exit 1
}
git apply "$GECKO_PATCH_PATH"
CPP_SHA=$(sha256sum b2g/components/ContentPermissionPrompt.sys.mjs | awk '{print $1}')
if [ "$CPP_SHA" != "$GECKO_CONTENT_PERMISSION_PATCHED_SHA256" ]; then
    echo "ERROR: patched ContentPermissionPrompt.sys.mjs SHA-256 mismatch (expected=$GECKO_CONTENT_PERMISSION_PATCHED_SHA256 actual=$CPP_SHA)" >&2
    exit 1
fi
{
    printf 'gecko-b2g %s\n' "$ACTUAL_GECKO"
    printf 'patch %s %s\n' "$GECKO_PATCH_12" "$ACTUAL_GECKO_PATCH_SHA"
    printf 'ContentPermissionPrompt.sys.mjs %s\n' "$CPP_SHA"
} > "$ROOT/output/gecko-patches.txt"
cat "$ROOT/output/gecko-patches.txt"

echo "==== install system build prerequisites ===="
sudo apt-get update -qq
sudo apt-get install -y -qq \
    build-essential curl git python3 python3-pip python3-dev \
    libgtk-3-dev libdbus-glib-1-dev libxt-dev libasound2-dev libpulse-dev \
    unzip xz-utils bzip2 uuid-dev m4 file wget clang lld llvm \
    libx11-dev libx11-xcb-dev libxcb1-dev libxcb-shm0-dev libxext-dev \
    libxrandr-dev libxcomposite-dev libxcursor-dev libxdamage-dev \
    libxfixes-dev libxi-dev libdrm-dev libegl1-mesa-dev libgles2-mesa-dev \
    libwayland-dev libwayland-egl-backend-dev yasm nasm

echo "==== toolchains (pinned, manual — bypasses broken b2g bootstrap) ===="
# gecko-b2g's 'mach bootstrap' has a bug in its b2g application branch
# (ensure_android() missing os_arch), so we set up pinned toolchains manually.
rustup toolchain install "$RUST_GECKO" --profile minimal 2>&1 | tail -1
export RUSTUP_TOOLCHAIN="$RUST_GECKO"
rustc --version

# cbindgen MUST be pinned at v0.26.0 (703b53c06f9fe2dbc0193d67626558cfa84a0f62):
# gecko 123's cbindgen.toml contains duplicate keys which cbindgen >= 0.28 rejects.
CBINDGEN_ROOT="$HOME/.cbindgen-026"
if [ ! -x "$CBINDGEN_ROOT/bin/cbindgen" ]; then
    bash "$ROOT/scripts/git-checkout-pinned.sh" "$CBINDGEN_REPO" /tmp/cbindgen-src "$CBINDGEN_COMMIT"
    (cd /tmp/cbindgen-src && cargo "+${RUST_GECKO}" install --path . --root "$CBINDGEN_ROOT" --locked 2>&1 | tail -2)
fi
export PATH="$CBINDGEN_ROOT/bin:$PATH"
hash -r
echo "using cbindgen: $(command -v cbindgen) -> $(cbindgen --version)"

echo "==== write CI mozconfig (based on upstream mozconfig-b2g-optdesktop) ===="
cat > mozconfig-ci <<'EOF'
. $topsrcdir/mozconfig-capyloon-env

ac_add_options --enable-application=b2g
ac_add_options --with-app-basename=b2g

ac_add_options --disable-profiling
ac_add_options --enable-forkserver
ac_add_options --disable-tests
ac_add_options --disable-updater

# Disable telemetry
ac_add_options MOZ_TELEMETRY_REPORTING=

# Pretend to be an official build to be in a release configuration.
export MOZILLA_OFFICIAL=1

# Phase A2: Re-enable Gecko content sandboxing on Linux desktop.
ac_add_options --enable-sandbox

mk_add_options AUTOCLOBBER=1

# Set the api-daemon port
ac_add_options --with-api-daemon-port=8081

# Disable WASM libraries sandboxing (upstream does the same).
ac_add_options --without-wasm-sandboxed-libraries

export MOZ_REQUIRE_SIGNING=

# ---- CI specific tuning ----
# Skip LTO: halves build time and memory pressure on 4-core runners.
export MOZ_DISABLE_LTO=1
# Skip debug symbols: saves several GB of objdir/disk.
ac_add_options --disable-debug-symbols
# Explicit release optimization.
ac_add_options --enable-optimize
# Linker
ac_add_options --enable-linker=lld
EOF

export MOZCONFIG="$PWD/mozconfig-ci"
export MACH_USE_SYSTEM_PYTHON=1

echo "==== build ===="
./mach build

echo "==== package ===="
./mach package

echo "==== collect artifact ===="
TARBALL=$(ls -1 obj-*/dist/b2g-*.en-US.linux-x86_64.tar.bz2 2>/dev/null | head -1 || true)
if [ -z "$TARBALL" ]; then
    TARBALL=$(find obj-*/dist -maxdepth 1 -name "b2g*.tar.bz2" | head -1)
fi
if [ -z "$TARBALL" ]; then
    echo "ERROR: no b2g package tarball found in dist/"
    ls obj-*/dist/ || true
    exit 1
fi
cp -v "$TARBALL" "$ROOT/output/b2g-123.0.en-US.linux-x86_64.tar.bz2"
echo "==== verify libmozsandbox.so is packaged in Gecko tarball (Phase A2) ===="
tar -tjf "$ROOT/output/b2g-123.0.en-US.linux-x86_64.tar.bz2" | grep -E '^b2g/libmozsandbox\.so$' || {
    echo "ERROR: b2g/libmozsandbox.so missing from packaged Gecko tarball (--enable-sandbox failed to package)" >&2
    exit 1
}
printf 'libmozsandbox.so present\n' >> "$ROOT/output/gecko-patches.txt"
ls -la "$ROOT/output"

echo "==== disk after build ===="
df -h / || true
