#!/usr/bin/env python3
"""Analyze Stage 4 A/B api-daemon restart logs for baseline vs patched arms."""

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

        if ts_ms is not None and post_add_start <= ts_ms < reload_start:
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
        "contacts_after_restart_live_updated": len(live_post_counts) > 0,
        "contacts_after_restart_live_counts": live_post_counts,
        "contacts_after_reload_count": reload_counts[-1] if reload_counts else None,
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
        "gecko_live_observation": gecko_analysis,
        "api_daemon_phase2": daemon2,
    }


def main() -> int:
    if len(sys.argv) != 4:
        print("Usage: analyze-ab-reconnect.py <baseline-dir> <patched-dir> <out-json>", file=sys.stderr)
        return 2
    base_dir = pathlib.Path(sys.argv[1])
    patch_dir = pathlib.Path(sys.argv[2])
    out_path = pathlib.Path(sys.argv[3])

    baseline = analyze_arm(base_dir)
    patched = analyze_arm(patch_dir)

    report = {
        "comparison": "Stage 4 api-daemon reconnect client patches (43fe4642 + bc28ea51) vs unpatched baseline",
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
            "baseline_contacts_after_restart_live_updated": baseline["gecko_live_observation"]["contacts_after_restart_live_updated"],
            "patched_contacts_after_restart_live_updated": patched["gecko_live_observation"]["contacts_after_restart_live_updated"],
            "baseline_contacts_after_reload_count": baseline["gecko_live_observation"]["contacts_after_reload_count"],
            "patched_contacts_after_reload_count": patched["gecko_live_observation"]["contacts_after_reload_count"],
        },
    }

    out_path.write_text(json.dumps(report, indent=2) + "\n", encoding="utf-8")
    print(json.dumps(report["highlights"], indent=2))
    return 0


if __name__ == "__main__":
    sys.exit(main())
