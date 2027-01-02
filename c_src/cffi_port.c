/*
 * cffi_port.c — Safe-mode port executable for Erlang CFFI.
 *
 * Runs as a separate OS process. Communicates with the Erlang VM via
 * stdin/stdout using 4-byte big-endian length-prefixed binary frames.
 *
 * Request  wire format: <<SeqNum:32, OpCode:8, Payload/binary>>
 * Response wire format: <<SeqNum:32, 0:8, OkPayload/binary>>    (ok)
 *                       <<SeqNum:32, 1:8, ErrMsg/binary>>        (error)
 *
 * Op codes:
 *   1  LOAD_LIB     payload: <<PathLen:16, Path:PathLen>>
 *                   ok:      <<Handle:64>>
 *   2  CALL         payload: <<Handle:64, NameLen:16, Name:NameLen,
 *                              RetType, Nargs:16, {ArgType, ArgVal}...>>
 *                   ok:      <<RetCode:8, RetVal>>
 *   3  ALLOC        payload: <<Size:64>>
 *                   ok:      <<Addr:64>>
 *   4  FREE         payload: <<Addr:64>>
 *                   ok:      (empty)
 *   5  READ         payload: <<Addr:64, TypeCode:8>>
 *                   ok:      <<TypeCode:8, Value>>
 *   6  WRITE        payload: <<Addr:64, TypeCode:8, Value>>
 *                   ok:      (empty)
 *   7  READ_BYTES   payload: <<Addr:64, Size:32>>
 *                   ok:      <<Data:Size/bytes>>
 *   8  WRITE_BYTES  payload: <<Addr:64, Size:32, Data:Size/bytes>>
 *                   ok:      (empty)
 *   9  CALL_VA      payload: <<Handle:64, NameLen:16, Name:NameLen,
 *                              RetType, NFixed:16, Nargs:16, {ArgType, ArgVal}...>>
 *                   ok:      <<RetCode:8, RetVal>>
 *                   NFixed: number of fixed (non-variadic) args; variadic args
 *                           get C's default promotions here.
 *
 * Type codes (same in Erlang and C):
 *   0=void  1=int8  2=uint8  3=int16  4=uint16  5=int32  6=uint32
 *   7=int64 8=uint64 9=float 10=double 11=pointer 12=string 13=bool
 *   14=struct, by value, only in CALL/CALL_VA types:
 *      <<14:8, NMembers:16, MemberType...>> (members may be structs)
 *
 * String arg encoding: <<Len:32, Data:Len>> (0xFFFFFFFF = NULL pointer)
 * Struct arg encoding: <<Len:32, Bytes:Len>>, Len = the struct's size
 * Struct result: <<14:8, Addr:64>>, a malloc'd copy the caller frees
 *
 * Pointer values are uint64 addresses in this process's address space.
 * A crash (SIGSEGV etc.) terminates this process only — the BEAM VM survives.
 */

/* F_DUPFD_CLOEXEC is POSIX.1-2008; -std=c11 hides it without this. */
#define _POSIX_C_SOURCE 200809L

#include <stdlib.h>
#include <string.h>
#include <stdint.h>
#include <stdio.h>
#include <unistd.h>
#include <fcntl.h>
#include <ffi.h>
#include <dlfcn.h>

/* =========================================================
 * Op and type constants (must match cffi_port.erl)
 * ========================================================= */

#define OP_LOAD_LIB    1
#define OP_CALL        2
#define OP_ALLOC       3
#define OP_FREE        4
#define OP_READ        5
#define OP_WRITE       6
#define OP_READ_BYTES  7
#define OP_WRITE_BYTES 8
#define OP_CALL_VA     9

#define PT_VOID    0
#define PT_INT8    1
#define PT_UINT8   2
#define PT_INT16   3
#define PT_UINT16  4
#define PT_INT32   5
#define PT_UINT32  6
#define PT_INT64   7
#define PT_UINT64  8
#define PT_FLOAT   9
#define PT_DOUBLE  10
#define PT_POINTER 11
#define PT_STRING  12
#define PT_BOOL    13
#define PT_STRUCT  14

#define STATUS_OK  0
#define STATUS_ERR 1

/* =========================================================
 * I/O helpers
 *
 * The protocol runs on private copies of the stdin/stdout the VM gave us.
 * The library's own fd 0 reads /dev/null and its fd 1 goes to stderr, so
 * nothing it reads or prints can break the framing.
 * ========================================================= */

static int g_in = 0, g_out = 1;

static int private_fd(int fd) {
    int copy = fcntl(fd, F_DUPFD_CLOEXEC, 3);
    if (copy < 0) _exit(1);
    return copy;
}

static void redirect_stdio(void) {
    g_in  = private_fd(0);
    g_out = private_fd(1);
    int null_fd = open("/dev/null", O_RDWR);
    if (null_fd >= 0) dup2(null_fd, 0);
    /* Library output goes where the VM's stderr goes, or nowhere. */
    if (fcntl(2, F_GETFD) < 0 || dup2(2, 1) < 0) {
        if (null_fd >= 0) dup2(null_fd, 1);
    }
    if (null_fd > 2) close(null_fd);
}

static int read_exact(void *buf, size_t n) {
    size_t done = 0;
    while (done < n) {
        ssize_t r = read(g_in, (char *)buf + done, n - done);
        if (r <= 0) return 0;
        done += (size_t)r;
    }
    return 1;
}

static void write_exact(const void *buf, size_t n) {
    size_t done = 0;
    while (done < n) {
        ssize_t r = write(g_out, (const char *)buf + done, n - done);
        if (r <= 0) _exit(1);
        done += (size_t)r;
    }
}

/* =========================================================
 * Read buffer (cursor into received message)
 * ========================================================= */

typedef struct { const uint8_t *p; size_t rem; int ok; } rbuf;

static void rb_init(rbuf *r, const uint8_t *data, size_t len) {
    r->p = data; r->rem = len; r->ok = 1;
}
static void rb_need(rbuf *r, size_t n) { if (r->rem < n) r->ok = 0; }

static uint8_t rb_u8(rbuf *r) {
    rb_need(r, 1);
    if (!r->ok) return 0;
    uint8_t v = r->p[0]; r->p++; r->rem--; return v;
}
static uint16_t rb_u16(rbuf *r) {
    uint16_t v = (uint16_t)rb_u8(r) << 8; v |= rb_u8(r); return v;
}
static uint32_t rb_u32(rbuf *r) {
    uint32_t v = (uint32_t)rb_u16(r) << 16; v |= rb_u16(r); return v;
}
static uint64_t rb_u64(rbuf *r) {
    uint64_t v = (uint64_t)rb_u32(r) << 32; v |= rb_u32(r); return v;
}
static const uint8_t *rb_bytes(rbuf *r, size_t n) {
    rb_need(r, n);
    if (!r->ok) return r->p;
    const uint8_t *p = r->p; r->p += n; r->rem -= n; return p;
}

/* =========================================================
 * Write buffer (growable output accumulator)
 * ========================================================= */

typedef struct { uint8_t *data; size_t len; size_t cap; } wbuf;

static void wb_init(wbuf *b)  { b->data = NULL; b->len = 0; b->cap = 0; }
static void wb_free(wbuf *b)  { free(b->data); b->data = NULL; b->len = 0; b->cap = 0; }

static void wb_grow(wbuf *b, size_t need) {
    if (b->len + need <= b->cap) return;
    size_t ncap = (b->cap + need + 64) * 2;
    b->data = realloc(b->data, ncap);
    b->cap = ncap;
}
static void wb_u8(wbuf *b, uint8_t v) {
    wb_grow(b, 1); b->data[b->len++] = v;
}
static void wb_u16(wbuf *b, uint16_t v) { wb_u8(b, v >> 8); wb_u8(b, v); }
static void wb_u32(wbuf *b, uint32_t v) { wb_u16(b, v >> 16); wb_u16(b, v); }
static void wb_u64(wbuf *b, uint64_t v) { wb_u32(b, (uint32_t)(v >> 32)); wb_u32(b, (uint32_t)v); }
static void wb_bytes(wbuf *b, const void *data, size_t n) {
    wb_grow(b, n); memcpy(b->data + b->len, data, n); b->len += n;
}

/* Send a wbuf as a 4-byte length-prefixed frame */
static void wb_send(wbuf *b) {
    uint8_t hdr[4];
    uint32_t len = (uint32_t)b->len;
    hdr[0] = len >> 24; hdr[1] = len >> 16; hdr[2] = len >> 8; hdr[3] = len;
    write_exact(hdr, 4);
    write_exact(b->data, b->len);
}

/* =========================================================
 * Response helpers
 * ========================================================= */

static void send_ok_empty(uint32_t seq) {
    wbuf b; wb_init(&b);
    wb_u32(&b, seq);
    wb_u8(&b, STATUS_OK);
    wb_send(&b);
    wb_free(&b);
}

static void send_error(uint32_t seq, const char *msg) {
    wbuf b; wb_init(&b);
    wb_u32(&b, seq);
    wb_u8(&b, STATUS_ERR);
    wb_bytes(&b, msg, strlen(msg));
    wb_send(&b);
    wb_free(&b);
}

/* =========================================================
 * Type helpers
 * ========================================================= */

static ffi_type *pt_to_ffi(uint8_t t) {
    switch (t) {
    case PT_VOID:    return &ffi_type_void;
    case PT_BOOL:    return &ffi_type_uint8;
    case PT_INT8:    return &ffi_type_sint8;
    case PT_UINT8:   return &ffi_type_uint8;
    case PT_INT16:   return &ffi_type_sint16;
    case PT_UINT16:  return &ffi_type_uint16;
    case PT_INT32:   return &ffi_type_sint32;
    case PT_UINT32:  return &ffi_type_uint32;
    case PT_INT64:   return &ffi_type_sint64;
    case PT_UINT64:  return &ffi_type_uint64;
    case PT_FLOAT:   return &ffi_type_float;
    case PT_DOUBLE:  return &ffi_type_double;
    case PT_POINTER: return &ffi_type_pointer;
    case PT_STRING:  return &ffi_type_pointer;
    default:         return NULL;
    }
}

static size_t pt_size(uint8_t t) {
    switch (t) {
    case PT_VOID:              return 0;
    case PT_BOOL: case PT_INT8: case PT_UINT8:  return 1;
    case PT_INT16: case PT_UINT16:              return 2;
    case PT_INT32: case PT_UINT32: case PT_FLOAT: return 4;
    case PT_INT64: case PT_UINT64: case PT_DOUBLE:
    case PT_POINTER: case PT_STRING:            return 8;
    default:                                    return 0;
    }
}

/* Append a typed value from raw memory to a write buffer */
static void wb_typed(wbuf *b, uint8_t t, const void *src) {
    switch (t) {
    case PT_VOID: break;
    case PT_BOOL: case PT_INT8: case PT_UINT8:
        wb_u8(b, *(const uint8_t *)src); break;
    case PT_INT16: case PT_UINT16:
        wb_u16(b, *(const uint16_t *)src); break;
    case PT_INT32: case PT_UINT32: case PT_FLOAT:
        wb_u32(b, *(const uint32_t *)src); break;
    case PT_INT64: case PT_UINT64: case PT_DOUBLE:
        wb_u64(b, *(const uint64_t *)src); break;
    case PT_POINTER: {
        void *ptr; memcpy(&ptr, src, sizeof(void *));
        wb_u64(b, (uint64_t)(uintptr_t)ptr); break;
    }
    case PT_STRING: {
        char *str; memcpy(&str, src, sizeof(char *));
        if (!str) { wb_u32(b, 0xFFFFFFFFu); }
        else { uint32_t n = (uint32_t)strlen(str); wb_u32(b, n); wb_bytes(b, str, n); }
        break;
    }
    }
}

/* Read a typed arg value from rbuf into a C storage buffer (8 bytes max).
   For PT_STRING: allocates a null-terminated copy, written to str_out. */
static int rb_typed_arg(rbuf *r, uint8_t t, void *dst, char **str_out) {
    *str_out = NULL;
    switch (t) {
    case PT_BOOL: case PT_INT8: case PT_UINT8:
        *(uint8_t *)dst  = rb_u8(r); break;
    case PT_INT16: case PT_UINT16:
        *(uint16_t *)dst = rb_u16(r); break;
    case PT_INT32: case PT_UINT32: {
        uint32_t v = rb_u32(r); memcpy(dst, &v, 4); break;
    }
    case PT_FLOAT: {
        uint32_t bits = rb_u32(r); float f; memcpy(&f, &bits, 4);
        *(float *)dst = f; break;
    }
    case PT_INT64: case PT_UINT64: {
        uint64_t v = rb_u64(r); memcpy(dst, &v, 8); break;
    }
    case PT_DOUBLE: {
        uint64_t bits = rb_u64(r); double d; memcpy(&d, &bits, 8);
        *(double *)dst = d; break;
    }
    case PT_POINTER:
        *(void **)dst = (void *)(uintptr_t)rb_u64(r); break;
    case PT_STRING: {
        uint32_t len = rb_u32(r);
        if (len == 0xFFFFFFFFu) { *(void **)dst = NULL; }
        else {
            const uint8_t *bytes = rb_bytes(r, len);
            char *s = malloc(len + 1);
            if (!s) return 0;
            memcpy(s, bytes, len); s[len] = '\0';
            *(char **)dst = s;
            *str_out = s;
        }
        break;
    }
    default: return 0;
    }
    return r->ok;
}

/* =========================================================
 * Op handlers
 * ========================================================= */

static void op_load_lib(uint32_t seq, rbuf *r) {
    uint16_t plen = rb_u16(r);
    const uint8_t *pbytes = rb_bytes(r, plen);
    if (!r->ok) { send_error(seq, "bad request"); return; }

    char path[4096];
    if (plen >= sizeof(path)) { send_error(seq, "path too long"); return; }
    memcpy(path, pbytes, plen); path[plen] = '\0';

    dlerror();
    void *handle = dlopen(path, RTLD_LAZY | RTLD_LOCAL);
    if (!handle) { const char *e = dlerror(); send_error(seq, e ? e : "dlopen failed"); return; }

    wbuf b; wb_init(&b);
    wb_u32(&b, seq); wb_u8(&b, STATUS_OK);
    wb_u64(&b, (uint64_t)(uintptr_t)handle);
    wb_send(&b); wb_free(&b);
}

/* A parsed type: t is the type code, ft libffi's type. */
typedef struct { uint8_t t; ffi_type *ft; } ptype;

/* Struct ffi_types built for one call, freed together. */
typedef struct tblock { struct tblock *next; ffi_type type; ffi_type *elems[]; } tblock;

static void arena_free(tblock **a) {
    while (*a) { tblock *n = (*a)->next; free(*a); *a = n; }
}

/* Read a type from the request. Returns 0, or -1 for a bad one. */
static int rb_type(rbuf *r, tblock **arena, ptype *out, int depth) {
    uint8_t t = rb_u8(r);
    if (!r->ok) return -1;
    if (t != PT_STRUCT) {
        out->t = t; out->ft = pt_to_ffi(t);
        return out->ft ? 0 : -1;
    }
    uint16_t n = rb_u16(r);
    if (!r->ok || n == 0 || depth >= 16) return -1;
    tblock *b = calloc(1, sizeof(tblock) + ((size_t)n + 1) * sizeof(ffi_type *));
    if (!b) return -1;
    b->next = *arena; *arena = b;
    b->type.type = FFI_TYPE_STRUCT;
    b->type.elements = b->elems;
    for (unsigned i = 0; i < n; i++) {
        ptype e;
        if (rb_type(r, arena, &e, depth + 1) != 0 || e.t == PT_VOID) return -1;
        b->elems[i] = e.ft;
    }
    out->t = PT_STRUCT; out->ft = &b->type;
    return 0;
}

static size_t round16(size_t n) { return (n + 15) & ~(size_t)15; }

/* libffi returns integers narrower than a register as a full ffi_arg. */
static void *ret_value(uint8_t t, void *buf, uint8_t *tmp) {
    ffi_arg v;
    size_t sz = pt_size(t);
    int is_int = t == PT_BOOL || (t >= PT_INT8 && t <= PT_UINT32);
    if (!is_int || sz >= sizeof(ffi_arg)) return buf;
    memcpy(&v, buf, sizeof(v));
    switch (t) {
    case PT_BOOL: case PT_UINT8: *(uint8_t  *)tmp = (uint8_t)v;  break;
    case PT_INT8:   *(int8_t   *)tmp = (int8_t)v;   break;
    case PT_UINT16: *(uint16_t *)tmp = (uint16_t)v; break;
    case PT_INT16:  *(int16_t  *)tmp = (int16_t)v;  break;
    case PT_UINT32: *(uint32_t *)tmp = (uint32_t)v; break;
    case PT_INT32:  *(int32_t  *)tmp = (int32_t)v;  break;
    }
    return tmp;
}

/* CALL and CALL_VA */
static void do_call(uint32_t seq, rbuf *r, int variadic) {
    uint64_t lib_handle = rb_u64(r);
    uint16_t fn_len     = rb_u16(r);
    const uint8_t *fn_bytes = rb_bytes(r, fn_len);
    tblock *arena = NULL;
    ptype ret;
    ptype *types = NULL;
    ffi_type **ftypes = NULL;
    void **vals = NULL;
    char **strs = NULL;
    uint8_t *store = NULL, *rbuf_ = NULL;
    uint16_t nargs = 0, nfixed = 0;

    if (!r->ok) { send_error(seq, "bad request"); return; }
    if (rb_type(r, &arena, &ret, 0) != 0) { send_error(seq, "bad return type"); goto out; }
    if (variadic) nfixed = rb_u16(r);
    nargs = rb_u16(r);
    if (!r->ok) { send_error(seq, "bad request"); goto out; }
    if (variadic && (nfixed < 1 || nfixed > nargs)) { send_error(seq, "bad nfixed"); goto out; }

    char fn_name[512];
    if (fn_len >= sizeof(fn_name)) { send_error(seq, "name too long"); goto out; }
    memcpy(fn_name, fn_bytes, fn_len); fn_name[fn_len] = '\0';

    dlerror();
    void *fn = dlsym((void *)(uintptr_t)lib_handle, fn_name);
    if (!fn) { const char *e = dlerror(); send_error(seq, e ? e : "symbol not found"); goto out; }

    types  = calloc(nargs + 1, sizeof(ptype));
    ftypes = calloc(nargs + 1, sizeof(ffi_type *));
    vals   = calloc(nargs + 1, sizeof(void *));
    strs   = calloc(nargs + 1, sizeof(char *));
    if (!types || !ftypes || !vals || !strs) { send_error(seq, "alloc failed"); goto out; }

    /* Each argument: its type, then its value. Values go in a buffer sized
       once all types are known, so read them into place in a second pass. */
    const uint8_t *args_start = r->p; size_t args_rem = r->rem;
    size_t total = 0;
    for (unsigned i = 0; i < nargs; i++) {
        ptype t;
        if (rb_type(r, &arena, &t, 0) != 0 || t.t == PT_VOID) {
            send_error(seq, "bad arg type"); goto out;
        }
        uint8_t wire = t.t;              /* the value is encoded as sent */
        if (variadic && i >= nfixed) {   /* C default argument promotions */
            if (t.t == PT_FLOAT) t.t = PT_DOUBLE;
            else if (t.t == PT_BOOL || t.t == PT_INT8 || t.t == PT_INT16) t.t = PT_INT32;
            else if (t.t == PT_UINT8 || t.t == PT_UINT16) t.t = PT_UINT32;
            if (t.t != PT_STRUCT) t.ft = pt_to_ffi(t.t);
        }
        types[i] = t; ftypes[i] = t.ft;
        /* skip the value */
        if (wire == PT_STRING || wire == PT_STRUCT) {
            uint32_t len = rb_u32(r);
            if (len != 0xFFFFFFFFu) rb_bytes(r, len);
        } else {
            rb_bytes(r, wire == PT_BOOL ? 1 : pt_size(wire));
        }
        if (!r->ok) { send_error(seq, "bad request"); goto out; }
    }

    ffi_cif cif;
    ffi_status st = variadic
        ? ffi_prep_cif_var(&cif, FFI_DEFAULT_ABI, nfixed, nargs, ret.ft, ftypes)
        : ffi_prep_cif(&cif, FFI_DEFAULT_ABI, nargs, ret.ft, nargs ? ftypes : NULL);
    if (st != FFI_OK) { send_error(seq, "ffi_prep_cif failed"); goto out; }

    for (unsigned i = 0; i < nargs; i++) {
        size_t sz = types[i].t == PT_STRUCT ? types[i].ft->size : 8;
        total += round16(sz > 8 ? sz : 8);
    }
    size_t rsz = ret.t == PT_STRUCT ? ret.ft->size : 0;
    if (rsz < 2 * sizeof(ffi_arg)) rsz = 2 * sizeof(ffi_arg);
    store = calloc(1, total + 16);
    rbuf_ = calloc(1, round16(rsz));
    if (!store || !rbuf_) { send_error(seq, "alloc failed"); goto out; }

    rb_init(r, args_start, args_rem);
    size_t off = 0;
    for (unsigned i = 0; i < nargs; i++) {
        ptype skip;
        rb_type(r, &arena, &skip, 0);       /* parsed above; rebuilds a copy */
        vals[i] = store + off;
        size_t sz = types[i].t == PT_STRUCT ? types[i].ft->size : 8;
        off += round16(sz > 8 ? sz : 8);
        uint8_t wire = skip.t;              /* the value is encoded as sent */
        if (types[i].t == PT_STRUCT) {
            uint32_t len = rb_u32(r);
            const uint8_t *bytes = rb_bytes(r, len);
            if (!r->ok || len != types[i].ft->size) { send_error(seq, "bad struct size"); goto out; }
            memcpy(vals[i], bytes, len);
        } else if (wire != types[i].t) {
            /* promoted variadic argument: read as sent, store promoted */
            uint8_t tmp[8] = {0};
            char *unused = NULL;
            if (!rb_typed_arg(r, wire, tmp, &unused)) { send_error(seq, "bad arg encoding"); goto out; }
            switch (wire) {
            case PT_FLOAT:  *(double *)vals[i] = *(float *)tmp; break;
            case PT_BOOL: case PT_UINT8: *(uint32_t *)vals[i] = *(uint8_t *)tmp; break;
            case PT_UINT16: *(uint32_t *)vals[i] = *(uint16_t *)tmp; break;
            case PT_INT8:   *(int32_t *)vals[i] = *(int8_t *)tmp; break;
            case PT_INT16:  *(int32_t *)vals[i] = *(int16_t *)tmp; break;
            }
        } else if (!rb_typed_arg(r, wire, vals[i], &strs[i])) {
            send_error(seq, "bad arg encoding"); goto out;
        }
    }

    ffi_call(&cif, FFI_FN(fn), rbuf_, nargs ? vals : NULL);

    {
        wbuf b; wb_init(&b);
        wb_u32(&b, seq); wb_u8(&b, STATUS_OK);
        wb_u8(&b, ret.t);
        if (ret.t == PT_STRUCT) {
            void *copy = malloc(ret.ft->size);
            if (copy) memcpy(copy, rbuf_, ret.ft->size);
            wb_u64(&b, (uint64_t)(uintptr_t)copy);
        } else {
            uint8_t tmp[8];
            wb_typed(&b, ret.t, ret_value(ret.t, rbuf_, tmp));
        }
        wb_send(&b); wb_free(&b);
    }

out:
    if (strs) { for (unsigned i = 0; i < nargs; i++) free(strs[i]); }
    free(types); free(ftypes); free(vals); free(strs); free(store); free(rbuf_);
    arena_free(&arena);
}

static void op_call(uint32_t seq, rbuf *r)    { do_call(seq, r, 0); }
static void op_call_va(uint32_t seq, rbuf *r) { do_call(seq, r, 1); }

static void op_alloc(uint32_t seq, rbuf *r) {
    uint64_t size = rb_u64(r);
    if (!r->ok || size == 0) { send_error(seq, "bad size"); return; }

    void *ptr = calloc(1, (size_t)size);
    if (!ptr) { send_error(seq, "alloc failed"); return; }

    wbuf b; wb_init(&b);
    wb_u32(&b, seq); wb_u8(&b, STATUS_OK);
    wb_u64(&b, (uint64_t)(uintptr_t)ptr);
    wb_send(&b); wb_free(&b);
}

static void op_free(uint32_t seq, rbuf *r) {
    uint64_t addr = rb_u64(r);
    if (!r->ok) { send_error(seq, "bad request"); return; }
    free((void *)(uintptr_t)addr);
    send_ok_empty(seq);
}

static void op_read(uint32_t seq, rbuf *r) {
    uint64_t addr = rb_u64(r);
    uint8_t  t    = rb_u8(r);
    if (!r->ok) { send_error(seq, "bad request"); return; }

    void *ptr = (void *)(uintptr_t)addr;
    /* For string: ptr IS the char*, pass &ptr so wb_typed reads char** */
    void *src = (t == PT_STRING) ? (void *)&ptr : ptr;

    wbuf b; wb_init(&b);
    wb_u32(&b, seq); wb_u8(&b, STATUS_OK);
    wb_u8(&b, t);
    wb_typed(&b, t, src);
    wb_send(&b); wb_free(&b);
}

static void op_write(uint32_t seq, rbuf *r) {
    uint64_t addr = rb_u64(r);
    uint8_t  t    = rb_u8(r);
    if (!r->ok) { send_error(seq, "bad request"); return; }

    void *ptr = (void *)(uintptr_t)addr;
    char *str_buf = NULL;

    if (t == PT_STRING) {
        /* Write string bytes into the buffer at ptr */
        uint32_t len = rb_u32(r);
        if (len == 0xFFFFFFFFu) {
            *(void **)ptr = NULL;
        } else {
            const uint8_t *bytes = rb_bytes(r, len);
            if (!r->ok) { send_error(seq, "bad request"); return; }
            memcpy(ptr, bytes, len);
            ((char *)ptr)[len] = '\0';
        }
    } else {
        uint8_t buf[8] = {0};
        if (!rb_typed_arg(r, t, buf, &str_buf)) {
            send_error(seq, "bad value encoding"); return;
        }
        if (str_buf) free(str_buf);
        memcpy(ptr, buf, pt_size(t));
    }
    if (!r->ok) { send_error(seq, "bad request"); return; }
    send_ok_empty(seq);
}

static void op_read_bytes(uint32_t seq, rbuf *r) {
    uint64_t addr = rb_u64(r);
    uint32_t size = rb_u32(r);
    if (!r->ok || size == 0) { send_error(seq, "bad request"); return; }

    wbuf b; wb_init(&b);
    wb_u32(&b, seq); wb_u8(&b, STATUS_OK);
    wb_bytes(&b, (void *)(uintptr_t)addr, size);
    wb_send(&b); wb_free(&b);
}

static void op_write_bytes(uint32_t seq, rbuf *r) {
    uint64_t addr = rb_u64(r);
    uint32_t size = rb_u32(r);
    const uint8_t *data = rb_bytes(r, size);
    if (!r->ok) { send_error(seq, "bad request"); return; }
    memcpy((void *)(uintptr_t)addr, data, size);
    send_ok_empty(seq);
}

/* =========================================================
 * Main loop
 * ========================================================= */

int main(void) {
    redirect_stdio();

    for (;;) {
        /* Read 4-byte big-endian frame length */
        uint8_t hdr[4];
        if (!read_exact(hdr, 4)) break;   /* EOF = port closed */
        uint32_t len = ((uint32_t)hdr[0] << 24) | ((uint32_t)hdr[1] << 16) |
                       ((uint32_t)hdr[2] << 8)  |  (uint32_t)hdr[3];

        uint8_t *frame = malloc(len);
        if (!frame || !read_exact(frame, len)) break;

        rbuf r;
        rb_init(&r, frame, len);

        uint32_t seq = rb_u32(&r);
        uint8_t  op  = rb_u8(&r);

        switch (op) {
        case OP_LOAD_LIB:    op_load_lib(seq, &r);    break;
        case OP_CALL:        op_call(seq, &r);         break;
        case OP_ALLOC:       op_alloc(seq, &r);        break;
        case OP_FREE:        op_free(seq, &r);         break;
        case OP_READ:        op_read(seq, &r);         break;
        case OP_WRITE:       op_write(seq, &r);        break;
        case OP_READ_BYTES:  op_read_bytes(seq, &r);   break;
        case OP_WRITE_BYTES: op_write_bytes(seq, &r);  break;
        case OP_CALL_VA:     op_call_va(seq, &r);      break;
        default: {
            char msg[32];
            snprintf(msg, sizeof(msg), "unknown op: %u", op);
            send_error(seq, msg);
            break;
        }
        }

        free(frame);
    }
    return 0;
}
