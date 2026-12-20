#!/usr/bin/env python3
"""Analyze Phase A1 A/B api-daemon restart logs for baseline vs patched arms."""

import argparse
import json
import pathlib
import re
import sys

TS_RE = re.compile(r"^\[(\d+)\]\s*(.*)$")


def parse_gecko_log(path: pathlib.Path, markers: dict) -> dict:
    lines = path.read_text(encoding="utf-8", errors="replace").splitlines()
    outage_start = markers["outage_start_ms"]
    outage_end = markers["outage_end_ms"]
    post_add_start = markers["post_add_start_ms"]
    reload_start = markers["reload_start_ms"]

    ws_contacts_events = []
    outage_reconnect_lines = []
    outage_timestamps = []
    contacts_list_updates = []
    release_events = []
    post_restart_errors = []
    content_permission_errors = []
    contacts_add_failures = []
    contacts_reconnect_ms = None

    for raw in lines:
        m = TS_RE.match(raw)
        if m:
            ts_ms = int(m.group(1))
            msg = m.group(2)
        else:
            ts_ms = None
            msg = raw

        if "WSTransport[contacts.localhost:8081]" in msg:
            ws_contacts_events.append({"ts_ms": ts_ms, "msg": msg})
            if (
                ts_ms is not None
                and ts_ms >= outage_end
                and "Got ack:" in msg
                and "true" in msg
                and contacts_reconnect_ms is None
            ):
                contacts_reconnect_ms = ts_ms - outage_end

        if ts_ms is not None and outage_start <= ts_ms <= outage_end + 1000:
            if any(
                k in msg
                for k in (
                    "WSTransport[",
                    "getToken",
                    "Failed to get token",
                    "Websocket closed",
                    "Websocket opened",
                    "uds_transport",
                    "FinalizationRegistry",
                    "release object",
                    "session_closed",
                )
            ):
                outage_reconnect_lines.append({"ts_ms": ts_ms, "msg": msg})
                if "WSTransport[contacts.localhost:8081]" in msg or "getToken" in msg:
                    outage_timestamps.append(ts_ms)

        if "Contacts list updated:" in msg:
            phase = "before_outage"
            if ts_ms is not None:
                if ts_ms >= reload_start:
                    phase = "after_reload"
                elif ts_ms >= post_add_start:
                    phase = "after_restart_live"
                elif ts_ms >= outage_start:
                    phase = "during_or_post_outage"
            cm = re.search(r"Contacts list updated:\s*(\d+)\s*contacts", msg)
            count = int(cm.group(1)) if cm else None
            contacts_list_updates.append({"ts_ms": ts_ms, "phase": phase, "count": count, "msg": msg})

        if any(k in msg for k in ("FinalizationRegistry", "Failed to release object", "released")):
            if "object #" in msg or "FinalizationRegistry" in msg:
                release_events.append({"ts_ms": ts_ms, "msg": msg})

        if "ContentPermissionPrompt" in msg and any(
            k in msg for k in ("Error", "Exception", "SyntaxError", "ReferenceError", "TypeError", "error")
        ):
            content_permission_errors.append({"ts_ms": ts_ms, "msg": msg})

        if ts_ms is not None and post_add_start <= ts_ms < reload_start:
            if "ContactsManager: Failed to add contact" in msg:
                contacts_add_failures.append({"ts_ms": ts_ms, "msg": msg})
            if any(
                k in msg
                for k in (
                    "error",
                    "Error",
                    "ERROR",
                    "UnknownService",
                    "session_closed",
                    "AddContactPanel",
                    "ContentManager",
                    "Contacts",
                    "reject",
                    "failed",
                    "Failed",
                )
            ):
                post_restart_errors.append({"ts_ms": ts_ms, "msg": msg})

    intervals_ms = [
        outage_timestamps[i] - outage_timestamps[i - 1]
        for i in range(1, len(outage_timestamps))
    ]

    before_counts = [u["count"] for u in contacts_list_updates if u["phase"] == "before_outage"]
    post_reconnect_counts = [
        u["count"] for u in contacts_list_updates if u["phase"] == "during_or_post_outage"
    ]
    live_post_counts = [u["count"] for u in contacts_list_updates if u["phase"] == "after_restart_live"]
    reload_counts = [u["count"] for u in contacts_list_updates if u["phase"] == "after_reload"]

    return {
        "ws_contacts_events": ws_contacts_events,
        "contacts_ws_reconnected_after_restart": contacts_reconnect_ms is not None,
        "contacts_ws_reconnect_latency_ms": contacts_reconnect_ms,
        "outage_event_count": len(outage_reconnect_lines),
        "outage_contacts_or_token_intervals_ms": intervals_ms[:30],
        "outage_sample_lines": outage_reconnect_lines[:30],
        "release_or_finalization_events": release_events[:30],
        "contacts_list_updates": contacts_list_updates,
        "contacts_before_restart_count": before_counts[-1] if before_counts else None,
        "contacts_post_reconnect_recovery_counts": post_reconnect_counts,
        "contacts_after_restart_live_updated": len(live_post_counts) > 0,
        "contacts_after_restart_live_counts": live_post_counts,
        "contacts_after_restart_live_final_count": live_post_counts[-1] if live_post_counts else None,
        "contacts_after_reload_count": reload_counts[-1] if reload_counts else None,
        "contacts_add_failures_after_restart": contacts_add_failures,
        "content_permission_prompt_errors": content_permission_errors,
        "post_restart_error_lines": post_restart_errors[:40],
    }


def parse_daemon_phase2(path: pathlib.Path) -> dict:
    if not path.exists():
        return {"present": False}
    lines = path.read_text(encoding="utf-8", errors="replace").splitlines()
    interesting = [
        l
        for l in lines
        if any(
            k in l
            for k in (
                "ERROR",
                "WARN",
                "Unknown",
                "Release",
                "release",
                "Invalid",
                "ContentManager",
                "DwebService",
                "ws",
                "token",
                "Token",
                "session",
            )
        )
    ]
    return {
        "present": True,
        "total_lines": len(lines),
        "ws_handshakes": sum(1 for l in lines if "Got client handshake" in l),
        "error_count": sum(1 for l in lines if " ERROR " in l),
        "unable_to_find_service_errors": sum(
            1 for l in lines if "Unable to find service with id:" in l
        ),
        "warn_count": sum(1 for l in lines if " WARN " in l),
        "interesting_lines": interesting[:60],
    }


def analyze_arm(arm_dir: pathlib.Path) -> dict:
    meta = json.loads((arm_dir / "meta.json").read_text(encoding="utf-8"))
    session_check = json.loads((arm_dir / "session-js-check.json").read_text(encoding="utf-8"))
    omni_check_path = arm_dir / "omni-ja-check.json"
    omni_check = (
        json.loads(omni_check_path.read_text(encoding="utf-8"))
        if omni_check_path.exists()
        else None
    )
    sandbox_check_path = arm_dir / "sandbox-check.json"
    sandbox_check = (
        json.loads(sandbox_check_path.read_text(encoding="utf-8"))
        if sandbox_check_path.exists()
        else None
    )
    gecko_analysis = parse_gecko_log(arm_dir / "gecko.log", meta["timestamps_ms"])
    daemon2 = parse_daemon_phase2(arm_dir / "api-daemon-phase2.log")
    return {
        "arm": meta["arm"],
        "deb_name": meta["deb_name"],
        "deb_sha256": meta["deb_sha256"],
        "session_js_sha256": meta["session_js_sha256"],
        "session_js_gz_sha256": meta["session_js_gz_sha256"],
        "outage_duration_ms": meta["timestamps_ms"]["outage_end_ms"] - meta["timestamps_ms"]["outage_start_ms"],
        "session_js_unit_check": session_check,
        "omni_ja_check": omni_check,
        "sandbox_check": sandbox_check,
        "gecko_live_observation": gecko_analysis,
        "api_daemon_phase2": daemon2,
    }


def assert_phase_a1(report: dict) -> None:
    h = report["highlights"]
    b_geo = report["baseline"]["gecko_live_observation"]
    p_geo = report["patched"]["gecko_live_observation"]
    p_omni = report["patched"].get("omni_ja_check")

    errors: list[str] = []
    if h["patched_backoff_delays_ms"] != [1000, 2000, 4000, 8000, 8000]:
        errors.append(f"patched backoff mismatch: {h['patched_backoff_delays_ms']}")
    if not h["patched_unregister_on_disconnect"]:
        errors.append("patched session.js did not call unregister on disconnect")
    if not p_omni or p_omni.get("status") != "already_patched":
        errors.append(f"patched omni.ja missing patch 12: {p_omni}")
    if p_geo["content_permission_prompt_errors"]:
        errors.append(
            f"patched gecko had ContentPermissionPrompt errors: {p_geo['content_permission_prompt_errors']}"
        )
    if h["patched_contacts_before_restart"] != 1:
        errors.append(f"patched contacts_before_restart != 1 ({h['patched_contacts_before_restart']})")
    if not h["patched_contacts_ws_reconnected"]:
        errors.append("patched Contacts WebSocket did not reconnect after restart")
    if not h["patched_contacts_after_restart_live_updated"]:
        errors.append("patched Contacts did NOT update live after restart without reload")
    if h["patched_contacts_after_restart_live_final_count"] != 2:
        errors.append(
            f"patched contacts_after_restart_live_final_count != 2 ({h['patched_contacts_after_restart_live_final_count']})"
        )
    if p_geo["contacts_add_failures_after_restart"]:
        errors.append(
            f"patched ContactsManager failed to add contact after restart: {p_geo['contacts_add_failures_after_restart']}"
        )
    if h["patched_contacts_after_reload_count"] != 2:
        errors.append(
            f"patched contacts_after_reload_count != 2 ({h['patched_contacts_after_reload_count']})"
        )
    # Control sanity checks on baseline arm
    if b_geo["contacts_before_restart_count"] != 1:
        errors.append(f"baseline contacts_before_restart != 1 ({b_geo['contacts_before_restart_count']})")
    if b_geo["contacts_after_restart_live_updated"]:
        errors.append("baseline unexpectedly updated live after restart without reload")
    if b_geo["contacts_after_reload_count"] != 1:
        errors.append(f"baseline contacts_after_reload_count != 1 ({b_geo['contacts_after_reload_count']})")

    if errors:
        print("Phase A1 assertions FAILED:", file=sys.stderr)
        for err in errors:
            print(f"  - {err}", file=sys.stderr)
        sys.exit(1)
    print("All Phase A1 A/B assertions PASSED!")


def assert_phase_a2(report: dict) -> None:
    assert_phase_a1(report)
    p_sb = report["patched"].get("sandbox_check")
    errors: list[str] = []
    if not p_sb:
        errors.append("patched arm missing sandbox-check.json")
    else:
        if not p_sb.get("enforced_ok"):
            errors.append(f"patched sandbox_check not enforced_ok: {p_sb.get('failures')}")
        if not p_sb.get("libmozsandbox_present"):
            errors.append("patched arm missing libmozsandbox.so")
        if p_sb.get("moz_disable_content_sandbox_env_found"):
            errors.append("MOZ_DISABLE_CONTENT_SANDBOX was set in patched arm")
        s = p_sb.get("summary", {})
        if not s.get("all_content_seccomp_2"):
            errors.append(f"patched content processes not all Seccomp: 2 ({s.get('content_seccomp_modes')})")
        if s.get("violation_count", 0) != 0:
            errors.append(f"patched arm had {s.get('violation_count')} sandbox violations")
    if errors:
        print("Phase A2 sandbox assertions FAILED:", file=sys.stderr)
        for err in errors:
            print(f"  - {err}", file=sys.stderr)
        sys.exit(1)
    print("All Phase A2 sandbox + Phase A1 reliability assertions PASSED!")


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--assert-phase-a1", action="store_true", help="Fail non-zero if Phase A1 criteria are not met")
    parser.add_argument("--assert-phase-a2", action="store_true", help="Fail non-zero if Phase A1 + Phase A2 sandbox criteria are not met")
    parser.add_argument("baseline_dir", type=pathlib.Path)
    parser.add_argument("patched_dir", type=pathlib.Path)
    parser.add_argument("out_json", type=pathlib.Path)
    args = parser.parse_args()

    baseline = analyze_arm(args.baseline_dir)
    patched = analyze_arm(args.patched_dir)
    b_sb = (baseline.get("sandbox_check") or {}).get("summary", {})
    p_sb = (patched.get("sandbox_check") or {}).get("summary", {})

    report = {
        "comparison": "Phase A2 sandboxed + Phase A1 reliability fixes (Gecko --enable-sandbox + patch 12 + api-daemon 43fe4642+bc28ea51 + Nutria patch 11) vs unpatched unsandboxed baseline",
        "baseline": baseline,
        "patched": patched,
        "highlights": {
            "session_js_differs": baseline["session_js_sha256"] != patched["session_js_sha256"],
            "baseline_backoff_delays_ms": [
                d["coerced_ms"] for d in baseline["session_js_unit_check"]["scheduled_delays"]
            ],
            "patched_backoff_delays_ms": [
                d["coerced_ms"] for d in patched["session_js_unit_check"]["scheduled_delays"]
            ],
            "baseline_unregister_on_disconnect": baseline["session_js_unit_check"]["unregister_called_on_disconnect"],
            "patched_unregister_on_disconnect": patched["session_js_unit_check"]["unregister_called_on_disconnect"],
            "baseline_omni_ja_patched": (baseline.get("omni_ja_check") or {}).get("status") == "already_patched",
            "patched_omni_ja_patched": (patched.get("omni_ja_check") or {}).get("status") == "already_patched",
            "baseline_content_seccomp_enforced": bool(b_sb.get("all_content_seccomp_2", False)),
            "baseline_content_seccomp_modes": b_sb.get("content_seccomp_modes", []),
            "patched_content_seccomp_enforced": bool(p_sb.get("all_content_seccomp_2", False)),
            "patched_content_process_count": p_sb.get("content_count"),
            "patched_content_seccomp_modes": p_sb.get("content_seccomp_modes", []),
            "patched_content_no_new_privs": p_sb.get("content_no_new_privs", []),
            "patched_daemon_socket_broker_allowed": p_sb.get("daemon_socket_broker_allowed"),
            "patched_sandbox_violations": p_sb.get("violation_count"),
            "patched_content_permission_prompt_errors": len(
                patched["gecko_live_observation"]["content_permission_prompt_errors"]
            ),
            "baseline_contacts_ws_reconnected": baseline["gecko_live_observation"]["contacts_ws_reconnected_after_restart"],
            "patched_contacts_ws_reconnected": patched["gecko_live_observation"]["contacts_ws_reconnected_after_restart"],
            "baseline_contacts_ws_reconnect_latency_ms": baseline["gecko_live_observation"]["contacts_ws_reconnect_latency_ms"],
            "patched_contacts_ws_reconnect_latency_ms": patched["gecko_live_observation"]["contacts_ws_reconnect_latency_ms"],
            "baseline_phase2_ws_handshakes": baseline["api_daemon_phase2"].get("ws_handshakes"),
            "patched_phase2_ws_handshakes": patched["api_daemon_phase2"].get("ws_handshakes"),
            "baseline_phase2_unable_to_find_service_errors": baseline["api_daemon_phase2"].get("unable_to_find_service_errors"),
            "patched_phase2_unable_to_find_service_errors": patched["api_daemon_phase2"].get("unable_to_find_service_errors"),
            "baseline_contacts_before_restart": baseline["gecko_live_observation"]["contacts_before_restart_count"],
            "patched_contacts_before_restart": patched["gecko_live_observation"]["contacts_before_restart_count"],
            "patched_contacts_post_reconnect_recovery_counts": patched["gecko_live_observation"]["contacts_post_reconnect_recovery_counts"],
            "baseline_contacts_after_restart_live_updated": baseline["gecko_live_observation"]["contacts_after_restart_live_updated"],
            "patched_contacts_after_restart_live_updated": patched["gecko_live_observation"]["contacts_after_restart_live_updated"],
            "patched_contacts_after_restart_live_final_count": patched["gecko_live_observation"]["contacts_after_restart_live_final_count"],
            "baseline_contacts_after_reload_count": baseline["gecko_live_observation"]["contacts_after_reload_count"],
            "patched_contacts_after_reload_count": patched["gecko_live_observation"]["contacts_after_reload_count"],
        },
    }

    args.out_json.write_text(json.dumps(report, indent=2) + "\n", encoding="utf-8")
    print(json.dumps(report["highlights"], indent=2))
    if args.assert_phase_a2:
        assert_phase_a2(report)
    elif args.assert_phase_a1:
        assert_phase_a1(report)
    return 0


if __name__ == "__main__":
    sys.exit(main())
