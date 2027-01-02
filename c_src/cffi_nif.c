/*
 * cffi_nif.c — Erlang CFFI NIF core
 *
 * Resource types:
 *   cffi_lib   dlopen handle (GC → dlclose)
 *   cffi_ptr   void* wrapper (owned → GC free; borrowed → no-op)
 *              An owned pointer is the root of its allocation and knows its
 *              size. A pointer derived from it (ptr_add) keeps the root alive
 *              and is checked against the root's bounds and freed flag, so a
 *              stale or out-of-range access fails as an error. A read-write
 *              lock on the root keeps free/1 from racing an access. Pointers
 *              that come from C have no known size and are not checked; they
 *              keep the library they came from loaded.
 *              May hold a "parent" reference to an cffi_cb keeping it alive.
 *   cffi_fn    a bound C function: symbol, prepared cif, types (GC → free)
 *   cffi_cb    libffi closure (GC → ffi_closure_free)
 *   cffi_call  one pending C→Erlang callback invocation
 *
 * Type descriptors (from Erlang):
 *   Prim                 void | bool | int8 ... double | pointer | string
 *   {struct, [Desc]}     a struct passed or returned by value; arrays inside
 *                        it arrive flattened as repeated elements
 *
 * Errors: call, call_va and fn_call return {error, Reason}. The memory
 * functions raise {cffi, Reason}.
 *
 * Callback protocol (C→Erlang):
 *   1. cffi_nif:callback_new(RetType, ArgTypes, ServerPid)
 *        → {ok, {CbHandle :: resource, FuncPtr :: resource}}
 *   2. When C calls FuncPtr, the trampoline:
 *        a. marshals C args → Erlang terms
 *        b. makes a cffi_call resource that monitors ServerPid
 *        c. sends {cffi_callback, Call :: resource, ArgList} to ServerPid
 *        d. blocks until the call is answered or ServerPid goes down
 *   3. Server process calls Fun(Args...) and replies via:
 *        cffi_nif:callback_return(Call, RetVal)
 *   4. Trampoline wakes, fills C return buffer, returns to C. If the server
 *      is dead or dies before answering, the C caller gets a zero return.
 */

#include <erl_nif.h>
#include <ffi.h>
#include <dlfcn.h>
#include <pthread.h>

#include <limits.h>
#include <stddef.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <stdio.h>
#include <wchar.h>

/* =========================================================
 * Resource type declarations
 * ========================================================= */

static ErlNifResourceType *g_lib_rtype  = NULL;
static ErlNifResourceType *g_ptr_rtype  = NULL;
static ErlNifResourceType *g_cb_rtype   = NULL;
static ErlNifResourceType *g_call_rtype = NULL;
static ErlNifResourceType *g_fn_rtype   = NULL;

/* Library handle */
typedef struct {
    void *handle;
} cffi_lib_t;

/* Generic C pointer */
typedef struct cffi_ptr_s {
    void  *ptr;
    int    owned;    /* 1 → free on GC; 0 → borrowed */
    int    freed;    /* 1 → this allocation was freed by mem_free */
    size_t size;     /* owned: allocation size; otherwise 0 (unknown) */
    struct cffi_ptr_s *root; /* derived pointer: the owned allocation, kept */
    ErlNifRWLock *lock;      /* owned: held for access (read) and free (write) */
    cffi_lib_t *lib; /* pointer from C: the library it came from, kept */
    void  *parent;   /* if non-NULL: an cffi_cb_t* kept alive via enif_keep_resource */
} cffi_ptr_t;

/* Callback closure */
typedef struct {
    ffi_closure    *closure;
    void           *code_ptr;   /* the callable function pointer given to C */
    ffi_cif         cif;
    ffi_type      **arg_types;  /* heap-allocated array, length = nargs */
    unsigned        nargs;

    /* Type info needed by the trampoline */
    int            *arg_tids;   /* cffi_tid per arg */
    int             ret_tid;    /* cffi_tid for return */

    /* Erlang callback server process */
    ErlNifPid       server_pid;
} cffi_cb_t;

/* One pending callback invocation: the trampoline blocks on it until the
   server answers through callback_return or the server goes down. */
typedef struct {
    pthread_mutex_t lock;
    pthread_cond_t  cond;
    int             done;       /* 1 = answered or aborted */
    int             ret_tid;
    uint8_t         ret_buf[16];/* return value written by callback_return */
    ErlNifMonitor   mon;
} cffi_call_t;

/* The env of the NIF call running on this thread, for enif_send and
   enif_monitor_process from a callback trampoline. NULL on a thread that
   ERTS didn't create (a callback from a C library's own thread). */
static _Thread_local ErlNifEnv *tls_env = NULL;

/* =========================================================
 * Type system
 * ========================================================= */

typedef enum {
    T_VOID = 0,
    T_BOOL,
    T_INT8,  T_UINT8,
    T_INT16, T_UINT16,
    T_INT32, T_UINT32,
    T_INT64, T_UINT64,
    T_FLOAT, T_DOUBLE,
    T_POINTER,
    T_STRING,
    T_STRUCT,
    T_UNKNOWN = -1
} cffi_tid;

/* A parsed type: the tid says how values are marshaled, ft is libffi's. */
typedef struct {
    cffi_tid  tid;
    ffi_type *ft;
} tdesc;

/* Struct ffi_types built for one signature, freed together. */
typedef struct tblock {
    struct tblock *next;
    ffi_type       type;
    ffi_type      *elems[];
} tblock;

typedef struct { tblock *head; } arena_t;

static void arena_free(arena_t *a) {
    while (a->head) { tblock *n = a->head->next; free(a->head); a->head = n; }
}

/* Prepared signature of a C function */
typedef struct {
    tdesc      ret;
    unsigned   nargs;
    tdesc     *args;
    ffi_type **ftypes;
    ffi_cif    cif;
} cffi_sig_t;

static void sig_free(cffi_sig_t *s) {
    free(s->args); free(s->ftypes);
    s->args = NULL; s->ftypes = NULL;
}

/* A bound function */
typedef struct {
    cffi_lib_t *lib;
    void       *fn;
    cffi_sig_t  sig;
    arena_t     arena;
} cffi_fn_t;

/* =========================================================
 * Atom cache
 * ========================================================= */

static ERL_NIF_TERM am_ok, am_error, am_true, am_false, am_null;
static ERL_NIF_TERM am_void, am_bool;
static ERL_NIF_TERM am_int8, am_uint8, am_int16, am_uint16;
static ERL_NIF_TERM am_int32, am_uint32, am_int64, am_uint64;
static ERL_NIF_TERM am_float, am_double, am_pointer, am_string, am_struct;
static ERL_NIF_TERM am_not_found, am_bad_type, am_bad_arg, am_bad_args;
static ERL_NIF_TERM am_ffi_error;
static ERL_NIF_TERM am_not_owner, am_alloc_failed, am_library_closed;
static ERL_NIF_TERM am_bad_nfixed, am_freed, am_out_of_bounds, am_cffi;
static ERL_NIF_TERM am_already_returned;
static ERL_NIF_TERM am_cffi_callback;   /* message tag for callbacks */

#define MK_ATOM(n_) am_##n_ = enif_make_atom(env, #n_)

static void init_atoms(ErlNifEnv *env) {
    MK_ATOM(ok);   MK_ATOM(error);  MK_ATOM(true);  MK_ATOM(false);
    MK_ATOM(null); MK_ATOM(void);   MK_ATOM(bool);
    MK_ATOM(int8);   MK_ATOM(uint8);
    MK_ATOM(int16);  MK_ATOM(uint16);
    MK_ATOM(int32);  MK_ATOM(uint32);
    MK_ATOM(int64);  MK_ATOM(uint64);
    MK_ATOM(float);  MK_ATOM(double);
    MK_ATOM(pointer); MK_ATOM(string); MK_ATOM(struct);
    MK_ATOM(not_found); MK_ATOM(bad_type); MK_ATOM(bad_arg); MK_ATOM(bad_args);
    MK_ATOM(ffi_error); MK_ATOM(bad_nfixed);
    MK_ATOM(not_owner); MK_ATOM(alloc_failed); MK_ATOM(library_closed);
    MK_ATOM(freed); MK_ATOM(out_of_bounds); MK_ATOM(cffi);
    MK_ATOM(already_returned);
    MK_ATOM(cffi_callback);
}

static cffi_tid atom_to_tid(ERL_NIF_TERM a) {
    if (enif_is_identical(a, am_void))    return T_VOID;
    if (enif_is_identical(a, am_bool))    return T_BOOL;
    if (enif_is_identical(a, am_int8))    return T_INT8;
    if (enif_is_identical(a, am_uint8))   return T_UINT8;
    if (enif_is_identical(a, am_int16))   return T_INT16;
    if (enif_is_identical(a, am_uint16))  return T_UINT16;
    if (enif_is_identical(a, am_int32))   return T_INT32;
    if (enif_is_identical(a, am_uint32))  return T_UINT32;
    if (enif_is_identical(a, am_int64))   return T_INT64;
    if (enif_is_identical(a, am_uint64))  return T_UINT64;
    if (enif_is_identical(a, am_float))   return T_FLOAT;
    if (enif_is_identical(a, am_double))  return T_DOUBLE;
    if (enif_is_identical(a, am_pointer)) return T_POINTER;
    if (enif_is_identical(a, am_string))  return T_STRING;
    return T_UNKNOWN;
}

static ffi_type *tid_to_ffi(cffi_tid t) {
    switch (t) {
    case T_VOID:    return &ffi_type_void;
    case T_BOOL:    return &ffi_type_uint8;
    case T_INT8:    return &ffi_type_sint8;
    case T_UINT8:   return &ffi_type_uint8;
    case T_INT16:   return &ffi_type_sint16;
    case T_UINT16:  return &ffi_type_uint16;
    case T_INT32:   return &ffi_type_sint32;
    case T_UINT32:  return &ffi_type_uint32;
    case T_INT64:   return &ffi_type_sint64;
    case T_UINT64:  return &ffi_type_uint64;
    case T_FLOAT:   return &ffi_type_float;
    case T_DOUBLE:  return &ffi_type_double;
    case T_POINTER: return &ffi_type_pointer;
    case T_STRING:  return &ffi_type_pointer;
    default:        return NULL;
    }
}

static size_t tid_size(cffi_tid t) {
    switch (t) {
    case T_VOID:              return 0;
    case T_BOOL:
    case T_INT8:  case T_UINT8:  return 1;
    case T_INT16: case T_UINT16: return 2;
    case T_INT32: case T_UINT32: return 4;
    case T_INT64: case T_UINT64: return 8;
    case T_FLOAT:             return sizeof(float);
    case T_DOUBLE:            return sizeof(double);
    case T_POINTER:
    case T_STRING:            return sizeof(void *);
    default:                  return 0;
    }
}

static size_t desc_size(tdesc d) {
    return d.tid == T_STRUCT ? d.ft->size : tid_size(d.tid);
}

static int tid_is_small_int(cffi_tid t) {
    return t == T_BOOL || t == T_INT8 || t == T_UINT8 ||
           t == T_INT16 || t == T_UINT16;
}

#define MAX_STRUCT_DEPTH 16

/* Parse a type descriptor. Struct types are built in arena (NULL: structs
   refused). Returns 0, or -1 for a bad descriptor. */
static int parse_desc_depth(ErlNifEnv *env, ERL_NIF_TERM t, arena_t *arena,
                            tdesc *out, int depth) {
    int ar; const ERL_NIF_TERM *tup;
    if (enif_is_atom(env, t)) {
        out->tid = atom_to_tid(t);
        out->ft  = tid_to_ffi(out->tid);
        return out->ft ? 0 : -1;
    }
    if (!arena || depth >= MAX_STRUCT_DEPTH) return -1;
    if (!enif_get_tuple(env, t, &ar, &tup) || ar != 2 ||
        !enif_is_identical(tup[0], am_struct))
        return -1;
    unsigned n;
    if (!enif_get_list_length(env, tup[1], &n) || n == 0) return -1;
    tblock *b = calloc(1, sizeof(tblock) + (n + 1) * sizeof(ffi_type *));
    if (!b) return -1;
    b->next = arena->head; arena->head = b;
    b->type.type = FFI_TYPE_STRUCT;
    b->type.elements = b->elems;
    ERL_NIF_TERM head, tail = tup[1];
    for (unsigned i = 0; enif_get_list_cell(env, tail, &head, &tail); i++) {
        tdesc e;
        if (parse_desc_depth(env, head, arena, &e, depth + 1) != 0) return -1;
        if (e.tid == T_VOID) return -1;
        b->elems[i] = e.ft;
    }
    b->elems[n] = NULL;
    out->tid = T_STRUCT;
    out->ft  = &b->type;
    return 0;
}

static int parse_desc(ErlNifEnv *env, ERL_NIF_TERM t, arena_t *arena, tdesc *out) {
    return parse_desc_depth(env, t, arena, out, 0);
}

/* libffi fills in a struct type's size and alignment when a cif uses it. */
static int init_struct_type(ffi_type *ft) {
    ffi_cif cif;
    return ffi_prep_cif(&cif, FFI_DEFAULT_ABI, 0, ft, NULL) == FFI_OK ? 0 : -1;
}

/* =========================================================
 * Destructors
 * ========================================================= */

static void lib_dtor(ErlNifEnv *env, void *obj) {
    (void)env;
    cffi_lib_t *lib = (cffi_lib_t *)obj;
    if (lib->handle) { dlclose(lib->handle); lib->handle = NULL; }
}

static void ptr_dtor(ErlNifEnv *env, void *obj) {
    (void)env;
    cffi_ptr_t *p = (cffi_ptr_t *)obj;
    if (p->owned && p->ptr) { free(p->ptr); p->ptr = NULL; p->owned = 0; }
    if (p->lock)            { enif_rwlock_destroy(p->lock); p->lock = NULL; }
    if (p->root)            { enif_release_resource(p->root); p->root = NULL; }
    if (p->lib)             { enif_release_resource(p->lib); p->lib = NULL; }
    if (p->parent)          { enif_release_resource(p->parent); p->parent = NULL; }
}

static void fn_dtor(ErlNifEnv *env, void *obj) {
    (void)env;
    cffi_fn_t *f = (cffi_fn_t *)obj;
    sig_free(&f->sig);
    arena_free(&f->arena);
    if (f->lib) { enif_release_resource(f->lib); f->lib = NULL; }
}

static void cb_dtor(ErlNifEnv *env, void *obj) {
    (void)env;
    cffi_cb_t *cb = (cffi_cb_t *)obj;
    if (cb->closure) { ffi_closure_free(cb->closure); cb->closure = NULL; }
    free(cb->arg_types);
    free(cb->arg_tids);
}

static void call_dtor(ErlNifEnv *env, void *obj) {
    (void)env;
    cffi_call_t *c = (cffi_call_t *)obj;
    pthread_mutex_destroy(&c->lock);
    pthread_cond_destroy(&c->cond);
}

/* The callback server went down: release the trampoline waiting on it. */
static void call_down(ErlNifEnv *env, void *obj, ErlNifPid *pid,
                      ErlNifMonitor *mon) {
    (void)env; (void)pid; (void)mon;
    cffi_call_t *c = (cffi_call_t *)obj;
    pthread_mutex_lock(&c->lock);
    if (!c->done) {
        memset(c->ret_buf, 0, sizeof(c->ret_buf));
        c->done = 1;
        pthread_cond_signal(&c->cond);
    }
    pthread_mutex_unlock(&c->lock);
}

/* =========================================================
 * Errors
 * ========================================================= */

static ERL_NIF_TERM err_tuple(ErlNifEnv *env, ERL_NIF_TERM reason) {
    return enif_make_tuple2(env, am_error, reason);
}

/* Memory functions raise {cffi, Reason}. */
static ERL_NIF_TERM raise(ErlNifEnv *env, ERL_NIF_TERM reason) {
    return enif_raise_exception(env, enif_make_tuple2(env, am_cffi, reason));
}

/* =========================================================
 * Pointers
 * ========================================================= */

static cffi_ptr_t *new_ptr(void) {
    cffi_ptr_t *p = enif_alloc_resource(g_ptr_rtype, sizeof(cffi_ptr_t));
    if (p) memset(p, 0, sizeof(*p));
    return p;
}

static ERL_NIF_TERM ptr_term(ErlNifEnv *env, cffi_ptr_t *p) {
    ERL_NIF_TERM t = enif_make_resource(env, p);
    enif_release_resource(p);
    return t;
}

/* An owned, zeroed allocation of size bytes, or NULL. */
static cffi_ptr_t *new_owned(size_t size) {
    cffi_ptr_t *p = new_ptr();
    if (!p) return NULL;
    p->ptr  = calloc(1, size);
    p->lock = enif_rwlock_create("cffi_ptr");
    if (!p->ptr || !p->lock) { enif_release_resource(p); return NULL; }
    p->owned = 1; p->size = size;
    return p;
}

/* A borrowed pointer that keeps lib (may be NULL) loaded. */
static cffi_ptr_t *new_borrowed(void *raw, cffi_lib_t *lib) {
    cffi_ptr_t *p = new_ptr();
    if (!p) return NULL;
    p->ptr = raw;
    if (lib) { p->lib = lib; enif_keep_resource(lib); }
    return p;
}

/* The allocation a pointer belongs to, or NULL if its size is unknown. */
static cffi_ptr_t *ptr_root(cffi_ptr_t *p) {
    if (p->root) return p->root;
    return p->size ? p : NULL;
}

static int ptr_is_freed(cffi_ptr_t *p) {
    return p->freed || (p->root && p->root->freed);
}

/* Shared access to p's allocation: free/1 waits until it is released. */
static ErlNifRWLock *ptr_rlock(cffi_ptr_t *p) {
    cffi_ptr_t *r = ptr_root(p);
    ErlNifRWLock *l = r ? r->lock : NULL;
    if (l) enif_rwlock_rlock(l);
    return l;
}

static void ptr_runlock(ErlNifRWLock *l) {
    if (l) enif_rwlock_runlock(l);
}

/* Bytes that may be accessed at p, or SIZE_MAX if unknown. Sets *err and
   returns 0 if p is null, freed or outside its allocation. */
static size_t ptr_avail(cffi_ptr_t *p, ERL_NIF_TERM *err) {
    cffi_ptr_t *r = ptr_root(p);
    if (ptr_is_freed(p)) { *err = am_freed; return 0; }
    if (!p->ptr) { *err = am_null; return 0; }
    if (!r) return SIZE_MAX;
    uintptr_t base = (uintptr_t)r->ptr, at = (uintptr_t)p->ptr;
    if (at < base || at - base >= r->size) { *err = am_out_of_bounds; return 0; }
    return r->size - (size_t)(at - base);
}

/* p->ptr if n bytes at it may be accessed, else NULL with *err set. */
static void *ptr_check(cffi_ptr_t *p, size_t n, ERL_NIF_TERM *err) {
    size_t avail = ptr_avail(p, err);
    if (!avail) return NULL;
    if (n > avail) { *err = am_out_of_bounds; return NULL; }
    return p->ptr;
}

/* The library a pointer read through p should keep loaded. */
static cffi_lib_t *ptr_lib(cffi_ptr_t *p) {
    if (p->lib) return p->lib;
    return p->root ? p->root->lib : NULL;
}

/* =========================================================
 * Marshaling
 * ========================================================= */

/*
 * marshal_arg: Erlang term → raw C bytes in dst (at least 8 bytes, or the
 * struct's size). For T_STRING: allocates a NUL-terminated copy → *str_out
 * (caller frees). Returns 0 on success, -1 on a bad value.
 */
static int marshal_arg(ErlNifEnv *env, tdesc d,
                       ERL_NIF_TERM val, void *dst, char **str_out) {
    ErlNifSInt64 i64;
    ErlNifUInt64 u64;
    double dbl;
    cffi_ptr_t *p;
    ErlNifBinary bin;

    *str_out = NULL;

    switch (d.tid) {
    case T_BOOL:
        if (!enif_get_uint64(env, val, &u64)) {
            if (enif_is_identical(val, am_true))  u64 = 1;
            else if (enif_is_identical(val, am_false)) u64 = 0;
            else return -1;
        }
        *(uint8_t *)dst = (uint8_t)(u64 ? 1 : 0); return 0;
    case T_INT8:
        if (!enif_get_int64(env, val, &i64))  return -1;
        *(int8_t  *)dst = (int8_t)i64;         return 0;
    case T_UINT8:
        if (!enif_get_uint64(env, val, &u64)) return -1;
        *(uint8_t *)dst = (uint8_t)u64;        return 0;
    case T_INT16:
        if (!enif_get_int64(env, val, &i64))  return -1;
        *(int16_t *)dst = (int16_t)i64;        return 0;
    case T_UINT16:
        if (!enif_get_uint64(env, val, &u64)) return -1;
        *(uint16_t*)dst = (uint16_t)u64;       return 0;
    case T_INT32:
        if (!enif_get_int64(env, val, &i64))  return -1;
        *(int32_t *)dst = (int32_t)i64;        return 0;
    case T_UINT32:
        if (!enif_get_uint64(env, val, &u64)) return -1;
        *(uint32_t*)dst = (uint32_t)u64;       return 0;
    case T_INT64:
        if (!enif_get_int64(env, val, &i64))  return -1;
        *(int64_t *)dst = i64;                 return 0;
    case T_UINT64:
        if (!enif_get_uint64(env, val, &u64)) return -1;
        *(uint64_t*)dst = u64;                 return 0;
    case T_FLOAT:
        if (!enif_get_double(env, val, &dbl)) return -1;
        *(float   *)dst = (float)dbl;          return 0;
    case T_DOUBLE:
        if (!enif_get_double(env, val, &dbl)) return -1;
        *(double  *)dst = dbl;                 return 0;
    case T_POINTER:
        if (enif_is_identical(val, am_null)) { *(void **)dst = NULL; return 0; }
        if (!enif_get_resource(env, val, g_ptr_rtype, (void **)&p)) return -1;
        if (ptr_is_freed(p)) return -1;
        *(void **)dst = p->ptr;                return 0;
    case T_STRING:
        if (enif_is_identical(val, am_null)) { *(void **)dst = NULL; return 0; }
        if (!enif_inspect_iolist_as_binary(env, val, &bin)) return -1;
        if (memchr(bin.data, '\0', bin.size)) return -1;  /* would truncate */
        *str_out = (char *)malloc(bin.size + 1);
        if (!*str_out) return -1;
        memcpy(*str_out, bin.data, bin.size);
        (*str_out)[bin.size] = '\0';
        *(char **)dst = *str_out;              return 0;
    case T_STRUCT:
        /* The struct's bytes, laid out as C lays them out. */
        if (!enif_inspect_binary(env, val, &bin) || bin.size != d.ft->size)
            return -1;
        memcpy(dst, bin.data, bin.size);       return 0;
    default:
        return -1;
    }
}

/* marshal_ret: C value at src → Erlang term. src is a pointer to the value.
   A pointer result keeps lib (may be NULL) loaded. */
static ERL_NIF_TERM marshal_ret(ErlNifEnv *env, tdesc d, void *src,
                                cffi_lib_t *lib) {
    switch (d.tid) {
    case T_VOID:   return am_ok;
    case T_BOOL:   return *(uint8_t *)src ? am_true : am_false;
    case T_INT8:   return enif_make_int64(env,  *(int8_t   *)src);
    case T_UINT8:  return enif_make_uint64(env, *(uint8_t  *)src);
    case T_INT16:  return enif_make_int64(env,  *(int16_t  *)src);
    case T_UINT16: return enif_make_uint64(env, *(uint16_t *)src);
    case T_INT32:  return enif_make_int64(env,  *(int32_t  *)src);
    case T_UINT32: return enif_make_uint64(env, *(uint32_t *)src);
    case T_INT64:  return enif_make_int64(env,  *(int64_t  *)src);
    case T_UINT64: return enif_make_uint64(env, *(uint64_t *)src);
    case T_FLOAT:  return enif_make_double(env, (double)*(float  *)src);
    case T_DOUBLE: return enif_make_double(env, *(double *)src);
    case T_POINTER: {
        void *raw = *(void **)src;
        if (!raw) return am_null;
        cffi_ptr_t *res = new_borrowed(raw, lib);
        if (!res) return am_null;
        return ptr_term(env, res);
    }
    case T_STRING: {
        char *str = *(char **)src;
        if (!str) return am_null;
        size_t slen = strlen(str);
        ERL_NIF_TERM bin_term;
        memcpy(enif_make_new_binary(env, slen, &bin_term), str, slen);
        return bin_term;
    }
    case T_STRUCT: {
        /* A struct result is copied into memory the caller owns. */
        cffi_ptr_t *res = new_owned(d.ft->size);
        if (!res) return am_null;
        memcpy(res->ptr, src, d.ft->size);
        return ptr_term(env, res);
    }
    default:
        return am_error;
    }
}

/* libffi returns integers narrower than a register as a full ffi_arg.
   Narrow it into tmp, so the value is right on any byte order. */
static void *ret_value(cffi_tid tid, void *buf, uint8_t *tmp) {
    ffi_arg v;
    if (!tid_is_small_int(tid) && !(tid == T_INT32 || tid == T_UINT32))
        return buf;
    if (tid_size(tid) >= sizeof(ffi_arg)) return buf;
    memcpy(&v, buf, sizeof(v));
    switch (tid) {
    case T_BOOL: case T_UINT8: *(uint8_t  *)tmp = (uint8_t)v;  break;
    case T_INT8:   *(int8_t   *)tmp = (int8_t)v;   break;
    case T_UINT16: *(uint16_t *)tmp = (uint16_t)v; break;
    case T_INT16:  *(int16_t  *)tmp = (int16_t)v;  break;
    case T_UINT32: *(uint32_t *)tmp = (uint32_t)v; break;
    case T_INT32:  *(int32_t  *)tmp = (int32_t)v;  break;
    default: break;
    }
    return tmp;
}

/* =========================================================
 * Signatures and calls
 * ========================================================= */

/* Parse the return type and argument types of a call and prepare its cif.
   With pairs, list holds {Type, Value} tuples; otherwise types.
   nfixed < 0: not variadic. Returns 0, or -1 with *reason set. */
static int sig_parse(ErlNifEnv *env, cffi_sig_t *s, arena_t *arena,
                     ERL_NIF_TERM ret, ERL_NIF_TERM list, int pairs,
                     int nfixed, ERL_NIF_TERM *reason) {
    memset(s, 0, sizeof(*s));
    if (parse_desc(env, ret, arena, &s->ret) != 0) {
        *reason = enif_make_tuple2(env, am_bad_type, ret); return -1;
    }
    if (!enif_get_list_length(env, list, &s->nargs)) {
        *reason = am_bad_args; return -1;
    }
    if (nfixed >= 0 && (nfixed < 1 || (unsigned)nfixed > s->nargs)) {
        *reason = enif_make_tuple2(env, am_bad_nfixed, enif_make_int(env, nfixed));
        return -1;
    }
    if (s->nargs) {
        s->args   = calloc(s->nargs, sizeof(tdesc));
        s->ftypes = calloc(s->nargs, sizeof(ffi_type *));
        if (!s->args || !s->ftypes) { *reason = am_alloc_failed; goto fail; }
    }
    ERL_NIF_TERM head, tail = list;
    for (unsigned i = 0; enif_get_list_cell(env, tail, &head, &tail); i++) {
        ERL_NIF_TERM t = head;
        if (pairs) {
            int ar; const ERL_NIF_TERM *pair;
            if (!enif_get_tuple(env, head, &ar, &pair) || ar != 2) {
                *reason = enif_make_tuple2(env, am_bad_arg, head); goto fail;
            }
            t = pair[0];
        }
        tdesc d;
        if (parse_desc(env, t, arena, &d) != 0 || d.tid == T_VOID) {
            *reason = enif_make_tuple2(env, am_bad_type, t); goto fail;
        }
        /* C default argument promotions for variadic arguments */
        if (nfixed >= 0 && i >= (unsigned)nfixed) {
            if (d.tid == T_FLOAT) d.tid = T_DOUBLE;
            else if (d.tid == T_BOOL || d.tid == T_INT8 || d.tid == T_INT16)
                d.tid = T_INT32;
            else if (d.tid == T_UINT8 || d.tid == T_UINT16) d.tid = T_UINT32;
            if (d.tid != T_STRUCT) d.ft = tid_to_ffi(d.tid);
        }
        s->args[i] = d;
        s->ftypes[i] = d.ft;
    }
    ffi_status st = nfixed < 0
        ? ffi_prep_cif(&s->cif, FFI_DEFAULT_ABI, s->nargs, s->ret.ft,
                       s->nargs ? s->ftypes : NULL)
        : ffi_prep_cif_var(&s->cif, FFI_DEFAULT_ABI, (unsigned)nfixed,
                           s->nargs, s->ret.ft, s->ftypes);
    if (st != FFI_OK) {
        *reason = enif_make_tuple2(env, am_ffi_error, enif_make_int(env, (int)st));
        goto fail;
    }
    return 0;
fail:
    sig_free(s);
    return -1;
}

static size_t round16(size_t n) { return (n + 15) & ~(size_t)15; }

/* Call fn with the values in list (with pairs: the second element of each
   {Type, Value}). Returns {ok, Result} or {error, Reason}. */
static ERL_NIF_TERM invoke(ErlNifEnv *env, void *fn, cffi_sig_t *s,
                           cffi_lib_t *lib, ERL_NIF_TERM list, int pairs) {
    unsigned n = s->nargs, len;
    ERL_NIF_TERM result;

    if (!enif_get_list_length(env, list, &len) || len != n)
        return err_tuple(env, am_bad_args);

    size_t total = 0;
    for (unsigned i = 0; i < n; i++) {
        size_t sz = desc_size(s->args[i]);
        total += round16(sz > 8 ? sz : 8);
    }
    size_t rsz = desc_size(s->ret);
    if (rsz < 2 * sizeof(ffi_arg)) rsz = 2 * sizeof(ffi_arg);
    rsz = round16(rsz);

    /* One block: [arg values][arg pointers][string copies][return value] */
    size_t ptrs = round16(n * (sizeof(void *) + sizeof(char *)));
    size_t need = total + ptrs + rsz;
    _Alignas(16) uint8_t stack[512];
    uint8_t *mem = need <= sizeof(stack) ? stack : malloc(need);
    if (!mem) return err_tuple(env, am_alloc_failed);
    memset(mem, 0, need);
    uint8_t *store = mem;
    void   **avals = (void **)(mem + total);
    char   **strs  = (char **)(avals + n);
    uint8_t *rbuf  = mem + total + ptrs;

    ERL_NIF_TERM head, tail = list;
    size_t off = 0;
    for (unsigned i = 0; enif_get_list_cell(env, tail, &head, &tail); i++) {
        ERL_NIF_TERM v = head;
        if (pairs) {
            int ar; const ERL_NIF_TERM *pair;
            enif_get_tuple(env, head, &ar, &pair);   /* checked by sig_parse */
            v = pair[1];
        }
        avals[i] = store + off;
        size_t sz = desc_size(s->args[i]);
        off += round16(sz > 8 ? sz : 8);
        if (marshal_arg(env, s->args[i], v, avals[i], &strs[i]) != 0) {
            result = err_tuple(env, enif_make_tuple2(env, am_bad_type, head));
            goto out;
        }
    }

    {
        ErlNifEnv *saved = tls_env; tls_env = env;
        ffi_call(&s->cif, FFI_FN(fn), rbuf, n ? avals : NULL);
        tls_env = saved;
        uint8_t tmp[8];
        result = enif_make_tuple2(env, am_ok,
            marshal_ret(env, s->ret, ret_value(s->ret.tid, rbuf, tmp), lib));
    }

out:
    for (unsigned i = 0; i < n; i++) free(strs[i]);
    if (mem != stack) free(mem);
    return result;
}

/* Look up func_name in lib. Returns the symbol, or NULL with *reason. */
static void *lookup_symbol(ErlNifEnv *env, cffi_lib_t *lib, ERL_NIF_TERM name,
                           ERL_NIF_TERM *reason) {
    char func_name[512];
    if (!lib->handle) { *reason = am_library_closed; return NULL; }
    if (!enif_get_string(env, name, func_name, sizeof(func_name), ERL_NIF_UTF8)) {
        *reason = enif_make_tuple2(env, am_bad_arg, name); return NULL;
    }
    dlerror();
    void *fn = dlsym(lib->handle, func_name);
    if (!fn) {
        const char *err = dlerror();
        *reason = enif_make_tuple2(env, am_not_found,
            enif_make_string(env, err ? err : func_name, ERL_NIF_UTF8));
    }
    return fn;
}

/* call(Lib, Name, Ret, [{Type, Val}]) and call_va(..., NFixed, ...) */
static ERL_NIF_TERM do_call(ErlNifEnv *env, ERL_NIF_TERM lib_t, ERL_NIF_TERM name,
                            ERL_NIF_TERM ret, ERL_NIF_TERM args, int nfixed) {
    cffi_lib_t *lib;
    ERL_NIF_TERM reason;
    if (!enif_get_resource(env, lib_t, g_lib_rtype, (void **)&lib))
        return enif_make_badarg(env);
    void *fn = lookup_symbol(env, lib, name, &reason);
    if (!fn) return err_tuple(env, reason);

    arena_t arena = {NULL};
    cffi_sig_t sig;
    ERL_NIF_TERM result;
    if (sig_parse(env, &sig, &arena, ret, args, 1, nfixed, &reason) != 0)
        result = err_tuple(env, reason);
    else {
        result = invoke(env, fn, &sig, lib, args, 1);
        sig_free(&sig);
    }
    arena_free(&arena);
    return result;
}

static ERL_NIF_TERM nif_call(ErlNifEnv *env, int argc, const ERL_NIF_TERM argv[]) {
    (void)argc;
    return do_call(env, argv[0], argv[1], argv[2], argv[3], -1);
}

static ERL_NIF_TERM nif_call_va(ErlNifEnv *env, int argc, const ERL_NIF_TERM argv[]) {
    int nfixed;
    (void)argc;
    if (!enif_get_int(env, argv[3], &nfixed)) return enif_make_badarg(env);
    if (nfixed < 1)
        return err_tuple(env, enif_make_tuple2(env, am_bad_nfixed, argv[3]));
    return do_call(env, argv[0], argv[1], argv[2], argv[4], nfixed);
}

/* fn_bind(Lib, Name, Ret, [Type], NFixed) -> {ok, Fn} | {error, Reason}
   NFixed is -1 for a function that isn't variadic. */
static ERL_NIF_TERM nif_fn_bind(ErlNifEnv *env, int argc, const ERL_NIF_TERM argv[]) {
    cffi_lib_t *lib;
    int nfixed;
    ERL_NIF_TERM reason;
    (void)argc;
    if (!enif_get_resource(env, argv[0], g_lib_rtype, (void **)&lib) ||
        !enif_get_int(env, argv[4], &nfixed))
        return enif_make_badarg(env);
    void *fn = lookup_symbol(env, lib, argv[1], &reason);
    if (!fn) return err_tuple(env, reason);

    cffi_fn_t *f = enif_alloc_resource(g_fn_rtype, sizeof(cffi_fn_t));
    if (!f) return err_tuple(env, am_alloc_failed);
    memset(f, 0, sizeof(*f));
    if (sig_parse(env, &f->sig, &f->arena, argv[2], argv[3], 0,
                  nfixed < 0 ? -1 : nfixed, &reason) != 0) {
        enif_release_resource(f);
        return err_tuple(env, reason);
    }
    f->fn = fn;
    f->lib = lib; enif_keep_resource(lib);
    ERL_NIF_TERM t = enif_make_resource(env, f);
    enif_release_resource(f);
    return enif_make_tuple2(env, am_ok, t);
}

/* fn_call(Fn, [Val]) -> {ok, Result} | {error, Reason}. Registered three
   times: on a dirty CPU scheduler, a dirty IO scheduler and a normal one. */
static ERL_NIF_TERM nif_fn_call(ErlNifEnv *env, int argc, const ERL_NIF_TERM argv[]) {
    cffi_fn_t *f;
    (void)argc;
    if (!enif_get_resource(env, argv[0], g_fn_rtype, (void **)&f))
        return enif_make_badarg(env);
    if (!f->lib->handle) return err_tuple(env, am_library_closed);
    return invoke(env, f->fn, &f->sig, f->lib, argv[1], 0);
}

/* =========================================================
 * NIF: lib_open/1
 * ========================================================= */
static ERL_NIF_TERM nif_lib_open(ErlNifEnv *env, int argc,
                                  const ERL_NIF_TERM argv[]) {
    char path[4096];
    (void)argc;
    if (!enif_get_string(env, argv[0], path, sizeof(path), ERL_NIF_UTF8))
        return enif_make_badarg(env);

    dlerror();
    void *handle = dlopen(path, RTLD_LAZY | RTLD_LOCAL);
    if (!handle) {
        const char *err = dlerror();
        return err_tuple(env, enif_make_string(env, err ? err : "unknown", ERL_NIF_UTF8));
    }

    cffi_lib_t *lib = enif_alloc_resource(g_lib_rtype, sizeof(cffi_lib_t));
    if (!lib) { dlclose(handle); return err_tuple(env, am_alloc_failed); }
    lib->handle = handle;

    ERL_NIF_TERM res = enif_make_resource(env, lib);
    enif_release_resource(lib);
    return enif_make_tuple2(env, am_ok, res);
}

/* =========================================================
 * Memory: alloc, free, read, write
 * ========================================================= */

static ERL_NIF_TERM nif_mem_alloc(ErlNifEnv *env, int argc,
                                   const ERL_NIF_TERM argv[]) {
    ErlNifUInt64 size;
    (void)argc;
    if (!enif_get_uint64(env, argv[0], &size) || size == 0 || size > SIZE_MAX)
        return enif_make_badarg(env);
    cffi_ptr_t *p = new_owned((size_t)size);
    if (!p) return raise(env, am_alloc_failed);
    return ptr_term(env, p);
}

static ERL_NIF_TERM nif_mem_free(ErlNifEnv *env, int argc,
                                  const ERL_NIF_TERM argv[]) {
    cffi_ptr_t *p;
    (void)argc;
    if (!enif_get_resource(env, argv[0], g_ptr_rtype, (void **)&p))
        return enif_make_badarg(env);
    if (!p->lock) return raise(env, ptr_is_freed(p) ? am_freed : am_not_owner);
    enif_rwlock_rwlock(p->lock);
    int was_freed = p->freed;
    if (!was_freed) {
        free(p->ptr); p->ptr = NULL; p->owned = 0; p->freed = 1;
    }
    enif_rwlock_rwunlock(p->lock);
    return was_freed ? raise(env, am_freed) : am_ok;
}

static int get_ptr(ErlNifEnv *env, ERL_NIF_TERM t, cffi_ptr_t **p) {
    return enif_get_resource(env, t, g_ptr_rtype, (void **)p);
}

/* Primitive type for a memory access, or T_UNKNOWN. */
static cffi_tid mem_tid(ERL_NIF_TERM t) {
    cffi_tid tid = atom_to_tid(t);
    return tid == T_VOID ? T_UNKNOWN : tid;
}

/* mem_read(Ptr, Type):
     string  → the NUL-terminated bytes at Ptr
     pointer → the pointer stored at Ptr
     numeric → the value at Ptr */
static ERL_NIF_TERM nif_mem_read(ErlNifEnv *env, int argc,
                                  const ERL_NIF_TERM argv[]) {
    cffi_ptr_t *p;
    (void)argc;
    if (!get_ptr(env, argv[0], &p)) return enif_make_badarg(env);
    cffi_tid tid = mem_tid(argv[1]);
    if (tid == T_UNKNOWN) return raise(env, enif_make_tuple2(env, am_bad_type, argv[1]));

    ERL_NIF_TERM err = 0, result = 0;
    int ok = 0;
    ErlNifRWLock *l = ptr_rlock(p);
    if (tid == T_STRING) {
        size_t avail = ptr_avail(p, &err);
        if (avail) {
            const char *s = p->ptr;
            const char *nul = avail == SIZE_MAX ? s + strlen(s) : memchr(s, '\0', avail);
            if (!nul) err = am_out_of_bounds;
            else {
                size_t len = (size_t)(nul - s);
                memcpy(enif_make_new_binary(env, len, &result), s, len);
                ok = 1;
            }
        }
    } else {
        tdesc d = { tid, tid_to_ffi(tid) };
        void *src = ptr_check(p, tid_size(tid), &err);
        if (src) { result = marshal_ret(env, d, src, ptr_lib(p)); ok = 1; }
    }
    ptr_runlock(l);
    return ok ? result : raise(env, err);
}

static ERL_NIF_TERM nif_mem_write(ErlNifEnv *env, int argc,
                                   const ERL_NIF_TERM argv[]) {
    cffi_ptr_t *p;
    ErlNifBinary bin;
    (void)argc;
    if (!get_ptr(env, argv[0], &p)) return enif_make_badarg(env);
    cffi_tid tid = mem_tid(argv[1]);
    if (tid == T_UNKNOWN) return raise(env, enif_make_tuple2(env, am_bad_type, argv[1]));
    ERL_NIF_TERM val = argv[2];

    /* Convert the value before touching memory */
    uint8_t buf[8] = {0};
    const void *src = buf;
    size_t n;
    if (tid == T_STRING) {
        /* The string's bytes and a NUL go into the memory at Ptr. */
        if (!enif_inspect_iolist_as_binary(env, val, &bin))
            return raise(env, enif_make_tuple2(env, am_bad_arg, val));
        src = bin.data; n = bin.size + 1;
    } else if (tid == T_POINTER) {
        void *raw = NULL;
        cffi_ptr_t *src_p;
        if (!enif_is_identical(val, am_null)) {
            if (!get_ptr(env, val, &src_p))
                return raise(env, enif_make_tuple2(env, am_bad_arg, val));
            if (ptr_is_freed(src_p)) return raise(env, am_freed);
            raw = src_p->ptr;
        }
        memcpy(buf, &raw, sizeof(raw)); n = sizeof(raw);
    } else {
        char *str_buf = NULL;
        tdesc d = { tid, tid_to_ffi(tid) };
        if (marshal_arg(env, d, val, buf, &str_buf) != 0)
            return raise(env, enif_make_tuple2(env, am_bad_arg, val));
        n = tid_size(tid);
    }

    ERL_NIF_TERM err = 0;
    ErlNifRWLock *l = ptr_rlock(p);
    void *dst = ptr_check(p, n, &err);
    if (dst) {
        if (tid == T_STRING) {
            memcpy(dst, src, n - 1);
            ((char *)dst)[n - 1] = '\0';
        } else {
            memcpy(dst, src, n);
        }
    }
    ptr_runlock(l);
    return dst ? am_ok : raise(env, err);
}

static ERL_NIF_TERM nif_mem_read_bytes(ErlNifEnv *env, int argc,
                                        const ERL_NIF_TERM argv[]) {
    cffi_ptr_t  *p;
    ErlNifUInt64 size;
    (void)argc;
    if (!get_ptr(env, argv[0], &p) || !enif_get_uint64(env, argv[1], &size) ||
        size > SIZE_MAX)
        return enif_make_badarg(env);

    ERL_NIF_TERM err = 0, bin_term = 0;
    ErlNifRWLock *l = ptr_rlock(p);
    void *src = size == 0 ? (ptr_avail(p, &err) ? p->ptr : NULL)
                          : ptr_check(p, (size_t)size, &err);
    if (src) memcpy(enif_make_new_binary(env, (size_t)size, &bin_term), src, (size_t)size);
    ptr_runlock(l);
    return src ? bin_term : raise(env, err);
}

static ERL_NIF_TERM nif_mem_write_bytes(ErlNifEnv *env, int argc,
                                         const ERL_NIF_TERM argv[]) {
    cffi_ptr_t *p;
    ErlNifBinary bin;
    (void)argc;
    if (!get_ptr(env, argv[0], &p) || !enif_inspect_iolist_as_binary(env, argv[1], &bin))
        return enif_make_badarg(env);

    ERL_NIF_TERM err = 0;
    ErlNifRWLock *l = ptr_rlock(p);
    void *dst = bin.size == 0 ? (ptr_avail(p, &err) ? p->ptr : NULL)
                              : ptr_check(p, bin.size, &err);
    if (dst && bin.size) memcpy(dst, bin.data, bin.size);
    ptr_runlock(l);
    return dst ? am_ok : raise(env, err);
}

/* =========================================================
 * Pointers: ptr_add/2, ptr_null/0, ptr_is_null/1
 * ========================================================= */
static ERL_NIF_TERM nif_ptr_add(ErlNifEnv *env, int argc,
                                 const ERL_NIF_TERM argv[]) {
    cffi_ptr_t *p;
    ErlNifSInt64 offset;
    (void)argc;
    if (!get_ptr(env, argv[0], &p) || !enif_get_int64(env, argv[1], &offset))
        return enif_make_badarg(env);
    if (ptr_is_freed(p)) return raise(env, am_freed);
    if (!p->ptr) return raise(env, am_null);

    cffi_ptr_t *newp = new_ptr();
    if (!newp) return raise(env, am_alloc_failed);
    /* Integer arithmetic: the result may lie outside the allocation; it is
       checked when it is used. */
    newp->ptr = (void *)((uintptr_t)p->ptr + (uintptr_t)offset);
    cffi_ptr_t *root = ptr_root(p);
    if (root) { newp->root = root; enif_keep_resource(root); }
    cffi_lib_t *lib = ptr_lib(p);
    if (lib) { newp->lib = lib; enif_keep_resource(lib); }
    return ptr_term(env, newp);
}

static ERL_NIF_TERM nif_ptr_null(ErlNifEnv *env, int argc,
                                  const ERL_NIF_TERM argv[]) {
    (void)argc; (void)argv;
    cffi_ptr_t *p = new_ptr();
    if (!p) return raise(env, am_alloc_failed);
    return ptr_term(env, p);
}

static ERL_NIF_TERM nif_ptr_is_null(ErlNifEnv *env, int argc,
                                     const ERL_NIF_TERM argv[]) {
    cffi_ptr_t *p;
    (void)argc;
    if (enif_is_identical(argv[0], am_null)) return am_true;
    if (!get_ptr(env, argv[0], &p)) return enif_make_badarg(env);
    return p->ptr ? am_false : am_true;
}

/* =========================================================
 * Types: type_info/1, native_types/0
 * ========================================================= */

/* type_info(Desc) -> {Size, Align}, as this platform's C compiler and
   libffi lay the type out. */
static ERL_NIF_TERM nif_type_info(ErlNifEnv *env, int argc,
                                   const ERL_NIF_TERM argv[]) {
    arena_t arena = {NULL};
    tdesc d;
    ERL_NIF_TERM result;
    (void)argc;
    if (parse_desc(env, argv[0], &arena, &d) != 0) {
        result = enif_make_badarg(env);
    } else if (d.tid == T_VOID) {
        result = enif_make_tuple2(env, enif_make_uint(env, 0), enif_make_uint(env, 1));
    } else if (d.tid == T_STRUCT && init_struct_type(d.ft) != 0) {
        result = enif_make_badarg(env);
    } else {
        result = enif_make_tuple2(env, enif_make_uint64(env, d.ft->size),
                                  enif_make_uint(env, d.ft->alignment));
    }
    arena_free(&arena);
    return result;
}

static ERL_NIF_TERM int_type(ErlNifEnv *env, size_t size, int is_signed) {
    static const char *s[] = {"int8", "int16", "int32", "int64"};
    static const char *u[] = {"uint8", "uint16", "uint32", "uint64"};
    int i = size == 1 ? 0 : size == 2 ? 1 : size == 4 ? 2 : 3;
    return enif_make_atom(env, is_signed ? s[i] : u[i]);
}

#define NATIVE(name, type, is_signed) \
    enif_make_tuple2(env, enif_make_atom(env, name), int_type(env, sizeof(type), is_signed))

/* native_types() -> [{CName, Prim}]: C integer types as sized primitives. */
static ERL_NIF_TERM nif_native_types(ErlNifEnv *env, int argc,
                                      const ERL_NIF_TERM argv[]) {
    (void)argc; (void)argv;
    ERL_NIF_TERM l[] = {
        NATIVE("char",      char,               CHAR_MIN < 0),
        NATIVE("schar",     signed char,        1),
        NATIVE("uchar",     unsigned char,      0),
        NATIVE("short",     short,              1),
        NATIVE("ushort",    unsigned short,     0),
        NATIVE("int",       int,                1),
        NATIVE("uint",      unsigned int,       0),
        NATIVE("long",      long,               1),
        NATIVE("ulong",     unsigned long,      0),
        NATIVE("longlong",  long long,          1),
        NATIVE("ulonglong", unsigned long long, 0),
        NATIVE("size_t",    size_t,             0),
        NATIVE("ssize_t",   size_t,             1),
        NATIVE("intptr_t",  intptr_t,           1),
        NATIVE("uintptr_t", uintptr_t,          0),
        NATIVE("ptrdiff_t", ptrdiff_t,          1),
        NATIVE("wchar_t",   wchar_t,            WCHAR_MIN < 0),
    };
    return enif_make_list_from_array(env, l, sizeof(l) / sizeof(l[0]));
}

/* =========================================================
 * Callback: trampoline (called by C code via the function pointer)
 *
 * Runs in whatever thread made the C call: a dirty NIF thread during
 * cffi:call, or a thread of the C library's own.
 * Sends {cffi_callback, Call, [Arg...]} to the server process, then blocks
 * until callback_return answers Call or the server goes down.
 * ========================================================= */

/* Store a callback result the way libffi wants it: integers narrower than
   a register are widened to a full ffi_arg. */
static void store_ret(cffi_tid tid, void *ret, const uint8_t *buf) {
    ffi_arg v;
    switch (tid) {
    case T_VOID:   return;
    case T_BOOL: case T_UINT8: v = (ffi_arg)*(const uint8_t  *)buf; break;
    case T_INT8:   v = (ffi_arg)(ffi_sarg)*(const int8_t   *)buf; break;
    case T_UINT16: v = (ffi_arg)*(const uint16_t *)buf; break;
    case T_INT16:  v = (ffi_arg)(ffi_sarg)*(const int16_t  *)buf; break;
    case T_UINT32:
        if (sizeof(ffi_arg) <= 4) { memcpy(ret, buf, 4); return; }
        v = (ffi_arg)*(const uint32_t *)buf; break;
    case T_INT32:
        if (sizeof(ffi_arg) <= 4) { memcpy(ret, buf, 4); return; }
        v = (ffi_arg)(ffi_sarg)*(const int32_t *)buf; break;
    default:
        memcpy(ret, buf, tid_size(tid));
        return;
    }
    memcpy(ret, &v, sizeof(v));
}

static void callback_trampoline(ffi_cif *cif, void *ret,
                                 void **args, void *user_data) {
    cffi_cb_t *cb = (cffi_cb_t *)user_data;
    ErlNifEnv *caller_env = tls_env;
    uint8_t zero[16] = {0};
    (void)cif;

    cffi_call_t *call = enif_alloc_resource(g_call_rtype, sizeof(cffi_call_t));
    if (!call) { store_ret((cffi_tid)cb->ret_tid, ret, zero); return; }
    memset(call, 0, sizeof(*call));
    pthread_mutex_init(&call->lock, NULL);
    pthread_cond_init(&call->cond, NULL);
    call->ret_tid = cb->ret_tid;

    /* A dead server can't answer: return zero at once. */
    if (enif_monitor_process(caller_env, call, &cb->server_pid, &call->mon) != 0) {
        enif_release_resource(call);
        store_ret((cffi_tid)cb->ret_tid, ret, zero);
        return;
    }

    ErlNifEnv *msg_env = enif_alloc_env();
    ERL_NIF_TERM arg_list = enif_make_list(msg_env, 0);
    for (int i = (int)cb->nargs - 1; i >= 0; i--) {
        tdesc d = { (cffi_tid)cb->arg_tids[i], cb->arg_types[i] };
        ERL_NIF_TERM t = marshal_ret(msg_env, d, args[i], NULL);
        arg_list = enif_make_list_cell(msg_env, t, arg_list);
    }
    ERL_NIF_TERM msg = enif_make_tuple3(msg_env,
        am_cffi_callback, enif_make_resource(msg_env, call), arg_list);
    int sent = enif_send(caller_env, &cb->server_pid, msg_env, msg);
    enif_free_env(msg_env);

    pthread_mutex_lock(&call->lock);
    if (!sent) call->done = 1;          /* ret_buf is still zero */
    while (!call->done)
        pthread_cond_wait(&call->cond, &call->lock);
    store_ret((cffi_tid)call->ret_tid, ret, call->ret_buf);
    pthread_mutex_unlock(&call->lock);

    enif_demonitor_process(caller_env, call, &call->mon);
    enif_release_resource(call);
}

/* =========================================================
 * NIF: callback_new/3  (regular scheduler — setup only)
 *   callback_new(RetType, [ArgType], ServerPid)
 *       -> {ok, {CbHandle, FuncPtr}} | {error, Reason}
 * ========================================================= */
static ERL_NIF_TERM nif_callback_new(ErlNifEnv *env, int argc,
                                      const ERL_NIF_TERM argv[]) {
    cffi_tid ret_tid;
    ErlNifPid pid;
    cffi_cb_t *cb = NULL;
    cffi_ptr_t *ptr_res = NULL;
    unsigned nargs = 0;
    ERL_NIF_TERM head, tail;
    (void)argc;

    ret_tid = atom_to_tid(argv[0]);
    if (ret_tid == T_UNKNOWN) return enif_make_badarg(env);
    if (!enif_get_local_pid(env, argv[2], &pid)) return enif_make_badarg(env);
    if (!enif_get_list_length(env, argv[1], &nargs)) return enif_make_badarg(env);

    cb = enif_alloc_resource(g_cb_rtype, sizeof(cffi_cb_t));
    if (!cb) return err_tuple(env, am_alloc_failed);
    memset(cb, 0, sizeof(cffi_cb_t));

    cb->ret_tid    = (int)ret_tid;
    cb->nargs      = nargs;
    cb->server_pid = pid;

    if (nargs) {
        cb->arg_types = malloc(nargs * sizeof(ffi_type *));
        cb->arg_tids  = malloc(nargs * sizeof(int));
        if (!cb->arg_types || !cb->arg_tids) goto fail;
    }

    /* Parse arg types */
    tail = argv[1];
    for (unsigned i = 0; enif_get_list_cell(env, tail, &head, &tail); i++) {
        cffi_tid tid = atom_to_tid(head);
        if (tid == T_UNKNOWN || tid == T_VOID) {
            enif_release_resource(cb);
            return enif_make_badarg(env);
        }
        cb->arg_tids[i]  = (int)tid;
        cb->arg_types[i] = tid_to_ffi(tid);
    }

    /* Prepare CIF */
    if (ffi_prep_cif(&cb->cif, FFI_DEFAULT_ABI, nargs, tid_to_ffi(ret_tid),
                     nargs ? cb->arg_types : NULL) != FFI_OK)
        goto fail;

    /* Allocate libffi closure (executable memory) */
    cb->closure = ffi_closure_alloc(sizeof(ffi_closure), &cb->code_ptr);
    if (!cb->closure) goto fail;

    if (ffi_prep_closure_loc(cb->closure, &cb->cif, callback_trampoline, cb,
                             cb->code_ptr) != FFI_OK)
        goto fail;

    /*
     * Build FuncPtr resource.
     * The ptr_res->parent = cb keeps the cffi_cb_t alive as long as
     * the FuncPtr resource is alive (ptr_dtor calls enif_release_resource).
     */
    ptr_res = new_ptr();
    if (!ptr_res) goto fail;
    ptr_res->ptr    = cb->code_ptr;
    ptr_res->parent = cb;
    enif_keep_resource(cb);   /* bump ref count for the parent link */

    { ERL_NIF_TERM cb_term  = enif_make_resource(env, cb);
      ERL_NIF_TERM ptr_t    = ptr_term(env, ptr_res);
      enif_release_resource(cb);
      return enif_make_tuple2(env, am_ok, enif_make_tuple2(env, cb_term, ptr_t));
    }

fail:
    enif_release_resource(cb);   /* cb_dtor frees closure and arrays */
    return err_tuple(env, am_alloc_failed);
}

/* =========================================================
 * NIF: callback_return/2
 *   callback_return(Call, RetVal) -> ok | {error, Reason}
 *   Called by the Erlang callback server to unblock the C trampoline.
 *   Call is the resource from the {cffi_callback, Call, Args} message.
 * ========================================================= */
static ERL_NIF_TERM nif_callback_return(ErlNifEnv *env, int argc,
                                         const ERL_NIF_TERM argv[]) {
    cffi_call_t *call;
    char *str_buf = NULL;
    uint8_t buf[16] = {0};
    (void)argc;

    if (!enif_get_resource(env, argv[0], g_call_rtype, (void **)&call))
        return enif_make_badarg(env);

    /* A bad value leaves the zero default, so C always gets an answer. */
    tdesc d = { (cffi_tid)call->ret_tid, tid_to_ffi((cffi_tid)call->ret_tid) };
    int bad = d.tid != T_VOID && marshal_arg(env, d, argv[1], buf, &str_buf) != 0;
    /* A string result would dangle once we return: C gets NULL instead. */
    if (str_buf) { free(str_buf); memset(buf, 0, sizeof(buf)); }

    pthread_mutex_lock(&call->lock);
    int was_done = call->done;
    if (!was_done) {
        memcpy(call->ret_buf, buf, sizeof(buf));
        call->done = 1;
        pthread_cond_signal(&call->cond);
    }
    pthread_mutex_unlock(&call->lock);

    if (was_done) return err_tuple(env, am_already_returned);
    if (bad) return err_tuple(env, enif_make_tuple2(env, am_bad_type, argv[1]));
    return am_ok;
}

/* =========================================================
 * NIF table
 * ========================================================= */
static ErlNifFunc nif_funcs[] = {
    {"lib_open",          1, nif_lib_open,          0},
    {"call",              4, nif_call,              ERL_NIF_DIRTY_JOB_CPU_BOUND},
    {"call_va",           5, nif_call_va,           ERL_NIF_DIRTY_JOB_CPU_BOUND},
    {"fn_bind",           5, nif_fn_bind,           0},
    {"fn_call",           2, nif_fn_call,           ERL_NIF_DIRTY_JOB_CPU_BOUND},
    {"fn_call_io",        2, nif_fn_call,           ERL_NIF_DIRTY_JOB_IO_BOUND},
    {"fn_call_normal",    2, nif_fn_call,           0},
    {"mem_alloc",         1, nif_mem_alloc,         0},
    {"mem_free",          1, nif_mem_free,          0},
    {"mem_read",          2, nif_mem_read,          0},
    {"mem_write",         3, nif_mem_write,         0},
    {"mem_read_bytes",    2, nif_mem_read_bytes,    0},
    {"mem_write_bytes",   2, nif_mem_write_bytes,   0},
    {"ptr_add",           2, nif_ptr_add,           0},
    {"ptr_null",          0, nif_ptr_null,          0},
    {"ptr_is_null",       1, nif_ptr_is_null,       0},
    {"type_info",         1, nif_type_info,         0},
    {"native_types",      0, nif_native_types,      0},
    {"callback_new",      3, nif_callback_new,      0},
    {"callback_return",   2, nif_callback_return,   0},
};

/* =========================================================
 * on_load / on_upgrade
 * ========================================================= */
static int open_rtype(ErlNifEnv *env, ErlNifResourceType **rt, const char *name,
                      ErlNifResourceDtor *dtor, ErlNifResourceDown *down) {
    ErlNifResourceTypeInit init = { dtor, NULL, down, 0, NULL };
    *rt = enif_open_resource_type_x(env, name, &init,
                                    ERL_NIF_RT_CREATE | ERL_NIF_RT_TAKEOVER, NULL);
    return *rt ? 0 : -1;
}

static int on_load(ErlNifEnv *env, void **priv, ERL_NIF_TERM info) {
    (void)priv; (void)info;
    init_atoms(env);
    if (open_rtype(env, &g_lib_rtype,  "cffi_lib",  lib_dtor,  NULL)) return -1;
    if (open_rtype(env, &g_ptr_rtype,  "cffi_ptr",  ptr_dtor,  NULL)) return -1;
    if (open_rtype(env, &g_fn_rtype,   "cffi_fn",   fn_dtor,   NULL)) return -1;
    if (open_rtype(env, &g_cb_rtype,   "cffi_cb",   cb_dtor,   NULL)) return -1;
    if (open_rtype(env, &g_call_rtype, "cffi_call", call_dtor, call_down)) return -1;
    return 0;
}

static int on_upgrade(ErlNifEnv *env, void **priv, void **old_priv,
                      ERL_NIF_TERM info) {
    (void)old_priv;
    return on_load(env, priv, info);
}

ERL_NIF_INIT(cffi_nif, nif_funcs, on_load, NULL, on_upgrade, NULL)
