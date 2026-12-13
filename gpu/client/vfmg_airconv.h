/* Protocol between the vfm-gpu client and vfm-airconv, the shader compiler helper the
 * client runs next to the game (ADR-0014). Both run in the same VM (or, for the host
 * test loop, on the same Mac) as the same user; the helper is not a trust boundary.
 *
 * Start: the client creates a socketpair and starts the helper with one end as fd 3
 * (the control socket). For each client thread that compiles, the client creates
 * another socketpair and sends one end over the control socket (SCM_RIGHTS, one byte
 * of data); the helper serves that connection on its own thread. The helper exits when
 * the control socket closes, i.e. when the client process ends.
 *
 * A connection carries requests and responses, each a header plus payload:
 *   request:  struct vfm_airconv_req  { u32 op; u32 len; }    + len bytes
 *   response: struct vfm_airconv_resp { i32 status; u32 len; } + len bytes
 * Objects (shaders, bitcode, errors) are named by helper-chosen ids, never pointers.
 *
 * SPDX-License-Identifier: MIT
 */
#ifndef VFMG_AIRCONV_H
#define VFMG_AIRCONV_H
#include <stdint.h>

#define VFM_AIRCONV_MAX_MSG (64u << 20)   /* DXBC in, bitcode out */
#define VFM_AIRCONV_REFLECTION 72          /* sizeof(struct MTL_SHADER_REFLECTION) */

enum vfm_airconv_op {
    /* in: u32 0, u32 0, DXBC bytes.  out: u64 shader, u64 error, i32 ret, u32 0, reflection */
    VFM_AIRCONV_INIT = 1,
    /* in: u32 kind, u32 0, u64 shader[2], u32 name_len, u32 args_len, name (no NUL), args
     *     (the flattened argument chain of vfmg_special.c: put_sm50_args).
     * out: u64 bitcode, u64 error, i32 ret, u32 0 */
    VFM_AIRCONV_COMPILE = 2,
    VFM_AIRCONV_GET_BITCODE = 3,      /* in: u64 bitcode.  out: the bitcode bytes */
    VFM_AIRCONV_DESTROY_BITCODE = 4,  /* in: u64 bitcode */
    VFM_AIRCONV_DESTROY_SHADER = 5,   /* in: u64 shader */
    VFM_AIRCONV_FREE_ERROR = 6,       /* in: u64 error */
    VFM_AIRCONV_ERROR_MESSAGE = 7,    /* in: u64 error, u64 buffer_size.  out: u64 ret_size, text */
    VFM_AIRCONV_ARGUMENTS_INFO = 8,   /* in: u64 shader.  out: u32 ncb, u32 nargs, arrays */
};

enum vfm_airconv_kind {   /* VFM_AIRCONV_COMPILE */
    VFM_AIRCONV_KIND_COMPILE = 0,            /* SM50Compile(shader[0]) */
    VFM_AIRCONV_KIND_GS_VERTEX = 1,          /* SM50CompileGeometryPipelineVertex */
    VFM_AIRCONV_KIND_GS_GEOMETRY = 2,        /* SM50CompileGeometryPipelineGeometry */
    VFM_AIRCONV_KIND_TS_HULL = 3,            /* SM50CompileTessellationPipelineHull */
    VFM_AIRCONV_KIND_TS_DOMAIN = 4,          /* SM50CompileTessellationPipelineDomain */
};

struct vfm_airconv_req { uint32_t op; uint32_t len; };
struct vfm_airconv_resp { int32_t status; uint32_t len; };   /* status 0: ok; -1: bad request */

#endif
