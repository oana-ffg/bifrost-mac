#!/usr/bin/env python3
"""Check what agents rely on: an honest preflight, and failed reads that never look like an empty agenda."""
import json
from pathlib import Path
import subprocess
import sys

from fake_bridge import FakeBridge, failure, success

binary = str(Path(sys.argv[1]).resolve())
calendars = [{"id": "synthetic", "name": "Synthetic", "source": "Local", "sourceType": "local"}]
event = {"id": "synthetic/event", "title": "Planning", "calendar": "Synthetic"}
day = {"start": "2026-01-02T00:00:00Z", "end": "2026-01-03T00:00:00Z"}
denied = failure("calendar_permission", "Calendar access is denied.")
healthy = {
    "status": success({"installedPathMatches": True, "loginItem": "enabled",
                       "signing": {"valid": True, "team": "SYNTHETIC1"}}),
    "calendar.list": success({"calendars": calendars}),
    "calendar.events": success({"calendars": calendars, "events": []}),
}


def with_status(**changes):
    return {"status": success({**healthy["status"]["result"], **changes})}


def run_cli(replies, *arguments):
    with FakeBridge(lambda request: replies[request["method"]]) as bridge:
        run = subprocess.run([binary, *arguments], env=bridge.environment, text=True, capture_output=True, timeout=30)
    return run, bridge.requests


def call_tool(replies, name, arguments):
    messages = [
        {"jsonrpc": "2.0", "id": 1, "method": "initialize", "params": {
            "protocolVersion": "2025-11-25", "capabilities": {}, "clientInfo": {"name": "test", "version": "1"}}},
        {"jsonrpc": "2.0", "method": "notifications/initialized"},
        {"jsonrpc": "2.0", "id": 2, "method": "tools/call", "params": {"name": name, "arguments": arguments}},
    ]
    with FakeBridge(lambda request: replies[request["method"]]) as bridge:
        run = subprocess.run([binary, "mcp"], input="".join(json.dumps(message) + "\n" for message in messages),
                             env=bridge.environment, text=True, capture_output=True, timeout=30, check=True)
    result = json.loads(run.stdout.splitlines()[-1])["result"]
    return result["isError"], result["content"][0]["text"], bridge.requests


def check_doctor(name, changes, required, problems):
    replies = {**healthy, **changes}
    run, requests = run_cli(replies, "doctor", "--json", "--require", ",".join(required))
    report = json.loads(run.stdout)
    assert (run.returncode, report["healthy"], report["problems"]) == (2 if problems else 0, not problems, problems), (name, run)
    # A preflight may only read. It must never trigger a permission prompt or change the login item.
    probes = ["calendar.events"] if "calendar" in required else []
    assert [request["method"] for request in requests] == ["status", *probes], (name, requests)

    is_error, text, tool_requests = call_tool(replies, "bifrost_doctor", {"require": required})
    assert [request["method"] for request in tool_requests] == ["status", *probes], (name, tool_requests)
    assert is_error == bool(problems), (name, text)
    assert json.loads(text.removeprefix("preflight_failed: ")) == report, (name, text)
    if "calendar_probe_failed" in problems:
        assert report["calendarProbe"]["error"].startswith("calendar_permission:"), report
    print(f"doctor, {name}: {', '.join(problems) or 'healthy'}", flush=True)


both = ["calendar", "login"]
check_doctor("covered calendars without events", {}, both, [])
check_doctor("permission denied", {"calendar.events": denied}, both, ["calendar_probe_failed"])
check_doctor("no calendars", {"calendar.events": success({"calendars": [], "events": []})}, both, ["no_calendar_coverage"])
check_doctor("ad hoc signature", with_status(signing={"valid": True, "team": "ad_hoc"}), both, ["unstable_ad_hoc_signing"])
check_doctor("invalid signature", with_status(signing={"valid": False, "team": "SYNTHETIC1"}), both, ["invalid_app_signature"])
check_doctor("wrong app location", with_status(installedPathMatches=False), both, ["app_not_running_from_applications"])
check_doctor("login item disabled", with_status(loginItem="not_registered"), both, ["login_item_not_enabled"])
check_doctor("login item not required", with_status(loginItem="not_registered"), ["calendar"], [])
check_doctor("calendar not required", {"calendar.events": denied}, ["login"], [])

query = {**day, "timezone": "Europe/Copenhagen", "calendarIDs": ["synthetic"]}
arguments = ["events", "--start", day["start"], "--end", day["end"],
             "--timezone", "Europe/Copenhagen", "--calendar-id", "synthetic"]
expected_request = [{"version": 1, "method": "calendar.events", "params": query}]
agenda = {"calendars": calendars, "events": [event]}

run, requests = run_cli({"calendar.events": success(agenda)}, *arguments)
assert (run.returncode, json.loads(run.stdout), run.stderr, requests) == (0, agenda, "", expected_request), run
is_error, text, requests = call_tool({"calendar.events": success(agenda)}, "bifrost_events", query)
assert (is_error, json.loads(text), requests) == (False, agenda, expected_request), text

for method, command, tool, tool_arguments in [
    ("calendar.events", arguments, "bifrost_events", query),
    ("calendar.list", ["calendars"], "bifrost_calendars", {}),
    ("calendar.list", ["apple-calendar"], None, None),
]:
    message = "calendar_permission: Calendar access is denied."
    run, _ = run_cli({method: denied}, *command)
    assert (run.returncode, run.stdout, run.stderr) == (1, "", message + "\n"), run
    if tool:
        assert call_tool({method: denied}, tool, tool_arguments)[:2] == (True, message), tool
print("Event queries reach the app unchanged, and denied reads fail in the CLI and MCP")

run, _ = run_cli({"calendar.list": success({"calendars": []})}, "apple-calendar")
assert run.returncode == 1 and not run.stdout and run.stderr.startswith("no_calendar_coverage:"), run

# Cairo skips midnight. The printed range still covers exactly that local date.
date = "2026-04-24"
run, requests = run_cli(healthy, "apple-calendar", "--timezone", "Africa/Cairo", "--start", date, "--days", "1")
assert run.returncode == 0 and not run.stderr, run
assert json.loads(run.stdout)["range"] == {"start": date, "end": date, "events": []}, run
span = requests[1]["params"]
assert (span["start"], span["end"]) == ("2026-04-24T01:00:00+03:00", "2026-04-25T00:00:00+03:00"), span
print("apple-calendar rejects missing coverage and preserves dates across a midnight clock change")
