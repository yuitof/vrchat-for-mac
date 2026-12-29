#!/usr/bin/env python3
"""Tell when Valve changed the Wine source that our modules replace or call.

install-proton-dxmt uses our mmdevapi.dll, winepulse.so and qcap.dll with every build of one Proton series.
This compares that source in the current Proton Experimental with the state that the modules match.
A difference is a warning, not an error: look at it, then update the patches and the IDs below.
SPDX-License-Identifier: MIT
"""
import json
import os
import sys
import urllib.error
import urllib.request

SERIES = "11.0"
# Git object IDs in ValveSoftware/wine at 99e19772, Proton experimental-11.0-20261221.
KNOWN = {
    "dlls/mmdevapi": "cd5c2c3f3d3cdc57b58b7049c62352b9ecdaac3b",
    "dlls/winepulse.drv": "aa972653eb44283c1ffccf6059b1c3d19b2efc3a",
    "dlls/qcap": "bf684f7b871037ea2ac4803157da340b50b3c980",
    "include/wine/unixlib.h": "77f9c7cb374239f9f7e1d7e5d5757833de9493e3",
}


def get(path):
    request = urllib.request.Request(f"https://api.github.com/repos/ValveSoftware/{path}")
    if token := os.environ.get("GITHUB_TOKEN"):
        request.add_header("Authorization", f"Bearer {token}")
    with urllib.request.urlopen(request, timeout=60) as reply:
        return json.load(reply)


def object_id(commit, path):
    """Follow PATH through the commit's trees. The contents API leaves out files of long folders."""
    node = commit
    for name in path.split("/"):
        tree = get(f"wine/git/trees/{node}")["tree"]
        node = next((entry["sha"] for entry in tree if entry["path"] == name), None)
        if node is None:
            return None
    return node


def main():
    warnings = []
    try:
        newest = get("Proton")["default_branch"].removeprefix("proton_")
        if newest != SERIES:
            warnings.append(f"Proton's current series is {newest}. Our Wine modules are only used with {SERIES}.")
        commit = get(f"Proton/contents/wine?ref=experimental_{SERIES}")["sha"]
        print(f"Proton Experimental {SERIES} uses Wine {commit}")
        for path, known in KNOWN.items():
            current = object_id(commit, path)
            print(f"  {'same   ' if current == known else 'CHANGED'} {path} {current}")
            if current != known:
                warnings.append(f"Valve changed {path}. Compare it with 99e19772 and update patches/wine.")
    except (OSError, urllib.error.URLError, KeyError, ValueError) as error:
        warnings.append(f"Could not read Proton's source from GitHub: {error}")
    for text in warnings:
        print(f"::warning::{text}" if os.environ.get("GITHUB_ACTIONS") else f"warning: {text}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
