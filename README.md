# cffi

Erlang C Foreign Function Interface — call C library functions from Erlang
at runtime, without writing C bindings or NIFs by hand.

Inspired by Common Lisp's CFFI and Python's `ctypes`/`cffi`.

---

## Features

- **ABI mode (NIF)** — direct calls via libffi in a NIF; fastest path
- **Port safe mode** — C code runs in a separate OS process; a crash cannot
  kill the BEAM VM
- **Rich type system** — structs, unions, enums, typedefs, arrays, nested
  types, C type names (`int`, `long`, `size_t`, …) with this platform's sizes
- **Structs by value** — pass and return C structs by value, as maps
- **Bound functions** — look a symbol up and prepare its call once with
  `bind`, then call it cheaply with `call_fn`
- **Memory safety** — reads and writes through `alloc`ated memory are
  bounds-checked; use after `free` is an error, not a crash
- **C→Erlang callbacks** — pass Erlang closures as C function pointers
  (`qsort`, event hooks, …)
- **Variadic functions** — call `printf`/`snprintf`/… with `call_va/5`
- **Parse transform** — declare C bindings as module attributes, get typed
  wrappers generated at compile time

---

## Quick start

### Prerequisites

```
libffi-dev
```

### Build

```sh
rebar3 compile
```

This compiles both `priv/cffi_nif.so` (via the `pc` plugin) and
`priv/cffi_port` (via `make`).

### Basic call

```erlang
{ok, Lib} = cffi:load("libm.so.6"),
{ok, 2.0} = cffi:call(Lib, "sqrt", double, [{double, 4.0}]),
{ok, 8.0} = cffi:call(Lib, "pow",  double, [{double, 2.0}, {double, 3.0}]).
```

---

## API reference

### Type specs

| Erlang atom | C type |
|-------------|--------|
| `void`      | `void` |
| `bool`      | `_Bool` |
| `int8`      | `int8_t` |
| `uint8`     | `uint8_t` |
| `int16`     | `int16_t` |
| `uint16`    | `uint16_t` |
| `int32`     | `int32_t` |
| `uint32`    | `uint32_t` |
| `int64`     | `int64_t` |
| `uint64`    | `uint64_t` |
| `float`     | `float` |
| `double`    | `double` |
| `pointer`   | `void *` |
| `string`    | `const char *` (null-terminated; encoded as binary on the Erlang side) |

C type names map to the sized type this platform uses: `char`, `schar`,
`uchar`, `short`, `ushort`, `int`, `uint`, `long`, `ulong`, `longlong`,
`ulonglong`, `size_t`, `ssize_t`, `intptr_t`, `uintptr_t`, `ptrdiff_t`,
`wchar_t`. (`long` is 8 bytes on 64-bit Linux and macOS, 4 on Windows;
`char` is unsigned on Linux arm64.) A `defctype` of the same name wins.

Named registered types (structs, unions, enums, typedefs) can be used
anywhere a type spec is expected. `{array, T, N}` and `{ptr, T}` are
passed to C as pointers.

A string argument containing a NUL byte is refused rather than silently
cut short. A function returning `NULL` as a pointer gives the atom `null`,
which works anywhere a pointer does.

### Errors

`call`, `call_va`, `bind` and `call_fn` return `{error, Reason}` when the
call can't be made: a missing symbol (`{not_found, Msg}`), an argument
value of the wrong type (`{bad_type, Arg}`), and so on. Everything else
raises: memory functions raise `{cffi, Reason}` with `out_of_bounds`,
`freed`, `null`, `not_owner`, `alloc_failed`, `{unknown_type, T}`, …

### `cffi` — NIF mode

```erlang
%% Load a shared library.
{ok, Lib} = cffi:load("libm.so.6").

%% Call a C function.
{ok, Val} = cffi:call(Lib, "func_name", RetType, [{ArgType, ArgVal}, ...]).

%% Call a variadic C function (NFixed = number of fixed arguments).
{ok, N} = cffi:call_va(Lib, "snprintf", int32, 3,
              [{pointer, Buf}, {uint64, BufSize}, {string, "%d"}, {int32, 42}]).

%% Bind once, call many times: the symbol lookup and libffi preparation
%% happen in bind; call_fn only converts the arguments.
{ok, Sqrt} = cffi:bind(Lib, "sqrt", double, [double]),
{ok, 3.0}  = cffi:call_fn(Sqrt, [9.0]).

%% Options: which scheduler runs the call, and variadic signatures.
{ok, Read} = cffi:bind(Libc, "read", ssize_t, [int, pointer, size_t],
                       [{scheduler, dirty_io}]).
{ok, Abs}  = cffi:bind(Libc, "abs", int, [int], [{scheduler, normal}]).
{ok, Snp}  = cffi:bind(Libc, "snprintf", int, [pointer, size_t, string, int],
                       [{variadic, 3}]).

%% Allocate C memory (zeroed).
Ptr = cffi:alloc(Bytes).
Ptr = cffi:alloc_type(TypeAtom).            %% sizeof(Type) bytes
Ptr = cffi:alloc_type(TypeAtom, Count).     %% Count × sizeof(Type) bytes
Ptr = cffi:alloc_struct(StructName).

%% Free C memory.
ok  = cffi:free(Ptr).

%% Read / write a typed value at a pointer.
Val = cffi:read(Ptr, TypeSpec).
ok  = cffi:write(Ptr, TypeSpec, Value).

%% Raw byte I/O.
Bin = cffi:read_bytes(Ptr, Size).
ok  = cffi:write_bytes(Ptr, Binary).

%% Pointer arithmetic.
Ptr2 = cffi:ptr_add(Ptr, ByteOffset).
Null = cffi:null().
true = cffi:is_null(Null).

%% Scoped allocation (pointer freed on exit, even on exception).
Result = cffi:with_alloc(Bytes, fun(Ptr) -> ... end).
Result = cffi:with_alloc(TypeAtom, Count, fun(Ptr) -> ... end).
```

Memory from `alloc` knows its size. Every read and write through it, or
through a pointer derived from it with `ptr_add`, `field_ptr` or
`array_ptr`, is checked: an access past the end raises
`{cffi, out_of_bounds}`, and one after `free/1` raises `{cffi, freed}`,
instead of touching memory it doesn't own. `free/1` waits for accesses
already under way, so it can't pull memory out from under a reader. A
derived pointer keeps its allocation alive. Pointers that come from C
(return values, pointers read from memory) have no known size and are not
checked; they keep the library they came from loaded.

Scheduler choice: `call`, `call_va` and bound functions run on a dirty CPU
scheduler by default. Use `{scheduler, dirty_io}` for calls that block, and
`{scheduler, normal}` only for calls that return within microseconds.

### Type system (`cffi_type` / `cffi`)

```erlang
%% Define a C struct (laid out as this platform's C compiler does).
cffi:defcstruct(point, [{x, double}, {y, double}]).

%% Define a C union.
cffi:defcunion(int_or_float, [{i, int32}, {f, float}]).

%% Define an enum (auto-numbered from 0, or explicit values).
cffi:defcenum(color, [red, green, blue]).
cffi:defcenum(errno_t, [{ok, 0}, {eperm, 1}, {enoent, 2}]).

%% typedef alias.
cffi:defctype(pid_t, int).
cffi:defctype(my_double, double).

%% Introspect.
16 = cffi:type_size(point).   %% 2 × 8
8  = cffi:align_of(point).

%% Struct field access.
FPtr = cffi:field_ptr(Ptr, point, x).
1.5  = cffi:struct_read(Ptr, point, x).
ok   = cffi:struct_write(Ptr, point, y, 2.5).
#{x := 1.5, y := 2.5} = cffi:struct_to_map(Ptr, point).
ok   = cffi:map_to_struct(Ptr, point, #{x => 0.0, y => 1.0}).
ok   = cffi:write(Ptr, point, #{x => 3.0}).   %% same as map_to_struct

%% Nested structs become nested maps, array fields lists; both ways.
cffi:defcstruct(poly, [{n, int}, {pts, {array, point, 4}}]).
ok = cffi:map_to_struct(P, poly, #{n => 1, pts => [#{x => 1.0, y => 2.0}]}).
#{n := 1, pts := [#{x := 1.0, y := 2.0} | _]} = cffi:struct_to_map(P, poly).

%% read/2 of a struct or array field gives a pointer to it.
PtsPtr = cffi:struct_read(P, poly, pts).

%% Array element access.
Ptr2 = cffi:array_ptr(Ptr, int32, 3).        %% pointer to element 3
42   = cffi:array_read(Ptr, int32, 0).
ok   = cffi:array_write(Ptr, int32, 0, 42).
```

### Structs by value

A struct type in a call's signature passes or returns the struct itself,
as C does for `div_t div(int, int)` or `char *inet_ntoa(struct in_addr)`.
An argument can be a map of fields, a pointer to the struct, or its bytes;
a result is a pointer to a fresh copy (freed by GC in NIF mode, by
`cffi_port:free/1` in port mode).

```erlang
cffi:defcstruct(div_t, [{quot, int}, {'rem', int}]),
{ok, D} = cffi:call(Libc, "div", div_t, [{int, 17}, {int, 5}]),
#{quot := 3, 'rem' := 2} = cffi:struct_to_map(D, div_t),

cffi:defcstruct(in_addr, [{s_addr, uint32}]),
{ok, <<"10.0.0.2">>} = cffi:call(Libc, "inet_ntoa", string,
                                 [{in_addr, <<10, 0, 0, 2>>}]).
```

Unions can't be passed by value (libffi has no union type).

### C→Erlang callbacks (`cffi_callback`)

```erlang
%% Create a C-callable function pointer backed by an Erlang fun.
{ok, Cb} = cffi_callback:new(RetType, [ArgType, ...], fun(A, B, ...) -> ... end).

%% Extract the C function pointer (pass to cffi:call as {pointer, FnPtr}).
FnPtr = cffi_callback:func_ptr(Cb).

%% Free when no longer needed (do not free while C code may still call it).
ok = cffi_callback:free(Cb).
```

**Example — `qsort` with an Erlang comparator:**

```erlang
{ok, Libc} = cffi:load("libc.so.6"),
Arr = cffi:alloc_type(int32, 5),
%% ... fill array ...

{ok, Cb} = cffi_callback:new(int32, [pointer, pointer],
    fun(PA, PB) ->
        A = cffi:read(PA, int32), B = cffi:read(PB, int32),
        if A < B -> -1; A > B -> 1; true -> 0 end
    end),

{ok, ok} = cffi:call(Libc, "qsort", void,
               [{pointer, Arr}, {uint64, 5}, {uint64, 4},
                {pointer, cffi_callback:func_ptr(Cb)}]),

cffi_callback:free(Cb),
cffi:free(Arr).
```

**Notes:**
- One Erlang process runs the fun, so calls from several C threads are answered one at a time.
- The callback server process is linked to the spawning process; it dies when the spawning process dies.
- Errors in the Erlang fun are caught; the C call continues with return value `0`.
- After `cffi_callback:free/1`, or once the server has died, C calling the closure gets `0` at once. The closure itself lives until its handle and function pointer are both garbage: C must not call it after that.
- The fun must not make a C call that calls back into the same closure: the server is busy running the fun and can't answer.

### Port safe mode (`cffi_port`)

The port mode API mirrors `cffi` exactly. A crash in the C library terminates the port subprocess but leaves the BEAM VM alive.

```erlang
%% Load — starts a dedicated OS subprocess.
{ok, Lib} = cffi_port:load("libm.so.6").

%% Same call / alloc / read / write / free / ptr_add / struct / array API.
{ok, 2.0} = cffi_port:call(Lib, "sqrt", double, [{double, 4.0}]).
{ok, N}   = cffi_port:call_va(Lib, "snprintf", int32, 3, [...]).

Ptr = cffi_port:alloc(Lib, 8).    %% NB: takes Lib, not just bytes
3.14 = cffi_port:read(Ptr, double).
ok   = cffi_port:write(Ptr, double, 3.14).
P2   = cffi_port:ptr_add(Ptr, 4). %% returns {port_ptr, Pid, Addr}

%% Explicit close (or the subprocess exits with the gen_server).
ok = cffi_port:close(Lib).
```

**Differences from NIF mode:**

| | NIF mode | Port mode |
|---|---|---|
| Crash safety | C crash kills VM | C crash kills subprocess only |
| Speed | Fast (in-process) | Slower (inter-process RPC) |
| Pointers | NIF resource (`reference()`) | `{port_ptr, Pid, Addr}` tuple |
| Bounds checks | Yes, for memory from `alloc` | No: a bad pointer crashes the subprocess |
| Freeing | GC frees `alloc`ed memory; `free/1` is optional | `free/1` is required |
| `alloc` | `cffi:alloc(Bytes)` | `cffi_port:alloc(Lib, Bytes)` |
| `bind` | Prepares the call once | Same API; each call is a round trip |
| Callbacks | `cffi_callback:new/3` | Not supported |

The library's server process stops when the process that called
`cffi_port:load/1` exits. Anything the library prints to stdout goes to the
VM's stderr; it can't reach the protocol stream. A `port_ptr` belongs to
its library's process: passing it to another library raises
`{cffi, {foreign_pointer, Ptr}}`.

### Parse transform (`cffi_transform`)

Declare C bindings at the module level; the transform generates typed wrapper functions at compile time.

```erlang
-module(my_math).
-compile({parse_transform, cffi_transform}).

-cffi_lib("libm.so.6").
-cffi_fun({sqrt,  double, [double]}).
-cffi_fun({pow,   double, [double, double]}).
%% Different Erlang name / C symbol:
-cffi_fun({{cbrt_val, "cbrt"}, double, [double]}).
%% Any type spec, and bind/5 options:
-cffi_fun({getenv, {ptr, char}, [string], [{scheduler, normal}]}).
```

This generates exported `sqrt/1`, `pow/2`, `cbrt_val/1` and `getenv/1`.
Each returns the C result or raises the error. The library is loaded and
each function bound (`cffi:bind/5`) on its first call, then cached in
`persistent_term`. Errors in a generated function point at the line of its
`-cffi_fun` attribute. Registered types a signature uses must be defined
before the first call.

---

## Variadic functions

Use `call_va/5` whenever the C function takes `...`:

```erlang
{ok, Lib} = cffi:load("libc.so.6"),
Buf = cffi:alloc(64),

%% snprintf(buf, 64, "%d + %d = %d", 1, 2, 3)
{ok, 7} = cffi:call_va(Lib, "snprintf", int32, 3,
              [{pointer, Buf}, {uint64, 64}, {string, "%d + %d = %d"},
               {int32, 1}, {int32, 2}, {int32, 3}]),

cffi:read_bytes(Buf, 7).   %% <<"1 + 2 = 3">> (minus null)
```

`NFixed` (third integer argument) is the number of fixed parameters before `...`.
For `snprintf` that is `3` (buf, size, fmt).

**C default argument promotions** are applied automatically to variadic arguments:
`float` becomes `double` and integers narrower than `int` become `int`, as
the C standard requires.

Port mode uses the identical `cffi_port:call_va/5` signature.

---

## Upgrading from 0.3

0.4 changes some behaviour:

- Memory functions (`alloc`, `free`, `read`, `write`, `read_bytes`,
  `write_bytes`, `ptr_add`, the struct and array helpers) raise
  `{cffi, Reason}` instead of returning `{error, Reason}`.
- A struct type in a call signature now passes the struct by value. To
  pass a pointer to a struct, use `pointer` or `{ptr, StructName}`.
- `struct_to_map/2` returns nested structs as maps and array fields as
  lists (they were pointers and wrong values); `map_to_struct/3` takes the
  same shape and raises on unknown field names.
- `read/2` of an `{array, T, N}` returns a pointer to the first element,
  as documented (it read a pointer out of the array before).
- A string argument containing a NUL byte is an error.
- Struct layouts use this platform's sizes and alignments, not fixed
  x86-64 ones; `pointer`, `long` and friends follow the platform.
- Port mode: a library's server stops when the process that loaded it
  exits, and library output to stdout goes to the VM's stderr.
- The callback server message is `{cffi_callback, Call, Args}`, where
  `Call` is an opaque handle for `cffi_nif:callback_return/2`.

---

## Testing

```sh
rebar3 ct
```

| Suite | Cases | Coverage |
|-------|-------|----------|
| `cffi_nif_SUITE` | 32 | load, call, void return, all primitive types, ptr arithmetic, bytes I/O, typedef, enum, struct, union, nested struct, arrays, scoped alloc, callbacks, varargs, bounds checks, use after free, callback after free or server death, structs by value, array fields, nested maps, layout vs libffi, bind, C type names, registry owner, errors, NUL in strings, free racing readers, callback arity, parse transform |
| `cffi_port_SUITE` | 17 | load/close, call, alloc/rw, struct via ptr_add, array, crash isolation, strings, pointers read back, library stdout, bad arguments, concurrent callers, owner exit, structs by value, nested maps and arrays, bind, errors, foreign pointers |
| `cffi_va_SUITE` | 7 | NIF varargs (int/float/string/multi), port varargs (int/float/string) |

---

## Architecture

```
cffi.erl              ← public API, type resolution, NIF mode
cffi_port.erl         ← public API, port safe mode (gen_server)
cffi_type.erl         ← type registry (ETS), C layout engine
cffi_callback.erl     ← C→Erlang callback server
cffi_transform.erl    ← parse transform
cffi_nif.erl          ← NIF stub (loads priv/cffi_nif.so)

c_src/cffi_nif.c      ← NIF: libffi dispatch, resource GC, callbacks
c_src/cffi_port.c     ← Port executable: same ops over stdin/stdout
```

The ETS type registry (`cffi_type_registry`) is created on first use and
owned by a small registered process of its own, so definitions stay when
the process that made them exits. No application needs to be started.
Struct layouts come from the sizes and alignments libffi reports for this
platform.

---

## Limitations

- **Callbacks in port mode** — not yet implemented (requires a duplex protocol).
- **Variadic callbacks** — `cffi_callback` does not support variadic C signatures.
- **Windows** — not tested; the Makefile and rebar port_env only cover Linux/macOS.
- **Closures are serialised** — each `cffi_callback` closure instance answers calls through a single Erlang process.
- **No bounds checks in port mode** — a bad pointer crashes the port subprocess (the VM survives).
- **Pointers from C are unchecked** — their size is unknown; a bad one passed back to C, or read, can still crash the VM in NIF mode.
- **Freeing memory C is using** — `free/1` can't know C still holds a pointer (for example one it stored during an earlier call).
- **Structs in callbacks** — callback arguments and results are primitives only; no unions by value anywhere.
- **Nested C→Erlang→C calls** — a callback fun that calls C ties up another dirty scheduler; nesting deeper than the number of dirty CPU schedulers deadlocks.
- **Enums are `int`-sized.**
