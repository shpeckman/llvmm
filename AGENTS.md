<!-- AGENTS.md -->
# AGENTS.md

What an AI agent needs to use llvmm, a Crystal shard providing LLVM bindings with a
focus on JIT (ORCv2) compilation. `README.md` documents the public API.

## Installing

Requirements: Crystal `>= 1.21.0` and LLVM 19–23 development files (Fedora
`llvm-devel`, Debian/Ubuntu `llvm-dev` or `llvm-N-dev`).

```yaml
dependencies:
  llvmm:
    github: shpeckman/llvmm
```

Run `shards install`, then `require "llvmm"`.

## Configuration

LLVM is located at compile time, not at runtime. Environment variables read by the
compiler when building a program that requires llvmm:

| Variable       | Effect                                                              |
| -------------- | ------------------------------------------------------------------- |
| `LLVM_CONFIG`  | path or name of the `llvm-config` to use (e.g. `llvm-config-21`)    |
| `LLVM_VERSION` | LLVM version, bypassing `llvm-config --version`                     |
| `LLVM_TARGETS` | built targets, bypassing `llvm-config --targets-built`              |
| `LLVM_LDFLAGS` | linker flags, bypassing `llvm-config --libs --system-libs --ldflags` |

Without `LLVM_CONFIG`, an unversioned `llvm-config` with a supported version wins,
then versioned executables are probed newest-first (23, 22, 21, 20, 19). Building
with `--static` links LLVM statically. MSVC builds without `--static` link
`LLVM-C.dll` and read `llvm_VERSION` from the library path instead.

## Errors

- `Error: Could not find location of llvm-config. Please specify path in environment
  variable LLVM_CONFIG.` — compile-time; install LLVM or set `LLVM_CONFIG`.
- LLVM failures from the JIT (duplicate definitions, unresolved symbols, invalid IR)
  raise with LLVM's error message.
- `JIT#function` raises when no added module defines the name, when the requested
  argument or return types differ from the compiled signature, or when the symbol
  resolves to a null address. Mismatches name both signatures.
- `JIT#define` raises `ArgumentError` (`JIT host functions must be non-capturing`)
  for closures. `JIT#define(Hash)` then defines nothing.
- `JIT#remove` and the tracker argument of `JIT#module`, `#add_module`, `#add_ir`
  raise `ArgumentError` for a tracker from another JIT or one already removed.
- `JIT#add_module` (and `#module`, `#add_ir`) raises `ArgumentError`
  (`JIT module 'name' has target triple "...", not "..."`, same for `data layout`)
  for a module built for another target. Unset triple and data layout are filled in.
- `Orc::ExecutionSession#lookup` raises with LLVM's message when a
  `RequiredSymbol` is missing; missing `WeaklyReferencedSymbol` names are omitted
  from the result.
- `Orc::LLJIT.new` re-raises an exception from the
  `LLJITBuilder#set_object_linking_layer_creator` block.
- Compile-time macro errors: `LLVMM::JIT function signatures require at least a
  return type`, `Nil is only valid as the return type of a JIT function`,
  `LLVMM::JIT cannot map Crystal type T to an LLVM type`.

## Gotchas

- `LLVMM::JIT` and most `LLVMM::Orc` types carry `@[Experimental]` because LLVM marks the
  ORC C API experimental; the compiler warns on use.
- Build modules in `jit.context` (the block form of `JIT#module` does this); modules
  from another context are not checked and break at compile or run time.
- `JIT#add_module` takes ownership of the module; do not use or dispose it afterwards.
- Only functions with a body are registered for `JIT#function`; declarations of
  external symbols are not.
- `JIT#compile` returns object bytes and frees the module, like `JIT#add_module`; objects
  are host-specific (host CPU features, *opt_level*). Code loaded with
  `JIT#add_object` resolves only through `JIT#address`, not `JIT#function`.
- Defining a name twice in the same JIT raises. To redefine, add the first version
  with a resource tracker and `JIT#remove` it first. A removed tracker is released
  and cannot be reused.
- Procs returned by `JIT#function` and addresses from `JIT#address` point into JIT
  memory: they dangle after `JIT#remove` of their tracker or `JIT#dispose`.
- Use the block form of `JIT.new` or call `#dispose`; finalization also disposes,
  but at an unpredictable time.
- Host functions passed to `JIT#define` must be non-capturing procs (`->fun_name(T)`)
  or raw `Void*` addresses. JIT code must declare them with a matching signature.
- Crystal exceptions raised in host functions propagate through JIT frames.
- Guaranteed tail calls need `CallConvention::Tail` on the callee and the call, plus
  `TailCallKind::MustTail` on the call; the callee and caller signatures must match.
- Indirect calls pass the function type explicitly: `builder.call(fn_type, ptr, args)`.
- ORC callbacks live as long as their `LLJIT`. Exceptions inside them stay on the
  Crystal side: transforms return them as LLVM errors (raised by the submitting call
  or reported to `on_error`), symbol filters reject the symbol, `on_error` and
  discard callbacks swallow them, and a raising `MaterializationUnit.custom` block
  fails materialization.
- `SymbolStringPoolEntry` values passed to `MaterializationUnit`,
  `MaterializationResponsibility` and `JITDylib#define` are consumed; intern a fresh
  entry for each use.
- A `MaterializationResponsibility` must resolve and emit, fail, replace or delegate
  all its symbols. Dispose responsibilities returned by `#delegate` after use.
- `LLJIT#dispose` (and its finalizer) disposes every `LazyCallThroughManager` created
  for its session first. A raw `LibLLVMM` call-through manager must be disposed before
  `orc_dispose_lljit`, or it touches the freed symbol string pool and corrupts the heap.
- `ObjectFile::Relocation#type_name` comes from llvmm's own tables, not
  `LLVMGetRelocationTypeName`, whose result lacks a terminating NUL. Only ELF x86-64,
  i386, AArch64, ARM and RISC-V, COFF x86-64 and ARM64, and Mach-O x86-64 and ARM64
  have names; everything else is `"Unknown"`. Use `#type` for other targets. Do not call
  `LibLLVMM.get_relocation_type_name` with `strlen`-based readers.

## Extension points

- `LibLLVMM` — the raw LLVM C API FFI; every wrapper type converts to its handle
  with `#to_unsafe`. APIs newer than the linked LLVM are absent at compile time.
- `LLVMM::JIT#signature_types` is `:nodoc:` and exists for the `JIT#function` macro;
  do not call it directly.
