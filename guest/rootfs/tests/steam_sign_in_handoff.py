#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
"""Simulate Steam's sign-in page lifecycle against the steam-sign-in helper.

    python3 guest/rootfs/tests/steam_sign_in_handoff.py [path/to/steam-sign-in]

Runs on the Mac or in the guest without Steam: the helper's browser and
connection-log checks are replaced by a scripted page and clock.
"""
import importlib.machinery
import importlib.util
import io
import json
import sys
from pathlib import Path

VFM = Path(__file__).resolve().parents[1] / "overlay/usr/libexec/vfm"


def load(path):
    sys.dont_write_bytecode = True
    sys.path.insert(0, str(VFM))
    loader = importlib.machinery.SourceFileLoader("steam_sign_in_under_test", str(path))
    spec = importlib.util.spec_from_loader(loader.name, loader)
    module = importlib.util.module_from_spec(spec)
    loader.exec_module(module)
    return module


class Script:
    """One step per request: what the page does and whether Steam is online."""

    def __init__(self, module, steps, seconds_per_step=1):
        self.module = module
        self.steps = list(steps)
        self.now = 0.0
        self.seconds = seconds_per_step
        self.step = None

    def next(self):
        self.step = self.steps.pop(0) if self.steps else self.step
        self.now += self.seconds
        return self.step


def run(module, steps, requests=None, seconds_per_step=1):
    script = Script(module, steps, seconds_per_step)
    error = module.ConnectionError

    class Page:
        def __init__(self, step):
            self.step = step

        def status(self):
            if self.step.get("status") == "disconnect":
                raise error("Steam page disconnected")
            return dict(self.step["status"])

        def credentials(self, request):
            if self.step.get("submit") == "reject":
                raise error("Steam's Sign In button is unavailable")

        guard_code = credentials

        def close(self):
            pass

    def get_page():
        step = script.next()
        if step.get("page") == "gone":
            raise error("Steam's sign-in page is still opening")
        return Page(step)

    def check(operation):
        if operation != "online":
            return True
        # The online check runs before the page is read for the same request.
        upcoming = script.steps[0] if script.steps else script.step
        return bool(upcoming and upcoming.get("online"))

    module.prepare = lambda: None
    module.get_page = get_page
    module.check = check
    module.time.monotonic = lambda: script.now
    requests = requests or [{"action": "state"}] * (len(steps) + 4)
    stdin = io.BytesIO(b"".join(json.dumps(r).encode() + b"\n" for r in requests))
    output = io.StringIO()
    saved = sys.stdin, sys.stdout
    sys.stdin = io.TextIOWrapper(stdin)
    sys.stdout = output
    try:
        module.main()
    finally:
        sys.stdin, sys.stdout = saved
    return [json.loads(line) for line in output.getvalue().splitlines()]


APPROVE = {"status": {"state": "approve", "error": False, "rememberMe": None, "qr": ""}}
CODE = {"status": {"state": "code", "error": False, "rememberMe": None, "qr": ""}}
SIGN_IN = {"status": {"state": "sign-in", "error": False, "rememberMe": False, "qr": ""}}
BAD_PASSWORD = {"status": {"state": "sign-in", "error": True, "rememberMe": False, "qr": ""}}
DISCONNECT = {"status": "disconnect"}
GONE = {"page": "gone"}
ONLINE = {"online": True}


def states(replies):
    return [r["state"] + ("!" if r.get("error") else "") for r in replies]


def main():
    path = Path(sys.argv[1]) if len(sys.argv) > 1 else VFM / "steam-sign-in"
    failures = 0

    def expect(name, got, want):
        nonlocal failures
        ok = got == want
        failures += not ok
        print(f"{'ok  ' if ok else 'FAIL'} {name}: {' -> '.join(got)}" + ("" if ok else f" (want {' -> '.join(want)})"))

    # The live case: phone approval, Steam tears down the page, then logs on.
    expect("approval handoff",
           states(run(load(path), [APPROVE, APPROVE, DISCONNECT, GONE, GONE, ONLINE])),
           ["approve", "approve", "connecting", "connecting", "connecting", "online"])
    # A page that stays lost after approval is a real failure once the handoff window ends.
    replies = states(run(load(path), [APPROVE] + [GONE] * 8, seconds_per_step=10))
    expect("prolonged loss after approval", replies[:8],
           ["approve"] + ["connecting"] * 5 + ["unavailable"] * 2)
    # QR approval goes straight from the sign-in page to teardown.
    expect("QR handoff",
           states(run(load(path), [SIGN_IN, DISCONNECT, GONE, ONLINE])),
           ["sign-in", "connecting", "connecting", "online"])
    # Steam accepts a code and closes the page while the helper reads its state.
    expect("accepted code",
           states(run(load(path), [CODE, DISCONNECT, GONE, ONLINE],
                      [{"action": "state"}, {"action": "code", "code": "ABCDE"}] + [{"action": "state"}] * 4)),
           ["code", "connecting", "connecting", "online"])
    # Rejected attempts keep the form.
    expect("rejected password",
           states(run(load(path), [SIGN_IN, BAD_PASSWORD, SIGN_IN],
                      [{"action": "state"},
                       {"action": "credentials", "username": "u", "password": "p", "rememberMe": False},
                       {"action": "state"}])),
           ["sign-in", "sign-in!", "sign-in"])
    expect("unsubmitted credentials",
           states(run(load(path), [SIGN_IN, dict(SIGN_IN, submit="reject")],
                      [{"action": "state"},
                       {"action": "credentials", "username": "u", "password": "p", "rememberMe": False}])),
           ["sign-in", "sign-in!"])
    # Before Steam has opened its page, keep waiting.
    expect("page still opening",
           states(run(load(path), [GONE] * 5 + [SIGN_IN], seconds_per_step=20))[:6],
           ["connecting"] * 5 + ["sign-in"])
    print("all passed" if not failures else f"{failures} failed")
    return 1 if failures else 0


if __name__ == "__main__":
    sys.exit(main())
