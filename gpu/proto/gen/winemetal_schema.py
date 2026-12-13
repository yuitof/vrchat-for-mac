#!/usr/bin/env python3
"""Protocol v1 schema for DXMT's winemetal unix calls (docs/m10-dxmt-integration.md).

Classifies every field of every unix call's params struct, and of every nested
struct reached through a pointer, as one of:

    ("value",)                         copied after enum/range checks
    ("handle_in", TYPE | "any")        guest handle -> host object (type checked)
    ("handle_out", TYPE)               client-assigned handle, host registers result
    ("ptr_in", STRUCT)                 one input struct, copied in
    ("ptr_inout", STRUCT)              one struct copied in and back out
    ("ptr_out", STRUCT)                one struct copied back out
    ("bytes_in", LEN_FIELD | int)      byte buffer, length from a field or constant
    ("bytes_out", LEN_FIELD | int)
    ("string_in", MAX)                 NUL-terminated UTF-8, bounded
    ("handle_array_in", TYPE, COUNT_FIELD)
    ("struct_array_in", STRUCT, COUNT_FIELD)
    ("arena_memory", LEN_FIELD)        WMTBufferInfo.memory: shared arena range
    ("cmd_list", "render"|"compute"|"blit")
    ("value_out",)                     written by the host only
    ("host_impl",)                     the whole call is implemented by the host
    ("forbidden",)                     the whole call is rejected

`check()` verifies that every field of the extracted interface
(gpu/proto/winemetal_calls.json) is classified; the generators refuse to run
otherwise, so a DXMT update cannot silently add an unvalidated field.

SPDX-License-Identifier: MIT
"""
import json
import re
import sys
from pathlib import Path

HERE = Path(__file__).resolve().parent
CALLS_JSON = HERE.parent / "winemetal_calls.json"

# Object types the host tracks (extends the PoC's handle types).
TYPES = [
    "Device", "Array", "String", "Queue", "CommandBuffer", "BlitEncoder", "ComputeEncoder",
    "RenderEncoder", "Buffer", "Texture", "Sampler", "DepthStencil", "Library", "Function",
    "ComputePipeline", "RenderPipeline", "SharedEvent", "Event", "Fence", "Heap", "ResidencySet",
    "BinaryArchive", "IndirectCommandBuffer", "CounterSampleBuffer", "AutoreleasePool", "Error",
    "LogContainer", "DispatchData", "CacheReader", "CacheWriter", "TemporalScaler", "SpatialScaler",
    "Layer", "View", "Drawable", "CaptureManager", "HUD", "EventListener",
    "SM50Shader", "SM50Bitcode", "SM50Error",
]

# Receiver type from the unix function's class prefix.
PREFIX_TYPE = {
    "NSArray": "Array", "NSString": "String", "MTLDevice": "Device", "MTLCommandQueue": "Queue",
    "MTLCommandBuffer": "CommandBuffer", "MTLBlitCommandEncoder": "BlitEncoder",
    "MTLComputeCommandEncoder": "ComputeEncoder", "MTLRenderCommandEncoder": "RenderEncoder",
    "MTLCommandEncoder": "AnyEncoder", "MTLBuffer": "Buffer", "MTLTexture": "Texture",
    "MTLLibrary": "Library", "MTLSharedEvent": "SharedEvent", "MTLHeap": "Heap",
    "MTLResidencySet": "ResidencySet", "MTLBinaryArchive": "BinaryArchive",
    "MTLCounterSampleBuffer": "CounterSampleBuffer", "MTLLogContainer": "LogContainer",
    "MTLCaptureManager": "CaptureManager", "MetalLayer": "Layer", "MetalDrawable": "Drawable",
    "CacheReader": "CacheReader", "CacheWriter": "CacheWriter", "SharedEventListener": "EventListener",
    "DeveloperHUDProperties": "HUD",
}

# Result type of creating calls (unix function -> type of `ret`).
CREATES = {
    "_NSArray_object": "Device", "_MTLCopyAllDevices": "Array", "_MTLDevice_name": "String",
    "_MTLDevice_newCommandQueue": "Queue", "_NSAutoreleasePool_alloc_init": "AutoreleasePool",
    "_MTLCommandQueue_commandBuffer": "CommandBuffer", "_MTLDevice_newSharedEvent": "SharedEvent",
    "_MTLDevice_newBuffer": "Buffer", "_MTLDevice_newSamplerState": "Sampler",
    "_MTLDevice_newDepthStencilState": "DepthStencil", "_MTLDevice_newTexture": "Texture",
    "_MTLBuffer_newTexture": "Texture", "_MTLTexture_newTextureView": "Texture",
    "_MTLLibrary_newFunction": "Function", "_NSObject_description": "String",
    "_MTLCommandBuffer_blitCommandEncoder": "BlitEncoder",
    "_MTLCommandBuffer_computeCommandEncoder": "ComputeEncoder",
    "_MTLCommandBuffer_renderCommandEncoder": "RenderEncoder",
    "_MTLDevice_newTemporalScaler": "TemporalScaler", "_MTLDevice_newSpatialScaler": "SpatialScaler",
    "_NSString_string": "String", "_NSString_alloc_init": "String", "_MetalDrawable_texture": "Texture",
    "_MetalLayer_nextDrawable": "Drawable", "_MTLCommandBuffer_error": "Error",
    "_MTLCommandBuffer_logs": "LogContainer", "_MTLLibrary_newFunctionWithConstants": "Function",
    "_MTLDevice_newFence": "Fence", "_MTLDevice_newEvent": "Event",
    "_SharedEventListener_create": "EventListener", "_MTLDevice_newBinaryArchive": "BinaryArchive",
    "_DispatchData_alloc_init": "DispatchData", "_CacheReader_alloc_init": "CacheReader",
    "_CacheWriter_alloc_init": "CacheWriter", "_CacheReader_get": "DispatchData",
    "_MTLDevice_newSharedTexture": "Texture", "_MTLDevice_newResidencySet": "ResidencySet",
    "_MTLDevice_newHeap": "Heap", "_MTLHeap_newBuffer": "Buffer", "_MTLHeap_newTexture": "Texture",
    "_MTLDevice_newIndirectCommandBuffer": "IndirectCommandBuffer",
    "_MTLCounterSampleBuffer_newTimestampBuffer": "CounterSampleBuffer",
    "_MTLCommandBuffer_blitCommandEncoderWithSampleBuffers": "BlitEncoder",
    "_MTLDevice_newLibraryWithSource": "Library", "_MTLDevice_newLibrary": "Library",
    "_MTLDevice_newComputePipelineState": "ComputePipeline",
    "_MTLDevice_newRenderPipelineState": "RenderPipeline",
    "_MTLDevice_newMeshRenderPipelineState": "RenderPipeline",
    "_MTLDevice_newTileRenderPipelineState": "RenderPipeline",
    "_MTLCaptureManager_sharedCaptureManager": "CaptureManager",
    "_DeveloperHUDProperties_instance": "HUD", "_CreateMetalViewFromHWND": "View",
}

# Calls the host implements itself (presentation, OS integration) or rejects.
HOST_IMPL = {
    # the host creates the window and its CAMetalLayer (no Wine Mac driver on the host)
    "_CreateMetalViewFromHWND", "_ReleaseMetalView", "_MTLSharedEvent_setWin32EventAtValue",
    "_SharedEventListener_create", "_SharedEventListener_start", "_SharedEventListener_destroy",
    "_WMTGetOSVersion",
    "_CacheReader_alloc_init", "_CacheWriter_alloc_init",
    # shader debug logs are not offered (no MTLLogState): the client answers nil itself
    "_MTLCommandBuffer_logs",
    "_DeveloperHUDProperties_instance", "_DeveloperHUDProperties_addLabel",
    "_DeveloperHUDProperties_updateLabel", "_DeveloperHUDProperties_remove",
    # guest autorelease pools would interleave out of order on the executor thread;
    # the executor drains its own pool per batch and keeps table objects retained
    "_NSAutoreleasePool_alloc_init",
    # writes unretained Objective-C objects into a guest array (diagnostic shader logs):
    # the host reports no entries rather than exposing object references
    "_MTLLogContainer_enumerate",
}
FORBIDDEN = {
    "_MTLDevice_newSharedTexture",  # cross-process sharing by Mach port; revisit if D3D11 shared resources matter
    "_WMTBootstrapRegister", "_WMTBootstrapLookUp", "_MTLSharedEvent_createMachPort",
    "_MTLDevice_newSharedEventWithMachPort", "_WMTSetMetalShaderCachePath",
    "_MTLCaptureManager_startCapture", "_MTLCaptureManager_stopCapture",
}

# Creations that may be sent asynchronously (the client assumes success): hot
# paths whose result is never nil for valid arguments. Every other call with
# a handle output is synchronous, because a nil result (or a nil NSError) is
# an ordinary outcome the guest checks for.
ASYNC_CREATES = {
    "_MTLCommandQueue_commandBuffer", "_MTLCommandBuffer_blitCommandEncoder",
    "_MTLCommandBuffer_computeCommandEncoder", "_MTLCommandBuffer_renderCommandEncoder",
    "_MTLTexture_newTextureView", "_MTLDevice_newFence", "_MTLDevice_newEvent",
    "_MTLDevice_newSamplerState", "_MTLDevice_newDepthStencilState",
}

# Typed handles where the params struct uses a generic field name (check() rejects
# "any"); merged field by field into CALL_FIELDS.
_TYPED_HANDLES = {
    "_NSString_getCString": {"str": ("handle_in", "String")},
    "_MTLCommandBuffer_encodeSignalEvent": {"arg0": ("handle_in", "AnyEvent")},
    "_MTLCommandBuffer_encodeWaitForEvent": {"arg0": ("handle_in", "AnyEvent")},
    "_MTLDevice_newLibrary": {"data": ("handle_in", "DispatchData")},
    "_MTLCommandEncoder_setLabel": {"arg": ("handle_in", "String")},
    "_CacheReader_get": {"cache": ("handle_in_opt", "CacheReader"), "key": ("bytes_in", "key_length")},  # nil: no cache yet
    "_CacheWriter_set": {"cache": ("handle_in_opt", "CacheWriter"), "key": ("bytes_in", "key_length"),
                         "value_data": ("handle_in", "DispatchData")},
    "_MTLCounterSampleBuffer_resolveCounterRange": {"sample_buffer": ("handle_in", "CounterSampleBuffer")},
    "_MTLResidencySet_addAllocations": {"set": ("handle_in", "ResidencySet"),
                                        "allocations": ("handle_array_in", "Allocation", "count")},
    "_MTLResidencySet_removeAllocations": {"set": ("handle_in", "ResidencySet"),
                                           "allocations": ("handle_array_in", "Allocation", "count")},
    "_MTLCommandQueue_addResidencySet": {"arg": ("handle_in", "ResidencySet")},
    "_MTLHeap_newBuffer": {"heap": ("handle_in", "Heap")},
    "_MTLHeap_newTexture": {"heap": ("handle_in", "Heap")},
    "_MTLCommandBuffer_encodeTemporalScale": {
        "scaler": ("handle_in", "TemporalScaler"), "color": ("handle_in", "Texture"),
        "output": ("handle_in", "Texture"), "depth": ("handle_in_opt", "Texture"),
        "motion": ("handle_in_opt", "Texture"), "exposure": ("handle_in_opt", "Texture"),
        "fence": ("handle_in_opt", "Fence")},
    "_MTLCommandBuffer_encodeSpatialScale": {
        "scaler": ("handle_in", "SpatialScaler"), "color": ("handle_in", "Texture"),
        "output": ("handle_in", "Texture"), "fence": ("handle_in_opt", "Fence")},
}

# Display queries: values only (CGDirectDisplayIDs, colour data). UpdateDisplaySetting
# changes DXMT's own per-process HDR state, not the host display.
_TYPED_HANDLES.update({
    "_WMTGetPrimaryDisplayId": {"ret": ("value_out",)},
    "_WMTGetSecondaryDisplayId": {"ret": ("value_out",)},
    "_WMTGetDisplayDescription": {"handle": ("value",), "arg": ("ptr_out", "WMTDisplayDescription")},
    "_WMTQueryDisplaySetting": {"hdr_metadata": ("ptr_out", "WMTHDRMetadata")},
    "_WMTUpdateDisplaySetting": {"hdr_metadata": ("ptr_in", "WMTHDRMetadata")},
})

# Presentation on the host's CAMetalLayer: DXMT's own layer/drawable functions.
# getProps reports the layer's device as 0 (a host object never reaches the guest).
_TYPED_HANDLES.update({
    "_MetalLayer_setProps": {"arg": ("ptr_in", "WMTLayerProps")},
    "_MetalLayer_getProps": {"arg": ("ptr_out", "WMTLayerProps")},
    "_MetalLayer_setColorSpace": {"arg": ("value",)},
    "_MetalLayer_getEDRValue": {"arg": ("ptr_out", "WMTEDRValue")},
    "_MTLCommandBuffer_presentDrawable": {"arg": ("handle_in", "Drawable")},
    "_MTLCommandBuffer_presentDrawableAfterMinimumDuration": {"arg0": ("handle_in", "Drawable")},
    "_WMTQueryDisplaySettingForLayer": {"layer": ("handle_in", "Layer"),
                                         "hdr_metadata": ("ptr_out", "WMTHDRMetadata")},
    "_CGColorSpace_checkColorSpaceSupported": {"handle": ("enum", "WMTColorSpace")},
})

# Enum fields are validated by the executor before DXMT sees them: Metal aborts the
# process on an invalid enum ("failed assertion"), found by the fuzzer (F2).
# Value enums: the value must be an enumerator. Flag enums: only defined bits.
# WMTPixelFormat: a base format plus DXMT's swizzle bits (values >= 1 << 12).
FLAG_ENUMS = {"WMTResourceOptions", "WMTResourceUsage", "WMTRenderStages", "WMTBarrierScope",
              "MTL_SM50_SHADER_ARGUMENT_FLAG", "SM50_SHADER_FLAG"}
PIXEL_ENUMS = {"WMTPixelFormat"}
# record types are checked by the command tables; airconv enums never reach the host
ENUM_SKIP = {"WMTBlitCommandType", "WMTComputeCommandType", "WMTRenderCommandType",
             "SM50_SHADER_COMPILATION_ARGUMENT_TYPE"}


def enum_of(field):
    """('enum', name) for a validated enum field (not a bit-field), else None."""
    ty = field["type"]
    if not ty.startswith("enum ") or ":" in ty or ":" in field["name"] or field["array"]:
        return None
    name = ty[5:].strip()
    return None if name in ENUM_SKIP else ("enum", name)


# Plain integer fields that DXMT's unix side uses as Metal enums (check(): enum-cast
# audit). Synthetic enums are value sets defined here, for fields whose valid range
# is narrower than any DXMT enum (found by the F2 fuzzer):
#  - CStringEncoding: initWithCString traps in CoreFoundation on 16/32-bit encodings
#    (it scans for a single NUL byte); only 8-bit encodings are meaningful there.
#  - CStringOutEncoding: getCString also takes UTF-16/32 (DXGI asks for UTF-16
#    adapter names); tested not to trap. Its overrun bug is handled by the executor
#    (widen_cstring_out).
#  - LinearPixelFormat: minimumLinearTextureAlignmentForPixelFormat asserts on
#    Invalid and on formats without a linear layout (compressed, depth/stencil).
_LINEAR = [1, 10, 11, 12, 13, 14, 20, 22, 23, 24, 25, 30, 31, 32, 33, 34, 40, 41, 42, 43, 53, 54, 55, 60, 62, 63, 64,
           65, 70, 71, 72, 73, 74, 80, 81, 90, 91, 92, 93, 94, 103, 104, 105, 110, 112, 113, 114, 115, 123, 124, 125]
SYNTHETIC_ENUMS = {
    "CStringEncoding": {"size": 8, "values": [1, 4, 5, 9, 11, 12, 13, 14, 15, 30]},
    "CStringOutEncoding": {"size": 8, "values": [1, 4, 5, 9, 10, 11, 12, 13, 14, 15, 30, 0x8c000100, 0x90000100,
                                                 0x94000100, 0x98000100, 0x9c000100]},
    "LinearPixelFormat": {"size": 8, "values": _LINEAR},
}
# casts that are safe without validation (the callee checks the value itself)
ENUM_CAST_OK = {("_MTLDevice_supportsFamily", "arg")}   # unknown families: NO, no assertion
for _call, _fields in {
    "_MTLDevice_minimumLinearTextureAlignmentForPixelFormat": {"arg": ("enum", "LinearPixelFormat")},
    "_NSString_lengthOfBytesUsingEncoding": {"arg": ("enum", "WMTStringEncoding")},
    # max_count: Metal's limit on commands per indirect command buffer (more faults in Metal: F2)
    "_MTLDevice_newIndirectCommandBuffer": {"options": ("enum", "WMTResourceOptions"),
                                            "max_count": ("range", 1, 16384)},
    "_NSString_string": {"encoding": ("enum", "CStringEncoding")},
    "_NSString_alloc_init": {"encoding": ("enum", "CStringEncoding")},
    "_NSString_getCString": {"encoding": ("enum", "CStringOutEncoding")},
    # numeric bounds Metal asserts on, or that make it allocate without limit (F2)
    "_MTLDevice_newCommandQueue": {"arg": ("range", 1, 64)},
    "_MTLDevice_newResidencySet": {"init_capacity": ("range", 0, 1 << 20)},
}.items():
    _TYPED_HANDLES.setdefault(_call, {}).update(_fields)   # field by field

# The only calls that may take a handle of any (Objective-C) type.
ANY_HANDLE_OK = {"_NSObject_retain", "_NSObject_release", "_NSObject_description"}

# Calls with hand-written marshalling on both sides (protocol v1 "special"):
#  - DispatchData_alloc_init: bytes (compiled AIR from the guest) copied by the host.
#  - blocking waits: deferred replies.
#  - encodeCommands: wmtcmd_* linked lists flattened into records (cmd_list).
#  - binary archives: guest URLs replaced by host-chosen cache paths.
SPECIAL = {
    # blocking waits: answered later (deferred reply) so the executor never blocks
    "_MTLCommandBuffer_waitUntilCompleted", "_MTLSharedEvent_waitUntilSignaledValue",
    "_DispatchData_alloc_init",
    "_MTLBlitCommandEncoder_encodeCommands", "_MTLComputeCommandEncoder_encodeCommands",
    "_MTLRenderCommandEncoder_encodeCommands",
    "_MTLDevice_newBinaryArchive", "_MTLBinaryArchive_serialize",
}

# Calls the client answers itself, in the guest; the host refuses them (ADR-0014).
# Shader translation (DXMT's airconv: DXBC -> Metal AIR) runs in vfm-airconv, a native
# helper next to the game, so the Mac never parses shader bytecode; only the finished
# AIR reaches it, through DispatchData_alloc_init and newLibrary.
GUEST_LOCAL = {
    "thunk_SM50Initialize", "thunk_SM50Destroy", "thunk_SM50Compile", "thunk_SM50GetCompiledBitcode",
    "thunk_SM50DestroyBitcode", "thunk_SM50GetErrorMessage", "thunk_SM50FreeError",
    "thunk_SM50CompileGeometryPipelineVertex", "thunk_SM50CompileGeometryPipelineGeometry",
    "thunk_SM50CompileTessellationPipelineHull", "thunk_SM50CompileTessellationPipelineDomain",
    "thunk_SM50GetArgumentsInfo",
}

# Per-call pointer annotations (call -> field -> kind), from the unix-side code
# of DXMT v0.81 (src/winemetal/unix/winemetal_unix.c, unix/cache.c).
CALL_FIELDS = {
    "_NSString_getCString": {"buffer_ptr": ("bytes_out", "max_length")},
    "_MTLDevice_newBuffer": {"info": ("ptr_inout", "WMTBufferInfo")},
    "_MTLDevice_newSamplerState": {"info": ("ptr_inout", "WMTSamplerInfo")},
    "_MTLDevice_newDepthStencilState": {"info": ("ptr_in", "WMTDepthStencilInfo")},
    "_MTLDevice_newTexture": {"info": ("ptr_inout", "WMTTextureInfo")},
    "_MTLBuffer_newTexture": {"info": ("ptr_inout", "WMTTextureInfo")},
    "_MTLDevice_newComputePipelineState": {"info": ("ptr_in", "WMTComputePipelineInfo")},
    "_MTLDevice_newRenderPipelineState": {"info": ("ptr_in", "WMTRenderPipelineInfo")},
    "_MTLDevice_newMeshRenderPipelineState": {"info": ("ptr_in", "WMTMeshRenderPipelineInfo")},
    "_MTLDevice_newTileRenderPipelineState": {"info": ("ptr_in", "WMTTileRenderPipelineInfo")},
    "_MTLTexture_replaceRegion": {"data": ("bytes_in", "texture_region")},
    "_MTLTexture_getBytes": {"data": ("bytes_out", "texture_region")},
    "_MTLDevice_newTemporalScaler": {"info": ("ptr_in", "WMTFXTemporalScalerInfo")},
    "_MTLDevice_newSpatialScaler": {"info": ("ptr_in", "WMTFXSpatialScalerInfo")},
    "_MTLCommandBuffer_encodeTemporalScale": {"props": ("ptr_in", "WMTFXTemporalScalerProps")},
    "_NSString_string": {"buffer_ptr": ("string_in", 4096)},
    # pointers carried in uint64_t fields (found by check()'s unix-side cast audit)
    "_MTLLibrary_newFunction": {"arg": ("string_in", 1024)},
    "_CacheReader_get": {"key": ("bytes_in", "key_length")},
    "_CacheWriter_set": {"key": ("bytes_in", "key_length")},
    "_MTLResidencySet_addAllocations": {"allocations": ("handle_array_in", "Allocation", "count")},
    "_MTLResidencySet_removeAllocations": {"allocations": ("handle_array_in", "Allocation", "count")},
    "_MTLCommandBuffer_renderCommandEncoder": {"arg": ("ptr_in", "WMTRenderPassInfo")},
    "_NSString_alloc_init": {"buffer_ptr": ("string_in", 4096)},
    "_MTLLibrary_newFunctionWithConstants": {"name": ("string_in", 256),
                                             "constants": ("struct_array_in", "WMTFunctionConstant", "num_constants")},
    "_MTLBuffer_updateContents": {"data": ("bytes_in", "length")},
    "_MTLCounterSampleBuffer_resolveCounterRange": {"data_out": ("bytes_out", "data_length")},
    "_MTLCommandBuffer_blitCommandEncoderWithSampleBuffers": {
        "attachments": ("struct_array_in", "WMTSampleBufferAttachmentInfo", "num_attachments")},
    "_MTLDevice_newHeap": {"info": ("ptr_in", "WMTHeapInfo")},
    "_MTLDevice_heapTextureSizeAndAlign": {"info": ("ptr_in", "WMTTextureInfo")},
    "_MTLHeap_newBuffer": {"info": ("ptr_inout", "WMTBufferInfo")},
    "_MTLHeap_newTexture": {"info": ("ptr_inout", "WMTTextureInfo")},
    "_MTLDevice_newIndirectCommandBuffer": {"info": ("ptr_inout", "WMTIndirectCommandBufferInfo")},
    "_MTLDevice_newLibraryWithSource": {"source": ("bytes_in", "length")},
}

# Nested struct annotations (struct -> field -> kind); fields not listed are values.
for _call, _fields in _TYPED_HANDLES.items():
    CALL_FIELDS.setdefault(_call, {}).update(_fields)

STRUCT_FIELDS = {
    "WMTBufferInfo": {"memory": ("arena_memory", "length"), "gpu_address": ("value_out",)},
    "WMTTextureInfo": {"mach_port": ("must_be_zero",), "gpu_resource_id": ("value_out",)},
    "WMTSamplerInfo": {"gpu_resource_id": ("value_out",)},
    "WMTRenderPipelineInfo": {
        # nil fragment function: depth-only / rasterization-disabled pipelines
        "vertex_function": ("handle_in", "Function"), "fragment_function": ("handle_in_opt", "Function"),
        "binary_archive_for_serialization": ("handle_in_opt", "BinaryArchive"),
        "binary_archives_for_lookup": ("handle_array_in", "BinaryArchive", "num_binary_archives_for_lookup")},
    "WMTMeshRenderPipelineInfo": {
        "object_function": ("handle_in_opt", "Function"), "mesh_function": ("handle_in", "Function"),
        "fragment_function": ("handle_in_opt", "Function"),
        "binary_archive_for_serialization": ("handle_in_opt", "BinaryArchive"),
        "binary_archives_for_lookup": ("handle_array_in", "BinaryArchive", "num_binary_archives_for_lookup")},
    "WMTComputePipelineInfo": {
        "compute_function": ("handle_in", "Function"),
        "binary_archive_for_serialization": ("handle_in_opt", "BinaryArchive"),
        "binary_archives_for_lookup": ("handle_array_in", "BinaryArchive", "num_binary_archives_for_lookup")},
    "WMTTileRenderPipelineInfo": {
        "tile_function": ("handle_in", "Function"),
        "binary_archive_for_serialization": ("handle_in_opt", "BinaryArchive"),
        "binary_archives_for_lookup": ("handle_array_in", "BinaryArchive", "num_binary_archives_for_lookup")},
    "WMTFunctionConstant": {"data": ("bytes_in", "by_data_type")},
    "WMTSampleBufferAttachmentInfo": {"sample_buffer": ("handle_in", "CounterSampleBuffer")},
    "WMTLayerProps": {"device": ("handle_in", "Device")},
    # embedded in WMTRenderPassInfo (colors[8], depth, stencil): expanded by the generator
    "WMTRenderPassInfo": {"visibility_buffer": ("handle_in_opt", "Buffer")},
    "WMTColorAttachmentInfo": {"texture": ("handle_in_opt", "Texture"), "resolve_texture": ("handle_in_opt", "Texture")},
    "WMTDepthAttachmentInfo": {"texture": ("handle_in_opt", "Texture")},
    "WMTStencilAttachmentInfo": {"texture": ("handle_in_opt", "Texture")},
}


# Command record handle fields (wmtcmd_*): field name -> type, per encoder kind.
CMD_HANDLE_TYPES = {
    "buffer": "Buffer", "index_buffer": "Buffer", "dst_buffer": "Buffer", "indirect_args_buffer": "Buffer",
    "dispatch_args_buffer": "Buffer", "imm_draw_arguments": "Buffer",
    "texture": "Texture", "fence": "Fence", "sample_buffer": "CounterSampleBuffer",
    "indirect_command_buffer": "IndirectCommandBuffer", "resource": "Allocation",
    "dsso": "DepthStencil", "depth_stencil_state": "DepthStencil",
}
CMD_PSO_TYPE = {"render": "RenderPipeline", "compute": "ComputePipeline"}
# Command record pointer fields: field -> (kind, element bytes or length field, count field)
CMD_POINTERS = {
    "bytes": ("bytes_in", "length"),
    "viewports": ("struct_array_in", "WMTViewport", "viewport_count"),
    "scissor_rects": ("struct_array_in", "WMTScissorRect", "rect_count"),
}


# Command record values Metal indexes fixed tables with, or copies by, on the CPU
# (out of range: SIGSEGV/SIGBUS or an abort in the executor, tested on macOS 26):
# binding indices (31 buffers, 128 textures per stage), inline bytes (4 KiB),
# viewport and scissor counts (16).
CMD_RANGES = {
    "index": lambda struct: (0, 127) if struct.endswith("settexture") else (0, 30),
    "length": lambda struct: (0, 4096) if struct.endswith("setbytes") else None,
    "viewport_count": lambda struct: (1, 16),
    "rect_count": lambda struct: (1, 16),
}


def cmd_field_kind(kind, struct, field):
    """Classification of one field of a wmtcmd record."""
    if field["name"] == "next":
        return ("next",)
    r = CMD_RANGES.get(field["name"])
    if r and r(struct):
        return ("range",) + r(struct)
    if "obj_handle_t" in field["type"]:
        n = field["name"]
        if n == "pso":
            return ("handle_in", CMD_PSO_TYPE[kind])
        if n in ("src", "dst"):
            m = re.search(r"copy_from_(buffer|texture)_to_(buffer|texture)", struct)
            if m:
                return ("handle_in", (m.group(1) if n == "src" else m.group(2)).capitalize())
            if "copy_texture" in struct:
                return ("handle_in", "Texture")
            return ("?",)
        # binding commands may unbind (nil is valid for Metal's set*Buffer/Texture/...)
        kind_ = "handle_in_opt" if re.search(r"_set(?!pso)", struct) else "handle_in"
        return (kind_, CMD_HANDLE_TYPES.get(n, "?"))
    if "MemoryPointer" in field["type"] or "*" in field["type"]:
        return CMD_POINTERS.get(field["name"], ("?",))
    return enum_of(field) or ("value",)


# +1 results despite their names (DXMT's unix side creates them):
# CacheReader_get returns dispatch_data_create(...) (unix/cache.c).
OWNED_EXCEPTIONS = {"_CacheReader_get"}


def returns_owned(unix_fn):
    """Cocoa naming: new*/alloc*/copy* results are +1 objects the caller owns;
    everything else is autoreleased (alive until the caller's pool drains)."""
    if unix_fn in OWNED_EXCEPTIONS:
        return True
    n = unix_fn.lstrip("_")
    method = n.split("_", 1)[1] if "_" in n else n
    return method.startswith(("new", "alloc", "copy")) or "Copy" in method


def load():
    return json.loads(CALLS_JSON.read_text())


def receiver_type(unix_fn):
    name = unix_fn.lstrip("_")
    if name.startswith("thunk_SM50"):
        return None
    prefix = name.split("_", 1)[0]
    return PREFIX_TYPE.get(prefix, "any")


def classify(call, use, structs):
    """Return {field: kind} for one call, or None for host/forbidden calls."""
    fn = call["unix_function"]
    if fn in HOST_IMPL:
        return {"*": ("host_impl",)}
    if fn in FORBIDDEN:
        return {"*": ("forbidden",)}
    if fn in SPECIAL:
        return {"*": ("special",)}
    if fn in GUEST_LOCAL:
        return {"*": ("local",)}
    explicit = CALL_FIELDS.get(fn, {})
    out = {}
    ptype = use["params_type"]
    fields = structs.get(ptype, []) if ptype else [{"type": "obj_handle_t", "name": "obj", "array": ""}]
    for f in fields:
        name, ty = f["name"], f["type"]
        if name in explicit:
            out[name] = explicit[name]
        elif "obj_handle_t" in ty and not f["array"]:
            if name in use["read_back"] and name not in use["written"]:
                # an NSError returned beside the created object
                out[name] = ("handle_out", "Error" if name == "ret_error" else CREATES.get(fn, "?"))
            else:
                out[name] = ("handle_in", receiver_type(fn) if name in ("handle", "obj", "device", "queue",
                             "cmdbuf", "encoder", "texture", "buffer", "library", "event") else "any")
        elif "MemoryPointer" in ty or "*" in ty or name.endswith("_ptr"):
            out[name] = ("?",)
        elif name in use["read_back"] and name not in use["written"]:
            out[name] = ("value_out",)
        elif enum_of(f):
            out[name] = enum_of(f)
        else:
            out[name] = ("value",)
    return out


def check(verbose=True):
    data = load()
    missing = []
    for call in data["calls"]:
        if call["unix_function"] == "NULL":
            continue
        for use in call["uses"]:
            kinds = classify(call, use, data["structs"])
            for field, kind in kinds.items():
                if kind[0] == "?" or (kind[0] == "handle_out" and kind[1] == "?"):
                    missing.append((call["index"], call["unix_function"], field))
    # Nested structs reached through pointers: every handle/pointer field classified,
    # recursively; every referenced length/count field must exist.
    S = data["structs"]
    seen = set()

    def walk(struct, path):
        if struct in seen:
            return
        seen.add(struct)
        if struct not in S:
            missing.append((-1, path, "struct %s not found in DXMT headers" % struct))
            return
        names = {f["name"] for f in S[struct]}
        ann = STRUCT_FIELDS.get(struct, {})
        for name in ann:
            if name not in names:
                missing.append((-1, path, "annotated field %s.%s does not exist" % (struct, name)))
        for f in S[struct]:
            ty, name = f["type"], f["name"]
            kind = ann.get(name)
            if kind is None and ("obj_handle_t" in ty or "MemoryPointer" in ty or "*" in ty):
                missing.append((-1, path, "%s.%s (%s)" % (struct, name, ty)))
            if kind and len(kind) > 2 and isinstance(kind[2], str) and kind[2] not in names:
                missing.append((-1, path, "count field %s.%s missing" % (struct, kind[2])))
            m = re.match(r"struct (\w+)$", ty)
            if m and m.group(1) in S and "MemoryPointer" not in ty:
                walk(m.group(1), path + "." + name)

    for call in data["calls"]:
        for use in call["uses"]:
            kinds = classify(call, use, S)
            pnames = {f["name"] for f in S.get(use["params_type"] or "", [])}
            for field, kind in kinds.items():
                if kind[0] in ("ptr_in", "ptr_out", "ptr_inout", "struct_array_in"):
                    walk(kind[1], "%s.%s" % (call["unix_function"], field))
                for ref in kind[1:]:
                    if isinstance(ref, str) and ref in ("texture_region", "by_data_type"):
                        continue
                    if kind[0] in ("bytes_in", "bytes_out", "handle_array_in", "handle_array_out", "struct_array_in") \
                            and ref is kind[-1] and isinstance(ref, str) and ref not in pnames:
                        missing.append((call["index"], call["unix_function"], "count/length field %s missing" % ref))
    for struct, ann in STRUCT_FIELDS.items():
        for name, kind in ann.items():
            if kind[0] == "bytes_in" and kind[1] not in ("by_data_type",) and kind[1] not in {f["name"] for f in S.get(struct, [])}:
                missing.append((-1, struct, "length field %s missing" % kind[1]))

    # Command records: every handle and pointer field typed, every count field present.
    for kind, cases in data.get("commands", {}).items():
        for case in cases:
            st = case["struct"]
            if not st:
                continue
            names = {f["name"] for f in S[st]}
            for f in S[st]:
                k = cmd_field_kind(kind, st, f)
                if k[0] == "?" or (len(k) > 1 and k[1] == "?"):
                    missing.append((-2, st, "%s (%s)" % (f["name"], f["type"])))
                if k[0] in ("bytes_in", "struct_array_in") and k[-1] not in names:
                    missing.append((-2, st, "count/length field %s missing" % k[-1]))
                if k[0] == "struct_array_in" and k[1] not in S:
                    missing.append((-2, st, "element struct %s missing" % k[1]))

    # Every params field DXMT's unix side casts to a pointer or object must not be
    # classified as a plain value (a guest address would reach the host).
    unix = Path(__file__).resolve().parents[3] / "external/dxmt/src/winemetal/unix/winemetal_unix.c"
    if unix.exists():
        src = unix.read_text()
        bodies = {m.group(1): m.group(2) for m in re.finditer(
            r"\n(?:static )?NTSTATUS\s*\n?(_\w+|thunk_\w+)\(void \*\w+\)\s*\{(.*?)\n\}", src, re.S)}
        cast = re.compile(r"\((?:const )?(?:id<\w+>|[A-Za-z_ ]+\s*\*|dispatch_data_t)\)\s*params->(\w+)")
        for call in data["calls"]:
            body = bodies.get(call["unix_function"])
            if body is None or not call["uses"]:
                continue
            kinds = classify(call, call["uses"][0], S)
            for f in set(cast.findall(body)):
                if f in kinds and kinds[f][0] in ("value", "value_out"):
                    missing.append((call["index"], call["unix_function"], "%s is used as a pointer/object on the host" % f))
    else:
        missing.append((-3, "unix", "external/dxmt not fetched: cannot audit pointer casts"))

    # A repeated key in one of the tables above silently replaces the earlier entry.
    import ast
    for node in ast.walk(ast.parse(Path(__file__).read_text())):
        if isinstance(node, ast.Dict):
            keys = [k.value for k in node.keys if isinstance(k, ast.Constant)]
            for k in sorted({k for k in keys if keys.count(k) > 1}):
                missing.append((-4, "schema", "duplicate table key %r" % k))

    # Every params field DXMT's unix side casts to a Metal/DXMT enum type must be
    # validated as an enum (Metal asserts on invalid values: F2).
    if unix.exists():
        ecast = re.compile(r"\((?:enum\s+)?(MTL\w+|WMT\w+|NSStringEncoding)\)\s*params->(\w+)")
        efn = re.compile(r"(?:to_metal_\w+|GetColorSpaceName)\(\s*(?:\(\w+\))?\s*params->(\w+)")
        for call in data["calls"]:
            body = bodies.get(call["unix_function"])
            if body is None or not call["uses"]:
                continue
            kinds = classify(call, call["uses"][0], S)
            fields = {f["name"]: f for f in S.get(call["uses"][0]["params_type"] or "", [])}
            used = {f for _, f in ecast.findall(body)} | set(efn.findall(body))
            for f in used:
                if (call["unix_function"], f) in ENUM_CAST_OK or f not in kinds:
                    continue
                embedded = re.match(r"struct (\w+)$", fields.get(f, {}).get("type", "")) is not None
                if kinds[f][0] in ("value", "value_out") and not embedded:
                    missing.append((call["index"], call["unix_function"], "%s is used as an enum on the host" % f))

    # Untyped handle inputs let a guest substitute one class for another (the host would
    # message the wrong class): only NSObject-level calls may take any object.
    for call in data["calls"]:
        if not call["uses"] or call["unix_function"] in ANY_HANDLE_OK:
            continue
        for f, k in classify(call, call["uses"][0], S).items():
            if k[0] in ("handle_in", "handle_in_opt") and k[1] == "any":
                missing.append((call["index"], call["unix_function"], "%s takes a handle of any type" % f))

    if verbose:
        for m in missing:
            print("problem: #%d %s: %s" % m)
        print("%d problems" % len(missing))
    return not missing


if __name__ == "__main__":
    sys.exit(0 if check() else 1)
