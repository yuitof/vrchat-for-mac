#!/usr/bin/env python3
"""Extract DXMT's winemetal unix-call interface from its sources.

Reads src/winemetal/{winemetal.h,winemetal_thunks.h,winemetal_thunks.c,
airconv_thunks.c,unix/winemetal_unix.c} of a DXMT checkout and writes a JSON
description: every unix call (index, unix function, PE-side function, params
type, fields written before the call and read after it) and every struct
(fields with C types). This is the raw input for the protocol v1 schema
(docs/m10-dxmt-integration.md); it states facts, it does not classify.

    extract_winemetal.py external/dxmt > gpu/proto/winemetal_calls.json

SPDX-License-Identifier: MIT
"""
import json
import re
import sys
from pathlib import Path


def strip_comments(s):
    s = re.sub(r"/\*.*?\*/", "", s, flags=re.S)
    return re.sub(r"//[^\n]*", "", s)


def structs(src):
    out = {}
    for m in re.finditer(r"struct\s+(\w+)\s*\{(.*?)\n\s*\};", src, re.S):
        fields = []
        for decl in m.group(2).split(";"):
            decl = " ".join(decl.split())
            if not decl or "(" in decl or decl.startswith("#"):
                continue
            mm = re.match(r"(.*?)\s*\b(\w+)\s*(\[[^\]]*\])?$", decl)
            if mm:
                fields.append({"type": mm.group(1).strip(), "name": mm.group(2), "array": mm.group(3) or ""})
        out[m.group(1)] = fields
    return out


def dispatch_table(unix_c):
    body = re.search(r"__wine_unix_call_funcs\[\]\s*=\s*\{(.*?)\};", unix_c, re.S).group(1)
    return [e.strip().lstrip("&") for e in body.split(",") if e.strip()]


def thunks(src):
    calls = {}
    for m in re.finditer(r"\n(?:WINEMETAL_API|AIRCONV_API)\s+([^\n{]*?)\n?(\w+)\s*\(([^)]*)\)\s*\{(.*?)\n\}", src, re.S):
        ret, name, args, body = m.group(1).strip(), m.group(2), m.group(3), m.group(4)
        for c in re.finditer(r"UNIX_CALL\(\s*(\w+)\s*,\s*&?(\w+)\s*\)", body):
            code, var = c.group(1), c.group(2)
            ptype = None
            mt = re.search(r"struct\s+(\w+)\s+" + var + r"\s*[;=]", body)
            if mt:
                ptype = mt.group(1)
            pre, _, post = body.partition(c.group(0))
            # Thunks zero-initialize return fields before the call ("params.ret = 0;"):
            # such a field is an output, not an input the guest supplies.
            zero = {"0", "NULL", "NULL_OBJECT_HANDLE", "false", "0u", "0ull", "{}"}
            assigns = re.findall(var + r"\.(\w+)\s*=(?!=)\s*([^;]*);", pre)
            zeroed = {f for f, rhs in assigns if rhs.strip() in zero}
            nonzero = {f for f, rhs in assigns if rhs.strip() not in zero}
            mentioned = set(re.findall(var + r"\.(\w+)", pre))
            written = sorted((mentioned - zeroed) | nonzero)
            read = sorted(set(re.findall(var + r"\.(\w+)", post)))
            calls.setdefault(code, []).append({
                "pe_function": name, "returns": ret, "args": " ".join(args.split()),
                "params_type": ptype, "params_var": var, "written": written, "read_back": read,
            })
    return calls


def preprocess(dxmt):
    """The headers as the C compiler sees them (64-bit, C, no C++ helpers)."""
    import subprocess
    wm = dxmt / "src/winemetal"
    src = '#define WINEMETAL_API\n#include "winemetal_thunks.h"\n#include "airconv_thunks.h"\n'
    r = subprocess.run(["cc", "-E", "-P", "-x", "c", "-std=c11", "-I", str(wm), "-I", str(dxmt / "src/airconv"),
                        "-I", str(dxmt / "include"), "-"], input=src, capture_output=True, text=True, check=True)
    return r.stdout


def main():
    dxmt = Path(sys.argv[1])
    wm = dxmt / "src/winemetal"
    headers = strip_comments(preprocess(dxmt))
    thunk_src = strip_comments((wm / "winemetal_thunks.c").read_text() + (wm / "airconv_thunks.c").read_text())
    unix_c = strip_comments((wm / "unix/winemetal_unix.c").read_text())
    table = dispatch_table(unix_c)
    th = thunks(thunk_src)
    # airconv calls use enum names (enum airconv_unixcalls: unix_<name> = n, ...)
    em = re.search(r"enum\s+airconv_unixcalls\s*\{(.*?)\};", headers, re.S)
    if em:
        value = -1
        for item in em.group(1).split(","):
            item = item.strip()
            if not item:
                continue
            name, _, v = item.partition("=")
            value = int(v) if v.strip() else value + 1
            short = name.strip()[len("unix_"):]
            if short in th:
                th.setdefault(str(value), []).extend(th.pop(short))
    enums_rx = re.compile(r"enum\s+(\w+)\s*(?::\s*\w+)?\s*\{(.*?)\};", re.S)
    enums = {}
    for m in enums_rx.finditer(headers):
        names = [x.split("=")[0].strip() for x in m.group(2).split(",") if x.strip()]
        enums[m.group(1)] = names
    calls = []
    for idx, unix_fn in enumerate(table):
        uses = th.get(str(idx), [])
        calls.append({"index": idx, "unix_function": unix_fn, "uses": uses})
    # encodeCommands: command type value -> record struct, from the unix-side switch statements
    commands = {}
    for kind, fn in (("blit", "_MTLBlitCommandEncoder_encodeCommands"),
                     ("compute", "_MTLComputeCommandEncoder_encodeCommands"),
                     ("render", "_MTLRenderCommandEncoder_encodeCommands")):
        m = re.search(r"\n" + fn + r"\(void \*obj\) \{(.*?)\n\}", unix_c, re.S)
        cases = {}
        for cm in re.finditer(r"case\s+(\w+)\s*:\s*\{\s*(?:const\s+)?struct\s+(\w+)\s*\*\s*body", m.group(1)):
            cases[cm.group(1)] = cm.group(2)
        for cm in re.finditer(r"case\s+(\w+)\s*:\s*break;", m.group(1)):
            cases.setdefault(cm.group(1), None)
        enum_name = {"blit": "WMTBlitCommandType", "compute": "WMTComputeCommandType",
                     "render": "WMTRenderCommandType"}[kind]
        values = {name: i for i, name in enumerate(enums.get(enum_name, []))}
        commands[kind] = [{"type": name, "value": values.get(name), "struct": st} for name, st in cases.items()]
    json.dump({"dxmt": str(dxmt), "call_count": len(table), "calls": calls, "structs": structs(headers),
               "enums": enums, "commands": commands}, sys.stdout, indent=1)


if __name__ == "__main__":
    main()
