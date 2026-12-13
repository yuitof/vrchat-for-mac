#!/usr/bin/env python3
"""Generate protocol v1 descriptor tables from the schema and measured layouts.

Inputs: gpu/proto/winemetal_calls.json (extract_winemetal.py),
        gpu/proto/winemetal_layout.json (probe_layout.py),
        winemetal_schema.py (classification; must check() clean).
Outputs (both generated, both committed so diffs are reviewable):
        gpu/proto/vfm_gpu_v1_tables.h   (C client)
        gpu/proto/src/v1_tables.rs      (Rust executor)

Every call gets: params size, flags (sync / host_impl / forbidden / special),
and the descriptors of its handle and pointer fields. Nested structs reached
through pointers get their own descriptor lists. Plain values are copied as
bytes and need no descriptor.

SPDX-License-Identifier: MIT
"""
import hashlib
import json
import re
import sys
from pathlib import Path

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))
import winemetal_schema as schema  # noqa: E402

PROTO = HERE.parent
KINDS = ["HANDLE_IN", "HANDLE_IN_OPT", "HANDLE_OUT", "PTR_IN", "PTR_INOUT", "PTR_OUT", "BYTES_IN", "BYTES_OUT",
         "STRING_IN", "HANDLE_ARRAY_IN", "STRUCT_ARRAY_IN", "ARENA_MEMORY", "MUST_BE_ZERO", "ENUM", "RANGE"]
KIND_ID = {k: i + 1 for i, k in enumerate(KINDS)}
SCHEMA_KIND = {"handle_in": "HANDLE_IN", "handle_in_opt": "HANDLE_IN_OPT", "handle_out": "HANDLE_OUT",
               "ptr_in": "PTR_IN", "ptr_inout": "PTR_INOUT", "ptr_out": "PTR_OUT", "bytes_in": "BYTES_IN",
               "bytes_out": "BYTES_OUT", "string_in": "STRING_IN", "handle_array_in": "HANDLE_ARRAY_IN",
               "struct_array_in": "STRUCT_ARRAY_IN", "arena_memory": "ARENA_MEMORY", "must_be_zero": "MUST_BE_ZERO",
               "enum": "ENUM", "range": "RANGE"}
# Special length rules (negative "length offsets").
LEN_TEXTURE_REGION = 0xFFFF0001
LEN_BY_DATA_TYPE = 0xFFFF0002
TYPE_ID = {t: i + 1 for i, t in enumerate(schema.TYPES + ["Allocation", "AnyEncoder", "AnyEvent"])}
TYPE_ID["any"] = 0xFF
FLAG = {"sync": 1, "host_impl": 2, "forbidden": 4, "special": 8, "owned": 16, "local": 32}


def width(ctype):
    """Byte width of a length/count field."""
    widths = {"uint8_t": 1, "int8_t": 1, "uint16_t": 2, "int16_t": 2, "uint32_t": 4, "int32_t": 4, "int": 4,
              "unsigned int": 4, "uint64_t": 8, "int64_t": 8, "size_t": 8}
    if ctype not in widths:
        raise SystemExit("unsupported length/count field type %r" % ctype)
    return widths[ctype]


def main():
    if not schema.check(verbose=False):
        sys.exit("schema has problems; run winemetal_schema.py")
    data = schema.load()
    layout = json.loads((PROTO / "winemetal_layout.json").read_text())
    S = data["structs"]

    structs = []          # nested struct descriptor lists, by id
    region_structs = set()  # params structs with a texture-region transfer
    struct_id = {}

    enums = dict(layout["!enums"], **schema.SYNTHETIC_ENUMS)
    enum_id = {}          # enum name -> index in ENUMS
    ranges = []           # (lo, hi) by index (kind RANGE: arg)

    def enum_ref(name):
        if name not in enum_id:
            if name not in enums or not enums[name]["values"]:
                raise SystemExit("enum %s: no values probed" % name)
            enum_id[name] = len(enum_id)
        return enum_id[name], enums[name]["size"]

    def field_type(struct, name):
        return next(f["type"] for f in S[struct] if f["name"] == name)

    def desc(struct, name, kind):
        """One descriptor: (offset, kind, arg, len_offset, len_width)."""
        off = layout[struct]["offsets"][name]
        k = SCHEMA_KIND[kind[0]]
        arg, loff, lw = 0, 0, 0
        if k in ("HANDLE_IN", "HANDLE_IN_OPT", "HANDLE_OUT"):
            arg = TYPE_ID[kind[1]] if kind[1] in TYPE_ID else 0xFF
        elif k in ("PTR_IN", "PTR_INOUT", "PTR_OUT"):
            arg = nested(kind[1])
        elif k in ("BYTES_IN", "BYTES_OUT"):
            # special lengths name their governing field in `arg`: the texture handle
            # (its pixel format sizes the region) or the constant's data type
            if kind[1] == "texture_region":
                loff, arg = LEN_TEXTURE_REGION, layout[struct]["offsets"]["texture"]
                region_structs.add(struct)
            elif kind[1] == "by_data_type":
                loff, arg = LEN_BY_DATA_TYPE, layout[struct]["offsets"]["type"]
            else:
                loff, lw = layout[struct]["offsets"][kind[1]], width(field_type(struct, kind[1]))
        elif k == "STRING_IN":
            arg = kind[1]
        elif k == "HANDLE_ARRAY_IN":
            arg = TYPE_ID.get(kind[1], 0xFF)
            loff, lw = layout[struct]["offsets"][kind[2]], width(field_type(struct, kind[2]))
        elif k == "STRUCT_ARRAY_IN":
            arg = nested(kind[1])
            loff, lw = layout[struct]["offsets"][kind[2]], width(field_type(struct, kind[2]))
        elif k == "ARENA_MEMORY":
            loff, lw = layout[struct]["offsets"][kind[1]], width(field_type(struct, kind[1]))
        elif k == "ENUM":
            arg, lw = enum_ref(kind[1])
        elif k == "RANGE":
            if (kind[1], kind[2]) not in ranges:
                ranges.append((kind[1], kind[2]))
            arg, lw = ranges.index((kind[1], kind[2])), width(field_type(struct, name))
        return (off, KIND_ID[k], arg, loff, lw)

    def nested(name):
        if name in struct_id:
            return struct_id[name]
        struct_id[name] = len(structs)
        structs.append(None)
        structs[struct_id[name]] = (name, layout[name]["size"], flat(name, 0))
        return struct_id[name]

    def flat(name, base):
        """Descriptors of `name` at byte `base`, with embedded structs (and arrays of
        them) expanded, so a handle inside colors[3] is translated like any other."""
        ann = schema.STRUCT_FIELDS.get(name, {})
        out = []
        for f, k in ann.items():
            if k[0] in ("value", "value_out"):
                continue
            off, kind, arg, loff, lw = desc(name, f, k)
            if lw:
                loff += base
            out.append((off + base, kind, arg, loff, lw))
        for f in S[name]:
            if f["name"] not in ann and schema.enum_of(f):
                off, kind, arg, loff, lw = desc(name, f["name"], schema.enum_of(f))
                out.append((off + base, kind, arg, loff, lw))
                continue
            m = re.match(r"struct (\w+)$", f["type"])
            if not m or f["name"] in ann or m.group(1) not in S or "MemoryPointer" in f["type"]:
                continue
            sub = m.group(1)
            n = int(f["array"].strip("[]")) if f["array"] else 1
            for i in range(n):
                out += flat(sub, base + layout[name]["offsets"][f["name"]] + i * layout[sub]["size"])
        return out

    calls = []
    for c in data["calls"]:
        if c["unix_function"] == "NULL" or not c["uses"]:
            calls.append(None)
            continue
        use = c["uses"][0]
        kinds = schema.classify(c, use, S)
        ptype = use["params_type"]
        size = layout[ptype]["size"] if ptype else 8
        flags = 0
        descs = []
        if "*" in kinds:
            flags |= FLAG[kinds["*"][0]] if kinds["*"][0] in FLAG else 0
            if kinds["*"][0] == "special":
                flags |= FLAG["sync"]
        else:
            outputs = bool(use["read_back"])
            for f, k in kinds.items():
                if k[0] in ("value", "value_out"):
                    continue
                if not ptype:     # bare scalar (retain/release): one input handle at offset 0
                    descs.append((0, KIND_ID["HANDLE_IN"], 0xFF, 0, 0))
                    continue
                d = desc(ptype, f, k)
                descs.append(d)
                if k[0] in ("ptr_out", "ptr_inout", "bytes_out"):
                    outputs = True
            # embedded structs in the params themselves (e.g. a texture view's swizzle
            # channels): their handles and enums are translated and checked like any other
            for f in (S.get(ptype, []) if ptype else []):
                m = re.match(r"struct (\w+)$", f["type"])
                if (m and m.group(1) in S and "MemoryPointer" not in f["type"]
                        and kinds.get(f["name"], ("value",))[0] in ("value", "value_out")):
                    n = int(f["array"].strip("[]")) if f["array"] else 1
                    for i in range(n):
                        descs += flat(m.group(1), layout[ptype]["offsets"][f["name"]] + i * layout[m.group(1)]["size"])
            # async only when every output is a client-assigned handle
            only_handles = all(f in [n for n, kk in kinds.items() if kk[0] == "handle_out"] for f in use["read_back"])
            if outputs and not (only_handles and c["unix_function"] in schema.ASYNC_CREATES):
                flags |= FLAG["sync"]
            if any(k[0] in ("ptr_out", "ptr_inout", "bytes_out") for k in kinds.values()):
                flags |= FLAG["sync"]
        if schema.returns_owned(c["unix_function"]):
            flags |= FLAG["owned"]
        calls.append((c["index"], c["unix_function"], size, flags, descs))

    # ---- command records (encodeCommands) ----
    commands = {}
    for kind, cases in data["commands"].items():
        table = {}
        for case in cases:
            st = case["struct"]
            if not st:
                table[case["value"]] = (None, 0, [])
                continue
            descs = []
            for f in S[st]:
                k = schema.cmd_field_kind(kind, st, f)
                if k[0] in ("value", "next"):
                    continue
                if k[0] in ("handle_in", "handle_in_opt"):
                    descs.append((layout[st]["offsets"][f["name"]], KIND_ID[SCHEMA_KIND[k[0]]], TYPE_ID[k[1]], 0, 0))
                elif k[0] == "bytes_in":
                    descs.append((layout[st]["offsets"][f["name"]], KIND_ID["BYTES_IN"], 0,
                                  layout[st]["offsets"][k[1]], width(field_type(st, k[1]))))
                elif k[0] == "struct_array_in":
                    descs.append((layout[st]["offsets"][f["name"]], KIND_ID["STRUCT_ARRAY_IN"], nested(k[1]),
                                  layout[st]["offsets"][k[2]], width(field_type(st, k[2]))))
                elif k[0] in ("enum", "range"):
                    descs.append(desc(st, f["name"], k))
            table[case["value"]] = (st, layout[st]["size"], descs)
        commands[kind] = table
    next_offset = layout["wmtcmd_base"]["offsets"]["next"]

    # named offsets for hand-written host code
    named = {"unixcall_query_display_setting_for_layer"}
    for c in data["calls"]:
        for use in c["uses"]:
            if use["params_type"] and (c["unix_function"] in schema.HOST_IMPL or c["unix_function"] in schema.SPECIAL):
                named.add(use["params_type"])
    named |= {n for n in S if n.startswith("SM50_") or n.startswith("MTL_SM50")}

    # texture-region geometry (replaceRegion/getBytes share one params struct)
    assert len(region_structs) == 1, region_structs
    rs = next(iter(region_structs))
    o = layout[rs]["offsets"]
    region_offsets = {"width": o["size"] + layout["WMTSize"]["offsets"]["width"],
                      "height": o["size"] + layout["WMTSize"]["offsets"]["height"],
                      "depth": o["size"] + layout["WMTSize"]["offsets"]["depth"],
                      "bytes_per_row": o["bytes_per_row"], "bytes_per_image": o["bytes_per_image"]}

    # Identifies the DXMT interface *and* its classification: a client and an
    # executor built from different tables refuse each other at V1_HELLO.
    digest = hashlib.sha256(json.dumps([c["unix_function"] for c in data["calls"]]).encode()
                            + (PROTO / "winemetal_layout.json").read_bytes()
                            + repr(sorted((n, enums[n]) for n in enum_id)).encode() + repr(ranges).encode()
                            + repr((calls, structs, sorted((k, sorted(v.items())) for k, v in commands.items()),
                                    next_offset)).encode()).hexdigest()

    # ---- C ----
    h = ["/* Generated by gpu/proto/gen/gen_tables.py -- do not edit. SPDX-License-Identifier: MIT */",
         "#ifndef VFM_GPU_V1_TABLES_H", "#define VFM_GPU_V1_TABLES_H", "#include <stdint.h>", "",
         "#define VFMG_V1_DIGEST \"%s\"" % digest, "#define VFMG_V1_CALLS %d" % len(calls),
         "#define VFMG_LEN_TEXTURE_REGION 0x%Xu" % LEN_TEXTURE_REGION,
         "#define VFMG_LEN_BY_DATA_TYPE 0x%Xu" % LEN_BY_DATA_TYPE]
    for k, i in KIND_ID.items():
        h.append("#define VFMG_K_%s %d" % (k, i))
    for f, v in FLAG.items():
        h.append("#define VFMG_CF_%s %d" % (f.upper(), v))
    for t, i in TYPE_ID.items():
        h.append("#define VFMG_TY_%s %d" % (t.upper(), i))
    h += ["", "struct vfmg_v1_desc { uint32_t offset; uint8_t kind; uint8_t len_width; uint16_t arg; uint32_t len_offset; };",
          "struct vfmg_v1_struct { const char *name; uint32_t size; uint32_t ndesc; const struct vfmg_v1_desc *desc; };",
          "struct vfmg_v1_call { const char *name; uint32_t params_size; uint32_t flags; uint32_t ndesc; const struct vfmg_v1_desc *desc; };", ""]
    for i, (name, size, descs) in enumerate(structs):
        h.append("static const struct vfmg_v1_desc vfmg_v1_sdesc_%d[] = {%s};" % (
            i, ", ".join("{%d, %d, %d, %d, %du}" % (o, k, lw, a, lo) for o, k, a, lo, lw in descs) or "{0}"))
    h.append("static const struct vfmg_v1_struct vfmg_v1_structs[] = {")
    for i, (name, size, descs) in enumerate(structs):
        h.append("  {\"%s\", %d, %d, vfmg_v1_sdesc_%d}," % (name, size, len(descs), i))
    h.append("};")
    for c in calls:
        if c and c[4]:
            h.append("static const struct vfmg_v1_desc vfmg_v1_cdesc_%d[] = {%s};" % (
                c[0], ", ".join("{%d, %d, %d, %d, %du}" % (o, k, lw, a, lo) for o, k, a, lo, lw in c[4])))
    h.append("static const struct vfmg_v1_call vfmg_v1_calls[VFMG_V1_CALLS] = {")
    for c in calls:
        if not c:
            h.append("  {0, 0, VFMG_CF_FORBIDDEN, 0, 0},")
        else:
            h.append("  {\"%s\", %d, %d, %d, %s}," % (c[1], c[2], c[3], len(c[4]),
                                                    ("vfmg_v1_cdesc_%d" % c[0]) if c[4] else "0"))
    h.append("};")
    h.append("#define VFMG_CMD_NEXT_OFFSET %d" % next_offset)
    for name, off in region_offsets.items():
        h.append("#define VFMG_REGION_%s %d" % (name.upper(), off))
    h.append("#define VFMG_V1_FOREACH_CALL(X) " + " ".join("X(%d)" % i for i in range(len(calls))))
    h.append("struct vfmg_v1_cmd { uint32_t size; uint32_t ndesc; const struct vfmg_v1_desc *desc; };")
    for kind, table in commands.items():
        n = max(table) + 1
        for v, (st, size, descs) in sorted(table.items()):
            if descs:
                h.append("static const struct vfmg_v1_desc vfmg_v1_%s_%d[] = {%s};" % (
                    kind, v, ", ".join("{%d, %d, %d, %d, %du}" % (o, k, lw, a, lo) for o, k, a, lo, lw in descs)))
        h.append("#define VFMG_%s_CMDS %d" % (kind.upper(), n))
        h.append("static const struct vfmg_v1_cmd vfmg_v1_%s_cmds[VFMG_%s_CMDS] = {" % (kind, kind.upper()))
        for v in range(n):
            st, size, descs = table.get(v, (None, 0, []))
            h.append("  {%d, %d, %s}," % (size, len(descs), ("vfmg_v1_%s_%d" % (kind, v)) if descs else "0"))
        h.append("};")
    h += ["#endif", ""]
    (PROTO / "vfm_gpu_v1_tables.h").write_text("\n".join(h))

    # ---- Rust ----
    r = ["// Generated by gpu/proto/gen/gen_tables.py -- do not edit. SPDX-License-Identifier: MIT",
         "#![allow(dead_code)]", "",
         "pub const DIGEST: &str = \"%s\";" % digest, "pub const CALLS: usize = %d;" % len(calls),
         "pub const LEN_TEXTURE_REGION: u32 = 0x%X;" % LEN_TEXTURE_REGION,
         "pub const LEN_BY_DATA_TYPE: u32 = 0x%X;" % LEN_BY_DATA_TYPE]
    for k, i in KIND_ID.items():
        r.append("pub const K_%s: u8 = %d;" % (k, i))
    for f, v in FLAG.items():
        r.append("pub const CF_%s: u32 = %d;" % (f.upper(), v))
    for t, i in TYPE_ID.items():
        r.append("pub const TY_%s: u16 = %d;" % (t.upper(), i))
    r += ["", "#[derive(Clone, Copy, Debug)] pub struct Desc { pub offset: u32, pub kind: u8, pub len_width: u8, pub arg: u16, pub len_offset: u32 }",
          "#[derive(Clone, Copy, Debug)] pub struct Struct { pub name: &'static str, pub size: u32, pub desc: &'static [Desc] }",
          "#[derive(Clone, Copy, Debug)] pub struct Call { pub name: &'static str, pub params_size: u32, pub flags: u32, pub desc: &'static [Desc] }",
          ""]

    def rdesc(descs):
        return "&[%s]" % ", ".join("Desc { offset: %d, kind: %d, len_width: %d, arg: %d, len_offset: %d }" % (o, k, lw, a, lo)
                                   for o, k, a, lo, lw in descs)
    # enums validated by the executor (kind 0: value set, 1: flags, 2: pixel format)
    r.append("#[derive(Clone, Copy, Debug)] pub struct Enum { pub name: &'static str, pub kind: u8, pub values: &'static [u64] }")
    r.append("pub static ENUMS: &[Enum] = &[")
    for name, _ in sorted(enum_id.items(), key=lambda kv: kv[1]):
        kind = 1 if name in schema.FLAG_ENUMS else 2 if name in schema.PIXEL_ENUMS else 0
        r.append("    Enum { name: \"%s\", kind: %d, values: &[%s] }," % (
            name, kind, ", ".join(str(v) for v in sorted(set(enums[name]["values"])))))
    r.append("];")
    r.append("/// Bounds of RANGE fields (inclusive), by index.")
    r.append("pub static RANGES: &[(u64, u64)] = &[%s];" % ", ".join("(%d, %d)" % lh for lh in ranges))
    r.append("pub static STRUCTS: &[Struct] = &[")
    for name, size, descs in structs:
        r.append("    Struct { name: \"%s\", size: %d, desc: %s }," % (name, size, rdesc(descs)))
    r.append("];")
    r.append("pub static CALL_TABLE: [Call; CALLS] = [")
    for c in calls:
        if not c:
            r.append("    Call { name: \"\", params_size: 0, flags: CF_FORBIDDEN, desc: &[] },")
        else:
            r.append("    Call { name: \"%s\", params_size: %d, flags: %d, desc: %s }," % (c[1], c[2], c[3], rdesc(c[4])))
    r.append("];")
    r.append("pub const CMD_NEXT_OFFSET: usize = %d;" % next_offset)
    for name, off in region_offsets.items():
        r.append("pub const REGION_%s: usize = %d;" % (name.upper(), off))
    r.append("#[derive(Clone, Copy, Debug)] pub struct Cmd { pub name: &'static str, pub size: u32, pub desc: &'static [Desc] }")
    for kind, table in commands.items():
        n = max(table) + 1
        r.append("pub static %s_CMDS: [Cmd; %d] = [" % (kind.upper(), n))
        for v in range(n):
            st, size, descs = table.get(v, (None, 0, []))
            r.append("    Cmd { name: \"%s\", size: %d, desc: %s }," % (st or "", size, rdesc(descs)))
        r.append("];")
    r.append("/// Measured field offsets of params structs handled by hand-written host code.")
    r.append("pub mod off {")
    for st in sorted(named):
        if st not in layout:
            continue
        r.append("    pub const %s__SIZEOF: usize = %d;" % (st.upper(), layout[st]["size"]))
        for fname, o in sorted(layout[st]["offsets"].items()):
            r.append("    pub const %s__%s: usize = %d;" % (st.upper(), fname.upper(), o))
    r.append("}")
    r.append("")
    (PROTO / "src/v1_tables.rs").write_text("\n".join(r))

    n_sync = sum(1 for c in calls if c and c[3] & 1)
    print("tables: %d calls (%d sync), %d nested structs, commands %s, %d named structs, digest %s" % (
        len(calls), n_sync, len(structs), {k: len(v) for k, v in commands.items()}, len(named), digest[:16]))


if __name__ == "__main__":
    main()
