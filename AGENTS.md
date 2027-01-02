# AGENTS.md

cffi calls C library functions from Erlang at runtime, without writing
bindings or NIFs. It has two modes:
- **ABI mode** is a libffi NIF, the fast path.
- **Port mode** runs the C in a separate OS process, so a crash can't
  take down the BEAM.

README.md has the API, the type system and the limitations. The repo is
public on GitHub (longlene/cffi).

## Commands

```sh
rebar3 compile          # priv/cffi_nif.so (pc plugin) and priv/cffi_port (make)
rebar3 ct               # cffi_nif_SUITE, cffi_port_SUITE, cffi_va_SUITE
```

It needs libffi: `libffi-dev` on Linux, Homebrew's on macOS.

## Layout

- `cffi`: the public API, type resolution and NIF mode.
- `cffi_port`: port mode (a gen_server).
- `cffi_type`: the ETS type registry and the C layout engine.
- `cffi_callback`: C-to-Erlang callbacks.
- `cffi_transform`: the parse transform.
- `cffi_nif`: the NIF stub.
- `c_src/cffi_nif.c`, `c_src/cffi_port.c`: the two C halves, which speak
  the same ops.

## Constraints

- **Both modes do the same thing.** An op added to the NIF is added to
  the port protocol too, with a test case in each suite. If it can't be,
  it goes under Limitations in the README.
- **The NIF runs inside the VM.** Validate every term before it reaches C
  memory: a bad pointer from Erlang fails as an error, never a segfault.
- **Memory a resource owns is freed by its GC hook,** not by the caller
  remembering to free it.
- **One error convention.** `call`, `call_va`, `bind` and `call_fn` return
  `{error, Reason}`; memory functions and bad type specs raise
  `{cffi, Reason}`, in both modes.
- **Platforms:** Linux and macOS are built and tested; Windows isn't.
  Keep `rebar.config.script` and the Makefile working on both.
- **It's public:** no private hosts, paths or names in code, docs or
  commit messages.
