//! L1 layout test: every wire struct has the same size and field offsets in
//! the canonical C header (`vfm_gpu_proto.h`, compiled with the system C
//! compiler) and in the Rust mirror.
//!
//! SPDX-License-Identifier: MIT
use std::collections::BTreeMap;
use std::mem::{offset_of, size_of};
use std::path::PathBuf;
use std::process::Command;
use vfm_gpu_proto::*;

macro_rules! table {
    ($( $rust:ident => $c:literal { $($field:ident),* $(,)? } )*) => {{
        let mut rust = BTreeMap::new();
        let mut c_lines = Vec::new();
        $(
            rust.insert(format!("{}", $c), size_of::<$rust>());
            c_lines.push(format!("P(\"{}\", sizeof(struct {}));", $c, $c));
            $(
                rust.insert(format!("{}.{}", $c, stringify!($field)), offset_of!($rust, $field));
                c_lines.push(format!("P(\"{}.{}\", offsetof(struct {}, {}));", $c, stringify!($field), $c, stringify!($field)));
            )*
        )*
        (rust, c_lines)
    }};
}

#[test]
fn c_and_rust_layouts_match() {
    let (rust, c_lines) = table! {
        Header => "vfmg_header" { magic, proto_major, proto_minor, ring_bytes, slot_count, slot_data_bytes, event_slots, client_features, reserved }
        RingCtrl => "vfmg_ring_ctrl" { head, tail, host_idle }
        ReplySlot => "vfmg_reply_slot" { done_seq, status, out_len, waiting, data }
        ErrorRecord => "vfmg_error_record" { sticky_status, context_lost, failing_seq, failing_opcode, error_count }
        Msg => "vfmg_msg" { size, opcode, flags, seq, reply_slot, reserved }
        MemRef => "vfmg_mem_ref" { arena, offset, length }
        Hello => "vfmg_hello" { proto_major, proto_minor, client_features }
        HelloReply => "vfmg_hello_reply" { proto_major, proto_minor, caps_offset, features }
        ArenaRegister => "vfmg_arena_register" { arena, blob, size }
        NewCommandQueue => "vfmg_new_command_queue" { handle, max_command_buffers }
        NewBuffer => "vfmg_new_buffer" { handle, length, storage, memory }
        NewTexture => "vfmg_new_texture" { handle, pixel_format, width, height, usage, storage }
        NewLibrary => "vfmg_new_library" { handle, kind, code }
        NewFunction => "vfmg_new_function" { handle, library, name_len }
        NewRenderPipeline => "vfmg_new_render_pipeline" { handle, vertex_function, fragment_function, color_formats, depth_format, sample_count }
        NewSharedEvent => "vfmg_new_shared_event" { handle, mirror_slot }
        CommandBuffer => "vfmg_command_buffer" { handle, queue }
        ColorAttachment => "vfmg_color_attachment" { texture, load_action, store_action, clear }
        RenderEncoder => "vfmg_render_encoder" { handle, command_buffer, color }
        RenderEncode => "vfmg_render_encode" { encoder, record_count, record_bytes }
        EncodeSignalEvent => "vfmg_encode_signal_event" { command_buffer, event, value }
        WaitEvent => "vfmg_wait_event" { event, value, timeout_ns }
        TextureRead => "vfmg_texture_read" { texture, x, y, width, height, bytes_per_row, destination }
        Rec => "vfmg_rec" { reserved }
        RecSetPipeline => "vfmg_rec_set_pipeline" { rec, pipeline }
        RecSetVertexBuffer => "vfmg_rec_set_vertex_buffer" { rec, buffer, offset, index }
        RecSetVertexBytes => "vfmg_rec_set_vertex_bytes" { rec, index, length }
        RecSetViewport => "vfmg_rec_set_viewport" { rec, origin_x, origin_y, width, height, znear, zfar }
        RecDraw => "vfmg_rec_draw" { rec, primitive, instance_count, vertex_start, vertex_count, base_instance }
        VgpuCmd => "vfmg_vgpu_cmd" { index, value, reserved }
        Caps => "vfmg_caps" { magic, size, macos_major, unified_memory, gpu_families, registry_id, max_buffer_length, recommended_working_set, argument_buffers_tier, device_name, reserved }
    };
    // Constants that both sides derive.
    let mut rust = rust;
    rust.insert("VFMG_OFF_CAPS".into(), OFF_CAPS);
    rust.insert("VFMG_OFF_EVENTS".into(), OFF_EVENTS);

    let dir = PathBuf::from(env!("CARGO_TARGET_TMPDIR"));
    let src = dir.join("layout.c");
    let exe = dir.join("layout");
    let mut c = String::from(
        "#include <stdio.h>\n#include \"vfm_gpu_proto.h\"\n#define P(n, v) printf(\"%s %zu\\n\", n, (size_t)(v))\nint main(void) {\n",
    );
    for line in &c_lines {
        c.push_str(line);
        c.push('\n');
    }
    c.push_str("P(\"VFMG_OFF_CAPS\", VFMG_OFF_CAPS);\nP(\"VFMG_OFF_EVENTS\", VFMG_OFF_EVENTS);\nreturn 0;\n}\n");
    std::fs::write(&src, c).unwrap();
    let include = PathBuf::from(env!("CARGO_MANIFEST_DIR"));
    let status = Command::new("cc")
        .args(["-std=c11", "-Wall", "-Werror", "-o"])
        .arg(&exe)
        .arg(&src)
        .arg(format!("-I{}", include.display()))
        .status()
        .expect("C compiler");
    assert!(status.success(), "C layout program failed to compile");
    let out = Command::new(&exe).output().unwrap();
    let c_values: BTreeMap<String, usize> = String::from_utf8(out.stdout)
        .unwrap()
        .lines()
        .map(|l| {
            let (k, v) = l.rsplit_once(' ').unwrap();
            (k.to_string(), v.parse().unwrap())
        })
        .collect();
    assert_eq!(c_values.len(), rust.len());
    let mismatches: Vec<_> = rust
        .iter()
        .filter(|(k, v)| c_values.get(*k) != Some(v))
        .map(|(k, v)| format!("{k}: rust {v}, c {:?}", c_values.get(k)))
        .collect();
    assert!(mismatches.is_empty(), "layout mismatches:\n{}", mismatches.join("\n"));
    println!("{} sizes/offsets checked", rust.len());
}

#[test]
fn handle_encoding_roundtrips() {
    let h = handle_make(Type::Buffer as u8, 0x12_3456, 0xdead_beef);
    assert_eq!(handle_type(h), Type::Buffer as u8);
    assert_eq!(handle_gen(h), 0x12_3456);
    assert_eq!(handle_index(h), 0xdead_beef);
}
