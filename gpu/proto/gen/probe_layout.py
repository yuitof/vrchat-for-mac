#!/usr/bin/env python3
"""Measure the C layout of DXMT's winemetal structs.

Compiles a probe program against DXMT's own headers (winemetal_thunks.h,
winemetal.h, airconv_thunks.h) with the host C compiler and records, for
every struct used by the v1 schema, sizeof() and offsetof() of every
non-bit-field member. Both sides of protocol v1 are 64-bit little-endian
(x86-64 / aarch64 Linux guest, arm64 macOS host) and the params structs are
pack(8) with fixed-width fields, so one measurement serves both.

    probe_layout.py external/dxmt > gpu/proto/winemetal_layout.json

SPDX-License-Identifier: MIT
"""
import json
import os
import subprocess
import sys
import tempfile
from pathlib import Path

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))
import winemetal_schema as schema  # noqa: E402


def main():
    dxmt = Path(sys.argv[1]).resolve()
    data = schema.load()
    structs = data["structs"]
    # airconv's params structs live in airconv_thunks.h and use plain pointers
    lines = []
    for name, fields in sorted(structs.items()):
        lines.append('  printf("S %s %%zu\\n", sizeof(struct %s));' % (name, name))
        for f in fields:
            if ":" in f["type"] or ":" in f["name"]:
                continue  # bit-field: values only, copied with the struct
            lines.append(f'  printf("F {name} {f["name"]} %zu\\n", offsetof(struct {name}, {f["name"]}));')
    # enum values and widths (the executor validates every enum field: ADR-0014 follow-up, F2)
    for ename, members in sorted(data["enums"].items()):
        lines.append('  printf("Z %s %%zu\\n", sizeof(enum %s));' % (ename, ename))
        for m in members:
            lines.append('  printf("V %s %%llu\\n", (unsigned long long)(%s));' % (ename, m))
    src = """
#include <stddef.h>
#include <stdio.h>
#include <stdint.h>
#include <stdbool.h>
#define WINEMETAL_API
#include "winemetal_thunks.h"
#include "airconv_thunks.h"
int main(void) {
%s
  return 0;
}
""" % "\n".join(lines)
    with tempfile.TemporaryDirectory() as tmp:
        c = os.path.join(tmp, "probe.c")
        exe = os.path.join(tmp, "probe")
        Path(c).write_text(src)
        inc = dxmt / "src/winemetal"
        r = subprocess.run(["cc", "-std=c11", "-w", "-I", str(inc), "-I", str(dxmt / "src/airconv"),
                            "-I", str(dxmt / "include"), "-o", exe, c], capture_output=True, text=True)
        if r.returncode:
            sys.exit("probe failed to compile:\n" + r.stderr[-4000:])
        out = subprocess.run([exe], capture_output=True, text=True, check=True).stdout
    layout = {}
    for line in out.splitlines():
        parts = line.split()
        if parts[0] == "Z":
            layout.setdefault("!enums", {}).setdefault(parts[1], {"size": 0, "values": []})["size"] = int(parts[2])
        elif parts[0] == "V":
            layout.setdefault("!enums", {}).setdefault(parts[1], {"size": 0, "values": []})["values"].append(int(parts[2]))
        elif parts[0] == "S":
            layout.setdefault(parts[1], {"size": 0, "offsets": {}})["size"] = int(parts[2])
        else:
            layout.setdefault(parts[1], {"size": 0, "offsets": {}})["offsets"][parts[2]] = int(parts[3])
    json.dump(layout, sys.stdout, indent=1, sort_keys=True)


if __name__ == "__main__":
    main()
