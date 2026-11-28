<!-- README.md -->
# llvmm

LLVM bindings for [Crystal](https://crystal-lang.org), focused on JIT compilation.

Crystal's standard library ships an `LLVM` module, but it is only maintained as far as
the Crystal compiler itself needs it. **llvmm** is an independent shard that tracks the
LLVM C API across LLVM 19–23, with first-class support for the ORCv2 JIT stack: build
IR, hand it to an LLJIT instance, and call the compiled code like an ordinary Crystal proc.

## Requirements

- Crystal `>= 1.21.0`
- LLVM 19–23 development files (`llvm-config` must be discoverable)

On Fedora: `sudo dnf install llvm-devel`
On Debian/Ubuntu: `sudo apt install llvm-dev` (or a versioned package such as `llvm-21-dev`)

## Installation

Add the dependency to your `shard.yml`:

```yaml
dependencies:
  llvmm:
    github: shpeckman/llvmm
```

Then run:

```sh
shards install
```

### LLVM discovery

At compile time llvmm locates `llvm-config` via `src/llvmm/ext/find-llvm-config.sh`.
Unless `LLVM_CONFIG` is set, the script prefers an unversioned `llvm-config` with a
supported version, then probes versioned executables newest-first using
`src/llvmm/ext/llvm-versions.txt`. To select a specific toolchain, set `LLVM_CONFIG`:

```sh
LLVM_CONFIG=llvm-config-21 crystal build my_app.cr
```

`LLVM_VERSION`, `LLVM_TARGETS`, and `LLVM_LDFLAGS` can also be set explicitly to bypass
`llvm-config` entirely.

## Quick start: JIT in ten lines

```crystal
require "llvmm"

LLVMM::JIT.new do |jit|
  jit.module("example") do |mod|
    mod.function("add", Int32, Int32, Int32) do |func, builder|
      builder.ret(builder.add(func.params[0], func.params[1]))
    end
  end

  jit.function("add", Int32, Int32, Int32).call(19, 23) # => 42
end
```

`jit.function(name, Arg1, Arg2, ..., Return)` type-checks the requested signature
against the module at runtime and returns a callable Crystal `Proc`. Argument and
return types map as follows:

| Crystal type                        | LLVM type                |
| ----------------------------------- | ------------------------ |
| `Bool`                              | `i1`                     |
| `Int8`–`Int128`, `UInt8`–`UInt128`  | `i8`–`i128`              |
| `Float32` / `Float64`               | `float` / `double`       |
| `Pointer(T)`                        | opaque pointer (`ptr`)   |
| `StaticArray(T, N)`                 | `[N x T]` (by value)     |
| structs (by value)                  | `{ field0, field1, ... }`|
| `Nil`                               | `void` (return only)     |

### Optimization and textual IR

Pass `passes: "default<O2>"` to `LLVMM::JIT.new` to optimize every module before
submission. `jit.add_ir(source)` parses, verifies, optimizes, and submits textual
LLVM IR using the same JIT context and typed function lookup.

Every submitted module whose target triple or data layout is unset inherits the
JIT's (`jit.data_layout_string`). A module built for a different triple or data
layout raises `ArgumentError`.

`opt_level: LLVMM::CodeGenOptLevel::Aggressive` sets the code generator's
optimization level (default `Default`).

### Caching compiled objects

`jit.compile(mod)` optimizes and compiles a module to object file bytes without
submitting it, and frees the module; `jit.add_object(bytes)` links such bytes into this JIT or a JIT in a
later process on the same host. Store them to skip compilation on the next run:

```crystal
object = jit.compile(mod)
File.write("cache.o", object)
# later, in a new process:
jit.add_object(File.read("cache.o").to_slice)
add = Proc(Int32, Int32, Int32).new(jit.address("add"), Pointer(Void).null)
```

Objects target the host CPU and its features. Their symbols resolve with
`jit.address`; `jit.function` only knows modules added with `jit.add_module`.
External symbols the object refers to must be defined (`jit.define`) before its
code runs. `jit.add_object` accepts a tracker like `jit.add_module`.

### Linking external symbols

JIT'd code can call into the host process or into shared libraries:

```crystal
jit.link_process_symbols          # resolve against the current process
jit.link_symbols_from_path(path)  # resolve against a shared library

fun my_helper(x : Int32) : Int32
  x * 2
end

jit.define("my_helper", ->my_helper(Int32))
```

The `Proc` overload of `jit.define` accepts non-capturing functions and rejects
closures. The existing `Void*` overload remains available for raw addresses.
`jit.define(hash)` defines several host symbols at once; either all are defined
or none are.

```crystal
jit.define({"my_helper" => ->my_helper(Int32), "other" => ->other(Int32)})
```

Crystal exceptions raised in host functions propagate through JIT-compiled frames.

### Unloading and redefining code

Modules added with a resource tracker can be removed again, which frees their
code and lets their symbols be defined anew:

```crystal
tracker = jit.create_resource_tracker
jit.module("v1", tracker) { |mod| ... }
jit.remove(tracker)                    # unloads every module added with tracker
jit.module("v2") { |mod| ... }         # may redefine the same names
```

`jit.add_module` and `jit.add_ir` accept the same optional tracker. A tracker is
released by `jit.remove` and cannot be used again.

### Function addresses, indirect and tail calls

`jit.address(name)` returns the address of a compiled symbol as `Void*`, for
storing in tables or passing to JIT code. `Builder#call` and `Builder#invoke`
accept either a `Function` or a `ptr` value plus the function type, so JIT code
can call through function pointers. Guaranteed tail calls use
`CallConvention::Tail` on both the callee and the call, with
`call.tail_call_kind = TailCallKind::MustTail`.

## Beyond the JIT facade

`LLVMM::JIT` is a convenience layer. The full API surface is available directly:

- `LLVMM::Context`, `LLVMM::Module`, `LLVMM::Builder` — IR construction
- `LLVMM::Target`, `LLVMM::TargetMachine`, `LLVMM::TargetData` — codegen configuration
- `LLVMM.run_passes(mod, passes, target_machine, options)` — the new pass manager
- `LLVMM::Orc::*` — the raw ORCv2 bindings: `LLJITBuilder`, `LLJIT`, `ExecutionSession`,
  `JITDyLib`, `ResourceTracker`, `ThreadSafeContext`, `ThreadSafeModule`, and more
- `LLVMM::DIBuilder` — debug metadata
- `LLVMM.init_native_target` / `LLVMM.init_all_targets` — target initialization

### ORC callbacks, custom materialization and lazy compilation

Callbacks registered through the ORC wrappers (`ExecutionSession#on_error`,
`IRTransformLayer#set_transform`, `ObjectTransformLayer#set_transform`,
`JITDylib#link_symbols_from_current_process` filters,
`LLJITBuilder#set_object_linking_layer_creator`) stay alive as long as the `LLJIT`,
even when registered on a temporary wrapper. Exceptions raised inside them never
cross into LLVM: transforms report them as LLVM errors, symbol filters reject the
symbol, error reporters ignore them, and a failing object-linking-layer creator
makes `LLJIT.new` re-raise.

`ExecutionSession#lookup` resolves names across JITDylibs in an explicit search
order and returns a `Hash(String, Void*)`:

```crystal
session = lljit.execution_session
session.lookup(
  [{lljit.main_jit_dylib, LLVMM::Orc::JITDylibLookupFlags::MatchAllSymbols}],
  [{"answer", LLVMM::Orc::SymbolLookupFlags::RequiredSymbol}]
) # => {"answer" => Pointer(Void)@0x...}
```

`MaterializationUnit.custom` defines symbols whose code is produced only when one
is first looked up. The block receives a `MaterializationResponsibility`, which
must resolve and emit every covered symbol (`notify_resolved`, `notify_emitted`),
or fail, replace or delegate them. A raising block fails materialization.

```crystal
flags = LibLLVMM::JITSymbolFlags.new(
  generic_flags: (LibLLVMM::JITSymbolGenericFlags::Exported | LibLLVMM::JITSymbolGenericFlags::Callable).value,
  target_flags: 0_u8)
unit = LLVMM::Orc::MaterializationUnit.custom("lazy", [{session.intern("answer"), flags}]) do |mr|
  mr.notify_resolved([{session.intern("answer"), address}])
  mr.notify_emitted
end
lljit.main_jit_dylib.define(unit)
```

`MaterializationUnit.absolute` and `JITDylib#define(symbol, address)` define
absolute symbols. `MaterializationUnit.lazy_reexports` with an
`IndirectStubsManager` and a `LazyCallThroughManager` creates stubs that compile
their target on first call. The `LLJIT` disposes a `LazyCallThroughManager`
created for its session before itself.

## Development

```sh
make spec           # run the spec suite against the default llvm-config
make spec-21        # run against a specific version (llvm-config-21)
make matrix         # run against every installed supported LLVM version
make matrix-strict  # same, but fail if any supported version is missing
make api-diff       # diff bindings against the llvm-c headers of the newest llvmorg tag
make relocation-names TAG=llvmorg-20.1.8  # regenerate relocation name tables (default: newest tag)
make docs           # generate API documentation into docs/
```

CI runs the spec suite against LLVM 19, 20, 21, 22, and 23 on every push and
pull request.

## License

[MIT](LICENSE)
