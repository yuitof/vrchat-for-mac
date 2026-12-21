#!/bin/sh
# Invoke Steam's own Sign Out action in the currently running guest.
# SPDX-License-Identifier: MIT
set -eu
root=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
exec "$root/scripts/guest-ssh.sh" 'timeout -k 3s 50s env DISPLAY=:0 python3 -I -' <<'PY'
import sys
import subprocess
import time

# Reuse the debugger already present in the guest, including on existing disks.
sys.path.insert(0, "/usr/libexec/vfm")
from steam_browser import ConnectionError, SteamPage, pages

STARTUP = "/usr/libexec/vfm/steam-startup"


def login_window():
    windows = subprocess.run(
        ["xdotool", "search", "--onlyvisible", "--class", "steam"],
        capture_output=True, text=True, timeout=3
    )
    for window in windows.stdout.splitlines():
        if not window.isascii() or not window.isdecimal():
            continue
        title = subprocess.run(
            ["xdotool", "getwindowname", window], capture_output=True, text=True, timeout=3
        )
        if title.returncode == 0 and title.stdout.strip() == "Sign in to Steam":
            return True
    return False


def signed_out():
    # A lost Steam connection or a stopped client alone does not confirm sign-out.
    return login_window() and subprocess.run([STARTUP, "online"], timeout=5).returncode == 1


def request_sign_out():
    for target in pages():
        if (target.get("title"), target.get("type"), target.get("url", "").partition("?")[0]) == (
            "SharedJSContext", "page", "https://steamloopback.host/index.html"
        ):
            page = SteamPage(target.get("id", ""))
            try:
                return page.evaluate("""
                    (() => {
                        if (location.origin !== 'https://steamloopback.host' ||
                            location.pathname !== '/index.html' || document.title !== 'SharedJSContext' ||
                            typeof window.SteamClient?.User?.SignOutAndRestart !== 'function') return false;
                        SteamClient.User.SignOutAndRestart();
                        return true;
                    })()
                """) is True
            except (ConnectionError, OSError):
                # Restart can close the browser connection before it sends the reply.
                # Only the subsequent sign-in window can confirm success.
                return True
            finally:
                page.close()
    return False


def main():
    if signed_out():
        return 0
    if not request_sign_out():
        print("Steam's sign-out action is unavailable.", file=sys.stderr)
        return 1
    deadline = time.monotonic() + 40
    was_signed_out = False
    while time.monotonic() < deadline:
        is_signed_out = signed_out()
        if was_signed_out and is_signed_out:
            return 0
        was_signed_out = is_signed_out
        time.sleep(1)
    print("Steam did not return to sign-in.", file=sys.stderr)
    return 1


try:
    sys.exit(main())
except (ConnectionError, OSError, ValueError, subprocess.TimeoutExpired):
    print("Could not check Steam's sign-out state.", file=sys.stderr)
    sys.exit(1)
PY
