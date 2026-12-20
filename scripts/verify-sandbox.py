#!/usr/bin/env python3
"""Runtime Linux content-sandbox verification for Capyloon Desktop (Phase A2).

Inspects /proc/<pid>/status (Seccomp, NoNewPrivs, CapEff, Uid, Gid), cmdline,
comm, and sandbox-relevant environment flags for the b2g parent process and all
descendant processes, plus checks gecko.log for seccomp/SIGSYS violations.
"""

import argparse
import json
import os
import pathlib
import re
import sys


def read_text(path: pathlib.Path) -> str:
    try:
        return path.read_text(encoding="utf-8", errors="replace")
    except OSError:
        return ""


def parse_status(path: pathlib.Path) -> dict[str, str]:
    out: dict[str, str] = {}
    for line in read_text(path).splitlines():
        if ":" in line:
            k, v = line.split(":", 1)
            out[k.strip()] = v.strip()
    return out


def read_cmdline(path: pathlib.Path) -> list[str]:
    try:
        raw = path.read_bytes()
    except OSError:
        return []
    return [part.decode("utf-8", errors="replace") for part in raw.split(b"\x00") if part]


def read_sandbox_env_flags(path: pathlib.Path) -> dict[str, object]:
    """Extract only boolean/non-secret sandbox flags from /proc/<pid>/environ."""
    try:
        raw = path.read_bytes()
    except OSError:
        return {"readable": False}
    env_map: dict[str, str] = {}
    for item in raw.split(b"\x00"):
        if b"=" in item:
            k, v = item.split(b"=", 1)
            key = k.decode("utf-8", errors="replace")
            if key in (
                "MOZ_DISABLE_CONTENT_SANDBOX",
                "MOZ_SANDBOXED",
                "MOZ_SANDBOX_ALLOW_SYSV",
                "LD_PRELOAD",
            ):
                env_map[key] = v.decode("utf-8", errors="replace")
    return {
        "readable": True,
        "MOZ_DISABLE_CONTENT_SANDBOX_set": "MOZ_DISABLE_CONTENT_SANDBOX" in env_map,
        "MOZ_SANDBOXED": env_map.get("MOZ_SANDBOXED"),
        "MOZ_SANDBOX_ALLOW_SYSV": env_map.get("MOZ_SANDBOX_ALLOW_SYSV"),
        "ld_preload_has_mozsandbox": "libmozsandbox" in env_map.get("LD_PRELOAD", ""),
    }


def collect_process_tree(root_pid: int) -> list[dict]:
    proc_root = pathlib.Path("/proc")
    by_pid: dict[int, dict] = {}
    children_map: dict[int, list[int]] = {}

    for entry in proc_root.iterdir():
        if not entry.name.isdigit():
            continue
        pid = int(entry.name)
        status = parse_status(entry / "status")
        if not status:
            continue
        try:
            ppid = int(status.get("PPid", "0"))
        except ValueError:
            ppid = 0
        by_pid[pid] = {
            "pid": pid,
            "ppid": ppid,
            "name": status.get("Name", ""),
            "comm": read_text(entry / "comm").strip(),
            "cmdline": read_cmdline(entry / "cmdline"),
            "uid": status.get("Uid", ""),
            "gid": status.get("Gid", ""),
            "no_new_privs": int(status["NoNewPrivs"]) if status.get("NoNewPrivs", "").isdigit() else None,
            "seccomp": int(status["Seccomp"]) if status.get("Seccomp", "").isdigit() else None,
            "seccomp_filters": int(status["Seccomp_filters"]) if status.get("Seccomp_filters", "").isdigit() else None,
            "cap_eff": status.get("CapEff", ""),
            "cap_prm": status.get("CapPrm", ""),
            "env_flags": read_sandbox_env_flags(entry / "environ"),
        }
        children_map.setdefault(ppid, []).append(pid)

    # BFS from root_pid
    tree: list[dict] = []
    queue = [root_pid]
    seen: set[int] = set()
    while queue:
        cur = queue.pop(0)
        if cur in seen or cur not in by_pid:
            continue
        seen.add(cur)
        tree.append(by_pid[cur])
        for child in sorted(children_map.get(cur, [])):
            if child not in seen:
                queue.append(child)

    # Identify forkserver PIDs so we recognize forked content children cleanly
    forkserver_pids = {
        p["pid"]
        for p in tree
        if p["pid"] != root_pid
        and (
            "forkserver" in p["cmdline"]
            or "forkserver" in p["comm"].lower()
            or "forkserver" in p["name"].lower()
        )
    }

    for p in tree:
        args = p["cmdline"]
        last_arg = args[-1] if args else ""
        comm_lower = p["comm"].lower()
        if p["pid"] == root_pid:
            role = "parent"
        elif p["pid"] in forkserver_pids:
            role = "forkserver"
        elif last_arg == "socket" or comm_lower == "socket process":
            role = "socket"
        elif last_arg == "rdd" or comm_lower == "rdd process":
            role = "rdd"
        elif last_arg == "utility" or comm_lower == "utility process":
            role = "utility"
        elif last_arg == "gpu" or comm_lower == "gpu process":
            role = "gpu"
        elif last_arg == "gmplugin":
            role = "gmplugin"
        elif (
            last_arg == "tab"
            or "-contentproc" in args
            or p["ppid"] in forkserver_pids
            or any(
                tok in p["comm"]
                for tok in ("Web Content", "Isolated Web", "Isolated Servic", "Privileged Cont", "WebExtensions", "Preallocated")
            )
        ):
            role = "content"
        else:
            role = "other_child"
        p["role"] = role

    return tree


def scan_gecko_log(log_path: pathlib.Path) -> dict:
    if not log_path.is_file():
        return {
            "present": False,
            "daemon_socket_broker_allowed": False,
            "violation_lines": [],
            "sandbox_info_lines": [],
        }
    lines = log_path.read_text(encoding="utf-8", errors="replace").splitlines()
    violation_re = re.compile(
        r"Sandbox:\s*seccomp|SIGSYS|Bad system call|MOZ_CRASH.*Sandbox|Sandbox:\s*Failed to|Sandbox:.*Rejected",
        re.IGNORECASE,
    )
    info_re = re.compile(r"B2G:\s*sandbox|SandboxBroker|Sandbox:", re.IGNORECASE)
    violations = [l for l in lines if violation_re.search(l)]
    infos = [l for l in lines if info_re.search(l)]
    return {
        "present": True,
        "daemon_socket_broker_allowed": any(
            "B2G: sandbox allowing daemon socket path" in l for l in lines
        ),
        "violation_lines": violations[:40],
        "sandbox_info_lines": infos[:40],
    }


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--b2g-pid", required=True, type=int, help="PID of parent b2g process")
    parser.add_argument("--gecko-log", required=True, type=pathlib.Path, help="Path to gecko.log")
    parser.add_argument("--out", required=True, type=pathlib.Path, help="Output JSON report path")
    parser.add_argument(
        "--b2g-dir",
        default="/opt/capyloon/b2g",
        type=pathlib.Path,
        help="Installed b2g directory (for libmozsandbox.so check)",
    )
    parser.add_argument(
        "--min-content-procs",
        default=2,
        type=int,
        help="Minimum number of active content processes required when --require-enforced",
    )
    parser.add_argument(
        "--require-comm",
        action="append",
        default=[],
        help="Require a sandboxed content process with this /proc/<pid>/comm (repeatable)",
    )
    parser.add_argument(
        "--require-enforced",
        action="store_true",
        help="Exit non-zero if content sandboxing (Seccomp: 2, NoNewPrivs: 1) is not active",
    )
    args = parser.parse_args()

    tree = collect_process_tree(args.b2g_pid)
    log_scan = scan_gecko_log(args.gecko_log)
    libmozsandbox = args.b2g_dir / "libmozsandbox.so"
    libmozsandbox_present = libmozsandbox.is_file()

    parent_procs = [p for p in tree if p["role"] == "parent"]
    forkserver_procs = [p for p in tree if p["role"] == "forkserver"]
    content_procs = [p for p in tree if p["role"] == "content"]
    any_disable_env = any(
        bool(p.get("env_flags", {}).get("MOZ_DISABLE_CONTENT_SANDBOX_set")) for p in tree
    )

    content_seccomp_modes = [p["seccomp"] for p in content_procs]
    content_no_new_privs = [p["no_new_privs"] for p in content_procs]
    all_content_seccomp_2 = (
        len(content_procs) >= args.min_content_procs
        and all(m == 2 for m in content_seccomp_modes)
    )
    all_content_no_new_privs_1 = (
        len(content_procs) >= args.min_content_procs
        and all(v == 1 for v in content_no_new_privs)
    )

    unpriv_userns = read_text(pathlib.Path("/proc/sys/kernel/unprivileged_userns_clone")).strip()
    max_userns = read_text(pathlib.Path("/proc/sys/user/max_user_namespaces")).strip()

    failures: list[str] = []
    if not parent_procs:
        failures.append(f"parent b2g pid {args.b2g_pid} not found in /proc")
    if not libmozsandbox_present:
        failures.append(f"missing {libmozsandbox}")
    if any_disable_env:
        failures.append("MOZ_DISABLE_CONTENT_SANDBOX is set in b2g process tree environment")
    if len(content_procs) < args.min_content_procs:
        failures.append(
            f"expected >= {args.min_content_procs} content processes, found {len(content_procs)}"
        )
    for cp in content_procs:
        if cp["seccomp"] != 2:
            failures.append(
                f"content pid={cp['pid']} comm={cp['comm']!r} has Seccomp={cp['seccomp']} (expected 2)"
            )
        if cp["no_new_privs"] != 1:
            failures.append(
                f"content pid={cp['pid']} comm={cp['comm']!r} has NoNewPrivs={cp['no_new_privs']} (expected 1)"
            )
    content_comms = {cp["comm"] for cp in content_procs}
    for req_comm in args.require_comm:
        matches = [cp for cp in content_procs if cp["comm"] == req_comm]
        if not matches:
            failures.append(
                f"required content process comm={req_comm!r} not found (seen: {sorted(content_comms)})"
            )
        elif not all(cp["seccomp"] == 2 and cp["no_new_privs"] == 1 for cp in matches):
            failures.append(
                f"required content process comm={req_comm!r} is not Seccomp:2 + NoNewPrivs:1"
            )
    if log_scan["violation_lines"]:
        failures.append(
            f"detected {len(log_scan['violation_lines'])} sandbox violation(s) in gecko.log"
        )

    enforced_ok = len(failures) == 0

    report = {
        "b2g_pid": args.b2g_pid,
        "require_enforced": args.require_enforced,
        "enforced_ok": enforced_ok,
        "libmozsandbox_present": libmozsandbox_present,
        "moz_disable_content_sandbox_env_found": any_disable_env,
        "runner_userns_sysctl": {
            "unprivileged_userns_clone": unpriv_userns or None,
            "max_user_namespaces": max_userns or None,
        },
        "summary": {
            "total_processes": len(tree),
            "parent_count": len(parent_procs),
            "forkserver_count": len(forkserver_procs),
            "socket_process_count": sum(1 for p in tree if p["role"] == "socket"),
            "content_count": len(content_procs),
            "content_comms": sorted(content_comms),
            "parent_seccomp": parent_procs[0]["seccomp"] if parent_procs else None,
            "content_seccomp_modes": content_seccomp_modes,
            "content_no_new_privs": content_no_new_privs,
            "all_content_seccomp_2": all_content_seccomp_2,
            "all_content_no_new_privs_1": all_content_no_new_privs_1,
            "daemon_socket_broker_allowed": log_scan["daemon_socket_broker_allowed"],
            "violation_count": len(log_scan["violation_lines"]),
        },
        "failures": failures,
        "gecko_log_scan": log_scan,
        "processes": tree,
    }

    args.out.parent.mkdir(parents=True, exist_ok=True)
    args.out.write_text(json.dumps(report, indent=2) + "\n", encoding="utf-8")
    print(json.dumps(report["summary"], indent=2))
    for p in tree:
        print(
            f"  pid={p['pid']} ppid={p['ppid']} role={p['role']} comm={p['comm']!r} "
            f"Seccomp={p['seccomp']} NoNewPrivs={p['no_new_privs']} CapEff={p['cap_eff']} "
            f"Uid={p['uid'].split()[0] if p['uid'] else '?'} "
            f"MOZ_SANDBOXED={p['env_flags'].get('MOZ_SANDBOXED')} "
            f"libmozsandbox_preload={p['env_flags'].get('ld_preload_has_mozsandbox')}"
        )

    if args.require_enforced and not enforced_ok:
        print("SANDBOX VERIFICATION FAILED:", file=sys.stderr)
        for f in failures:
            print(f"  - {f}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
