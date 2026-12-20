#!/usr/bin/env python3
"""Apply a verified unified diff to a JS module inside Mozilla/B2G omni.ja.

Preserves exact entry ordering, ZIP_STORED layout, and ZipInfo metadata for all
entries while updating the target module atomically and verifying ZIP integrity.
Supports idempotent detection when the entry is already patched (e.g., when
Gecko was freshly built from patched source via scripts/build-gecko.sh).
"""

import argparse
import hashlib
import json
import os
import pathlib
import re
import subprocess
import sys
import tempfile
import zipfile


def sha256_bytes(data: bytes) -> str:
    return hashlib.sha256(data).hexdigest()


def sha256_file(path: pathlib.Path) -> str:
    h = hashlib.sha256()
    with path.open("rb") as f:
        for chunk in iter(lambda: f.read(1024 * 1024), b""):
            h.update(chunk)
    return h.hexdigest()


def extract_patch_target_paths(patch_text: str) -> list[str]:
    paths: list[str] = []
    for line in patch_text.splitlines():
        m = re.match(r"^\+\+\+\s+(?:b/)?([^\t\r\n]+)", line)
        if m:
            p = m.group(1).strip()
            if p != "/dev/null":
                paths.append(p)
    return paths


def apply_patch_via_git(original_bytes: bytes, patch_path: pathlib.Path) -> tuple[bytes, str]:
    """Apply patch cleanly in an isolated temp git dir; returns (new_bytes, status)."""
    patch_text = patch_path.read_text(encoding="utf-8")
    targets = extract_patch_target_paths(patch_text)
    if len(targets) != 1:
        raise RuntimeError(
            f"Expected patch to touch exactly 1 file, found {len(targets)}: {targets}"
        )
    rel_target = targets[0]
    if rel_target.startswith("/") or ".." in pathlib.PurePosixPath(rel_target).parts:
        raise RuntimeError(f"Refusing unsafe patch target path: {rel_target}")

    with tempfile.TemporaryDirectory(prefix="omni-patch-") as tmp:
        tmp_root = pathlib.Path(tmp)
        target_file = tmp_root / rel_target
        target_file.parent.mkdir(parents=True, exist_ok=True)
        target_file.write_bytes(original_bytes)

        subprocess.run(["git", "init", "-q"], cwd=tmp_root, check=True)

        # Check forward apply first
        fwd = subprocess.run(
            ["git", "apply", "--check", str(patch_path.resolve())],
            cwd=tmp_root,
            capture_output=True,
            text=True,
        )
        if fwd.returncode == 0:
            subprocess.run(
                ["git", "apply", str(patch_path.resolve())],
                cwd=tmp_root,
                check=True,
            )
            return target_file.read_bytes(), "patched"

        # Check if already patched (reverse applies cleanly)
        rev = subprocess.run(
            ["git", "apply", "--reverse", "--check", str(patch_path.resolve())],
            cwd=tmp_root,
            capture_output=True,
            text=True,
        )
        if rev.returncode == 0:
            return original_bytes, "already_patched"

        raise RuntimeError(
            f"Patch {patch_path} does not apply cleanly (neither forward nor reverse).\n"
            f"forward stderr: {fwd.stderr.strip()}\n"
            f"reverse stderr: {rev.stderr.strip()}"
        )


def repack_omni_ja(
    omni_path: pathlib.Path,
    entry_name: str,
    new_entry_bytes: bytes,
) -> int:
    """Atomically rewrite omni.ja replacing entry_name while preserving all other entries."""
    tmp_out = omni_path.with_name(f".{omni_path.name}.tmp.{os.getpid()}")
    replaced = False
    entry_count = 0
    try:
        with zipfile.ZipFile(omni_path, "r") as zin, zipfile.ZipFile(
            tmp_out, "w", compression=zipfile.ZIP_STORED
        ) as zout:
            infos = zin.infolist()
            entry_count = len(infos)
            for info in infos:
                new_info = zipfile.ZipInfo(
                    filename=info.filename,
                    date_time=info.date_time,
                )
                new_info.compress_type = info.compress_type
                new_info.comment = info.comment
                new_info.extra = b""
                new_info.create_system = info.create_system
                new_info.create_version = info.create_version
                new_info.extract_version = info.extract_version
                new_info.external_attr = info.external_attr
                new_info.internal_attr = info.internal_attr
                # Clear data descriptor bit (0x08); zipfile computes CRC/size directly.
                new_info.flag_bits = info.flag_bits & ~0x08

                if info.filename == entry_name:
                    data = new_entry_bytes
                    replaced = True
                else:
                    data = zin.read(info.filename)
                zout.writestr(new_info, data, compress_type=info.compress_type)

        if not replaced:
            raise RuntimeError(f"Target entry {entry_name!r} not found in {omni_path}")

        # Verify repacked ZIP integrity before replacing original
        with zipfile.ZipFile(tmp_out, "r") as zverify:
            bad = zverify.testzip()
            if bad is not None:
                raise RuntimeError(f"Repacked omni.ja failed CRC check on entry: {bad}")
            if len(zverify.infolist()) != entry_count:
                raise RuntimeError(
                    f"Entry count mismatch after repack: {len(zverify.infolist())} != {entry_count}"
                )
            verified_bytes = zverify.read(entry_name)
            if verified_bytes != new_entry_bytes:
                raise RuntimeError("Patched entry bytes mismatch after repack")

        os.replace(tmp_out, omni_path)
        return entry_count
    finally:
        if tmp_out.exists():
            tmp_out.unlink()


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--omni", required=True, type=pathlib.Path, help="Path to b2g/omni.ja")
    parser.add_argument("--patch", required=True, type=pathlib.Path, help="Path to unified diff")
    parser.add_argument(
        "--entry",
        default="modules/ContentPermissionPrompt.sys.mjs",
        help="Entry path inside omni.ja",
    )
    parser.add_argument("--expected-patch-sha256", default="", help="Optional expected patch SHA-256")
    parser.add_argument("--expected-after-sha256", default="", help="Optional expected patched entry SHA-256")
    parser.add_argument("--metadata-out", type=pathlib.Path, help="Optional JSON metadata output path")
    parser.add_argument("--check-only", action="store_true", help="Verify entry state without modifying omni.ja")
    args = parser.parse_args()

    if not args.omni.is_file():
        print(f"ERROR: omni.ja not found: {args.omni}", file=sys.stderr)
        return 1
    if not args.patch.is_file():
        print(f"ERROR: patch file not found: {args.patch}", file=sys.stderr)
        return 1

    patch_sha = sha256_file(args.patch)
    if args.expected_patch_sha256 and patch_sha != args.expected_patch_sha256:
        print(
            f"ERROR: patch SHA-256 mismatch for {args.patch}\n"
            f"  expected: {args.expected_patch_sha256}\n"
            f"  actual:   {patch_sha}",
            file=sys.stderr,
        )
        return 1

    omni_before_sha = sha256_file(args.omni)
    with zipfile.ZipFile(args.omni, "r") as zin:
        if args.entry not in zin.namelist():
            print(f"ERROR: entry {args.entry!r} not found in {args.omni}", file=sys.stderr)
            return 1
        entry_before = zin.read(args.entry)
        entry_count = len(zin.infolist())

    entry_before_sha = sha256_bytes(entry_before)
    entry_after, status = apply_patch_via_git(entry_before, args.patch)
    entry_after_sha = sha256_bytes(entry_after)

    if args.expected_after_sha256 and entry_after_sha != args.expected_after_sha256:
        print(
            f"ERROR: patched {args.entry} SHA-256 mismatch\n"
            f"  expected: {args.expected_after_sha256}\n"
            f"  actual:   {entry_after_sha}",
            file=sys.stderr,
        )
        return 1

    if args.check_only:
        omni_after_sha = omni_before_sha
    elif status == "patched":
        entry_count = repack_omni_ja(args.omni, args.entry, entry_after)
        omni_after_sha = sha256_file(args.omni)
    else:
        omni_after_sha = omni_before_sha

    meta = {
        "status": status,
        "check_only": args.check_only,
        "omni_path": str(args.omni),
        "entry": args.entry,
        "entry_count": entry_count,
        "patch_path": str(args.patch),
        "patch_sha256": patch_sha,
        "entry_before_sha256": entry_before_sha,
        "entry_after_sha256": entry_after_sha,
        "omni_before_sha256": omni_before_sha,
        "omni_after_sha256": omni_after_sha,
    }
    if args.metadata_out:
        args.metadata_out.parent.mkdir(parents=True, exist_ok=True)
        args.metadata_out.write_text(json.dumps(meta, indent=2) + "\n", encoding="utf-8")
    print(json.dumps(meta, indent=2))
    return 0


if __name__ == "__main__":
    sys.exit(main())
