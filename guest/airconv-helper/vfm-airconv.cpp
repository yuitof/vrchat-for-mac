// vfm-airconv: DXMT's shader compiler (airconv: DXBC -> Metal AIR) as a native helper
// process next to the game (ADR-0014). The vfm-gpu client starts it with a control
// socket on fd 3 and hands it one connection per compiling thread; see
// gpu/client/vfmg_airconv.h for the protocol.
//
// The helper runs natively (aarch64 Linux in the VM, arm64 macOS for the host test
// loop) even when the game and the client are x86-64 code translated by FEX, so shader
// compilation costs no translation overhead, and the Mac never parses shader bytecode.
//
// SPDX-License-Identifier: MIT
#include <algorithm>
#include <cerrno>
#include <cstddef>
#include <cstdint>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <map>
#include <mutex>
#include <string>
#include <thread>
#include <vector>

#include <signal.h>
#include <sys/socket.h>
#include <unistd.h>

#include "airconv_public.h"
#include "vfmg_airconv.h"

namespace {

// ---- objects: helper-chosen ids, never pointers -----------------------------------------
struct Shader {
  sm50_shader_t ptr;
  uint32_t ncb, nargs;   // from the reflection, for SM50GetArgumentsInfo
};
std::mutex lock;
uint64_t next_id = 1;
std::map<uint64_t, Shader> shaders;
std::map<uint64_t, sm50_bitcode_t> bitcodes;
std::map<uint64_t, sm50_error_t> errors;

template <class M, class V> uint64_t add(M &m, V v) {
  std::lock_guard<std::mutex> g(lock);
  uint64_t id = next_id++;
  m[id] = v;
  return id;
}
template <class M> bool find(M &m, uint64_t id, typename M::mapped_type *out) {
  std::lock_guard<std::mutex> g(lock);
  auto it = m.find(id);
  if (it == m.end()) return false;
  *out = it->second;
  return true;
}
template <class M> bool take(M &m, uint64_t id, typename M::mapped_type *out) {
  std::lock_guard<std::mutex> g(lock);
  auto it = m.find(id);
  if (it == m.end()) return false;
  *out = it->second;
  m.erase(it);
  return true;
}

// ---- I/O ------------------------------------------------------------------------------
bool read_all(int fd, void *p, size_t n) {
  auto *b = static_cast<uint8_t *>(p);
  while (n) {
    ssize_t r = read(fd, b, n);
    if (r < 0 && errno == EINTR) continue;
    if (r <= 0) return false;
    b += r;
    n -= size_t(r);
  }
  return true;
}
bool write_all(int fd, const void *p, size_t n) {
  auto *b = static_cast<const uint8_t *>(p);
  while (n) {
    ssize_t r = write(fd, b, n);
    if (r < 0 && errno == EINTR) continue;
    if (r <= 0) return false;
    b += r;
    n -= size_t(r);
  }
  return true;
}

struct Reader {
  const uint8_t *p;
  size_t n, at = 0;
  template <class T> bool get(T *v) {
    if (n - at < sizeof(T)) return false;
    memcpy(v, p + at, sizeof(T));
    at += sizeof(T);
    return true;
  }
  const uint8_t *bytes(size_t len) {
    if (n - at < len) return nullptr;
    const uint8_t *r = p + at;
    at += len;
    return r;
  }
};

template <class T> void put(std::vector<uint8_t> &v, T x) {
  size_t at = v.size();
  v.resize(at + sizeof(T));
  memcpy(v.data() + at, &x, sizeof(T));
}

// ---- argument chains (flattened by the client's put_sm50_args) --------------------------
// [u32 count][u32 0] then per node [u32 type][u32 len][struct (next = 0, array = 0)][array],
// each node padded to 8. Rebuilt into owned memory with the pointers set.
struct Args {
  std::vector<std::vector<uint8_t>> nodes, arrays;
  void *head = nullptr;
};

bool rebuild_args(const uint8_t *p, size_t n, Args *out) {
  if (n == 0) return true;
  Reader r{p, n};
  uint32_t count, zero;
  if (!r.get(&count) || !r.get(&zero) || count > 16) return false;
  void *prev = nullptr;
  for (uint32_t i = 0; i < count; i++) {
    uint32_t type, len;
    if (!r.get(&type) || !r.get(&len)) return false;
    const uint8_t *body = r.bytes(len);
    if (!body || !r.bytes(((len + 7) & ~7u) - len)) return false;
    size_t size, ptr_off = 0, alen = 0;
    switch (type) {
    case 1: {  // stream output: elements
      size = sizeof(SM50_SHADER_EMULATE_VERTEX_STREAM_OUTPUT_DATA);
      ptr_off = offsetof(SM50_SHADER_EMULATE_VERTEX_STREAM_OUTPUT_DATA, elements);
      if (len < size) return false;
      uint32_t ne;
      memcpy(&ne, body + offsetof(SM50_SHADER_EMULATE_VERTEX_STREAM_OUTPUT_DATA, num_elements), 4);
      alen = size_t(ne) * sizeof(SM50_STREAM_OUTPUT_ELEMENT);
      break;
    }
    case 2: size = sizeof(SM50_SHADER_COMMON_DATA); break;
    case 3: size = sizeof(SM50_SHADER_PSO_PIXEL_SHADER_DATA); break;
    case 4: {  // input layout: elements
      size = sizeof(SM50_SHADER_IA_INPUT_LAYOUT_DATA);
      ptr_off = offsetof(SM50_SHADER_IA_INPUT_LAYOUT_DATA, elements);
      if (len < size) return false;
      uint32_t ne;
      memcpy(&ne, body + offsetof(SM50_SHADER_IA_INPUT_LAYOUT_DATA, num_elements), 4);
      alen = size_t(ne) * sizeof(SM50_IA_INPUT_ELEMENT);
      break;
    }
    case 5: size = sizeof(SM50_SHADER_GS_PASS_THROUGH_DATA); break;
    case 6: size = sizeof(SM50_SHADER_PSO_GEOMETRY_SHADER_DATA); break;
    case 7: size = sizeof(SM50_SHADER_PSO_TESSELLATOR_DATA); break;
    case 8: case 9: {  // root signature: bytecode
      size = sizeof(SM50_SHADER_ROOT_SIGNATURE_DATA);
      ptr_off = offsetof(SM50_SHADER_ROOT_SIGNATURE_DATA, bytecode);
      if (len < size) return false;
      uint64_t bl;
      memcpy(&bl, body + offsetof(SM50_SHADER_ROOT_SIGNATURE_DATA, bytecode_length), 8);
      alen = size_t(bl);
      break;
    }
    default: return false;
    }
    if (len != size + alen) return false;
    out->nodes.emplace_back(body, body + size);
    void *node = out->nodes.back().data();
    memset(node, 0, sizeof(void *));  // next
    if (ptr_off) {
      void *arr = nullptr;
      if (alen) {
        out->arrays.emplace_back(body + size, body + size + alen);
        arr = out->arrays.back().data();
      }
      memcpy(static_cast<uint8_t *>(node) + ptr_off, &arr, sizeof(void *));
    }
    if (prev) memcpy(prev, &node, sizeof(void *));
    else out->head = node;
    prev = node;
  }
  return true;
}

// ---- requests --------------------------------------------------------------------------
bool handle(uint32_t op, const uint8_t *p, size_t n, std::vector<uint8_t> &out) {
  Reader r{p, n};
  switch (op) {
  case VFM_AIRCONV_INIT: {
    uint32_t a, b;
    if (!r.get(&a) || !r.get(&b)) return false;
    size_t len = n - r.at;
    MTL_SHADER_REFLECTION refl{};
    sm50_shader_t sh = nullptr;
    sm50_error_t err = nullptr;
    int ret = SM50Initialize(p + r.at, len, &sh, &refl, &err);
    uint64_t sid = sh ? add(shaders, Shader{sh, refl.NumConstantBuffers, refl.NumArguments}) : 0;
    uint64_t eid = err ? add(errors, err) : 0;
    put(out, sid);
    put(out, eid);
    put(out, int32_t(ret));
    put(out, uint32_t(0));
    size_t at = out.size();
    out.resize(at + VFM_AIRCONV_REFLECTION);
    memcpy(out.data() + at, &refl, std::min(sizeof refl, size_t(VFM_AIRCONV_REFLECTION)));
    return true;
  }
  case VFM_AIRCONV_COMPILE: {
    uint32_t kind, zero, name_len, args_len;
    uint64_t s0, s1;
    if (!r.get(&kind) || !r.get(&zero) || !r.get(&s0) || !r.get(&s1) || !r.get(&name_len) || !r.get(&args_len))
      return false;
    const uint8_t *name = r.bytes(name_len), *args = r.bytes(args_len);
    if (!name || !args || name_len > 1024) return false;
    std::string fn(reinterpret_cast<const char *>(name), name_len);
    Args chain;
    if (!rebuild_args(args, args_len, &chain)) return false;
    Shader a{}, b{};
    if (!find(shaders, s0, &a)) return false;
    if (kind != VFM_AIRCONV_KIND_COMPILE && !find(shaders, s1, &b)) return false;
    auto *head = static_cast<SM50_SHADER_COMPILATION_ARGUMENT_DATA *>(chain.head);
    sm50_bitcode_t bc = nullptr;
    sm50_error_t err = nullptr;
    int ret;
    switch (kind) {
    case VFM_AIRCONV_KIND_COMPILE: ret = SM50Compile(a.ptr, head, fn.c_str(), &bc, &err); break;
    case VFM_AIRCONV_KIND_GS_VERTEX: ret = SM50CompileGeometryPipelineVertex(a.ptr, b.ptr, head, fn.c_str(), &bc, &err); break;
    case VFM_AIRCONV_KIND_GS_GEOMETRY: ret = SM50CompileGeometryPipelineGeometry(a.ptr, b.ptr, head, fn.c_str(), &bc, &err); break;
    case VFM_AIRCONV_KIND_TS_HULL: ret = SM50CompileTessellationPipelineHull(a.ptr, b.ptr, head, fn.c_str(), &bc, &err); break;
    case VFM_AIRCONV_KIND_TS_DOMAIN: ret = SM50CompileTessellationPipelineDomain(a.ptr, b.ptr, head, fn.c_str(), &bc, &err); break;
    default: return false;
    }
    put(out, uint64_t(bc ? add(bitcodes, bc) : 0));
    put(out, uint64_t(err ? add(errors, err) : 0));
    put(out, int32_t(ret));
    put(out, uint32_t(0));
    return true;
  }
  case VFM_AIRCONV_GET_BITCODE: {
    uint64_t id;
    sm50_bitcode_t bc;
    if (!r.get(&id) || !find(bitcodes, id, &bc)) return false;
    SM50_COMPILED_BITCODE data{};
    SM50GetCompiledBitcode(bc, &data);
    if (data.Size > VFM_AIRCONV_MAX_MSG) return false;
    out.assign(static_cast<const uint8_t *>(data.Data), static_cast<const uint8_t *>(data.Data) + data.Size);
    return true;
  }
  case VFM_AIRCONV_DESTROY_BITCODE: {
    uint64_t id;
    sm50_bitcode_t bc;
    if (!r.get(&id) || !take(bitcodes, id, &bc)) return false;
    SM50DestroyBitcode(bc);
    return true;
  }
  case VFM_AIRCONV_DESTROY_SHADER: {
    uint64_t id;
    Shader s;
    if (!r.get(&id) || !take(shaders, id, &s)) return false;
    SM50Destroy(s.ptr);
    return true;
  }
  case VFM_AIRCONV_FREE_ERROR: {
    uint64_t id;
    sm50_error_t e;
    if (!r.get(&id) || !take(errors, id, &e)) return false;
    SM50FreeError(e);
    return true;
  }
  case VFM_AIRCONV_ERROR_MESSAGE: {
    uint64_t id, cap;
    sm50_error_t e;
    if (!r.get(&id) || !r.get(&cap) || !find(errors, id, &e)) return false;
    std::vector<char> text(std::min<uint64_t>(cap, 64 << 10) + 1);
    uint64_t size = SM50GetErrorMessage(e, text.data(), text.size() - 1);
    put(out, size);
    out.insert(out.end(), text.begin(), text.end() - 1);
    return true;
  }
  case VFM_AIRCONV_ARGUMENTS_INFO: {
    uint64_t id;
    Shader s;
    if (!r.get(&id) || !find(shaders, id, &s) || s.ncb > 1024 || s.nargs > 1024) return false;
    std::vector<MTL_SM50_SHADER_ARGUMENT> cb(s.ncb), args(s.nargs);
    SM50GetArgumentsInfo(s.ptr, cb.data(), args.data());
    put(out, s.ncb);
    put(out, s.nargs);
    auto *c = reinterpret_cast<const uint8_t *>(cb.data());
    auto *a = reinterpret_cast<const uint8_t *>(args.data());
    out.insert(out.end(), c, c + cb.size() * sizeof(MTL_SM50_SHADER_ARGUMENT));
    out.insert(out.end(), a, a + args.size() * sizeof(MTL_SM50_SHADER_ARGUMENT));
    return true;
  }
  }
  return false;
}

void serve(int fd) {
  std::vector<uint8_t> in, out;
  for (;;) {
    vfm_airconv_req q;
    if (!read_all(fd, &q, sizeof q) || q.len > VFM_AIRCONV_MAX_MSG) {
      if (getenv("VFMG_DEBUG")) fprintf(stderr, "vfm-airconv: connection ends (header, errno %d)\n", errno);
      break;
    }
    in.resize(q.len);
    if (q.len && !read_all(fd, in.data(), q.len)) {
      if (getenv("VFMG_DEBUG")) fprintf(stderr, "vfm-airconv: connection ends (payload %u, errno %d)\n", q.len, errno);
      break;
    }
    out.clear();
    vfm_airconv_resp s{0, 0};
    if (!handle(q.op, in.data(), in.size(), out)) {
      if (getenv("VFMG_DEBUG")) fprintf(stderr, "vfm-airconv: bad request %u (%u bytes)\n", q.op, q.len);
      s.status = -1;
      out.clear();
    }
    s.len = uint32_t(out.size());
    if (!write_all(fd, &s, sizeof s) || (s.len && !write_all(fd, out.data(), s.len))) {
      if (getenv("VFMG_DEBUG")) fprintf(stderr, "vfm-airconv: connection ends (reply, errno %d)\n", errno);
      break;
    }
  }
  close(fd);
}

}  // namespace

int main() {
  signal(SIGPIPE, SIG_IGN);
  const bool dbg = getenv("VFMG_DEBUG") != nullptr;
  if (dbg) fprintf(stderr, "vfm-airconv: started (pid %d)\n", int(getpid()));
  // fd 3: control socket. Each message carries one connection fd.
  for (;;) {
    char byte;
    iovec iov{&byte, 1};
    alignas(cmsghdr) char ctl[CMSG_SPACE(sizeof(int))];
    msghdr m{};
    m.msg_iov = &iov;
    m.msg_iovlen = 1;
    m.msg_control = ctl;
    m.msg_controllen = sizeof ctl;
    ssize_t r = recvmsg(3, &m, 0);
    if (r < 0 && errno == EINTR) continue;
    if (r <= 0) {  // the client process is gone
      if (dbg) fprintf(stderr, "vfm-airconv: control socket closed (%zd, errno %d)\n", r, errno);
      return 0;
    }
    cmsghdr *c = CMSG_FIRSTHDR(&m);
    if (!c || c->cmsg_level != SOL_SOCKET || c->cmsg_type != SCM_RIGHTS) {
      if (dbg) fprintf(stderr, "vfm-airconv: control message without a descriptor (flags %#x)\n", m.msg_flags);
      continue;
    }
    int fd;
    memcpy(&fd, CMSG_DATA(c), sizeof fd);
    if (dbg) fprintf(stderr, "vfm-airconv: new connection (fd %d)\n", fd);
    std::thread(serve, fd).detach();
  }
}
