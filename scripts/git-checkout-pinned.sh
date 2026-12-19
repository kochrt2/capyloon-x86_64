#!/bin/bash
# Deterministically checkout a Git repository at an exact pinned commit SHA
# and verify HEAD matches the expected commit before returning.
#
# Usage: bash scripts/git-checkout-pinned.sh <repo_url> <dest_dir> <expected_sha> [branch_hint]
set -euo pipefail

if [ "$#" -lt 3 ] || [ "$#" -gt 4 ]; then
    echo "Usage: $0 <repo_url> <dest_dir> <expected_sha> [branch_hint]" >&2
    exit 2
fi

REPO_URL="$1"
DEST_DIR="$2"
EXPECTED_SHA="$3"
BRANCH_HINT="${4:-}"

if [[ ! "$EXPECTED_SHA" =~ ^[0-9a-f]{40}$ ]]; then
    echo "ERROR: expected commit SHA must be 40 lowercase hex chars, got: $EXPECTED_SHA" >&2
    exit 1
fi

if [ -d "$DEST_DIR/.git" ]; then
    ACTUAL_SHA=$(git -C "$DEST_DIR" rev-parse HEAD 2>/dev/null || true)
    if [ "$ACTUAL_SHA" = "$EXPECTED_SHA" ]; then
        echo "Pinned checkout already at $EXPECTED_SHA in $DEST_DIR"
        exit 0
    fi
    echo "Updating existing checkout in $DEST_DIR to $EXPECTED_SHA..."
    git -C "$DEST_DIR" remote set-url origin "$REPO_URL"
else
    rm -rf "$DEST_DIR"
    mkdir -p "$DEST_DIR"
    git -C "$DEST_DIR" init -q
    git -C "$DEST_DIR" remote add origin "$REPO_URL"
fi

# Prefer shallow fetch of the exact commit SHA; fall back to shallow branch fetch, then full fetch.
if ! git -C "$DEST_DIR" fetch --depth 1 --no-tags origin "$EXPECTED_SHA"; then
    echo "Shallow SHA fetch failed for $REPO_URL @ $EXPECTED_SHA; falling back..."
    if [ -n "$BRANCH_HINT" ]; then
        git -C "$DEST_DIR" fetch --depth 1 --no-tags origin "$BRANCH_HINT" || true
        if ! git -C "$DEST_DIR" cat-file -e "${EXPECTED_SHA}^{commit}" 2>/dev/null; then
            git -C "$DEST_DIR" fetch --no-tags origin "$BRANCH_HINT"
        fi
    else
        git -C "$DEST_DIR" fetch --no-tags origin
    fi
fi

git -C "$DEST_DIR" checkout --detach --force "$EXPECTED_SHA"

ACTUAL_SHA=$(git -C "$DEST_DIR" rev-parse HEAD)
if [ "$ACTUAL_SHA" != "$EXPECTED_SHA" ]; then
    echo "ERROR: commit verification failed for $DEST_DIR" >&2
    echo "  expected: $EXPECTED_SHA" >&2
    echo "  actual:   $ACTUAL_SHA" >&2
    exit 1
fi

echo "Verified checkout: $DEST_DIR -> $ACTUAL_SHA"
