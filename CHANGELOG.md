<!-- CHANGELOG.md -->
# Changelog

All notable changes to this project are documented in this file.
The format follows [Keep a Changelog](https://keepachangelog.com/en/1.1.0/).

## [Unreleased]

### Added

- Higher-level JIT module/function builder, optional pass pipelines, textual IR
  submission, and typed non-capturing `Proc` symbol definitions
- API documentation: doc comments across the public API, generated with
  `crystal docs` (`make docs`)
- Regression specs for disposal and ownership-transfer behavior
- `JIT#create_resource_tracker`, `JIT#remove`, and an optional tracker argument
  to `JIT#module`, `JIT#add_module`, and `JIT#add_ir` for unloading code
- `JIT#address` returns the address of a compiled symbol
- `JIT#define(Hash)` defines several host symbols atomically
- `JIT#compile` compiles a module to object bytes and `JIT#add_object` links
  object bytes, so compiled code can be cached across processes
- `JIT.new` takes an *opt_level* for code generation
- Indirect calls: `Builder#call` and `Builder#invoke` accept a `ptr` value
- `CallConvention` members `GHC`, `HiPE`, `PreserveMost`, `PreserveAll`, `Swift`,
  `CXX_FastTLS`, `Tail`, and `SwiftTail`
- `Builder#gep` and `Builder#inbounds_gep` accept `Array(Value)` indices
- `JIT#data_layout_string`; submitted modules inherit the JIT's target triple
  and data layout when unset, and mismatching ones raise `ArgumentError`
- `Module#target` returns the module's target triple
- `Orc::ExecutionSession#lookup` with explicit search order and lookup flags
- `Orc::MaterializationUnit` (`.absolute`, `.custom`, `.lazy_reexports`),
  `Orc::MaterializationResponsibility`, `Orc::JITDylib#define`,
  `Orc::IndirectStubsManager`, and `Orc::LazyCallThroughManager`

### Changed

- `JIT` target machines enable the host CPU's features, not just its CPU name
- Minimum supported LLVM version is now 19; LLVM 18 is no longer tested or discovered
- `JIT` records signatures only for defined functions, not declarations
- `JIT#new_module` and `JIT#add_ir` no longer set the host default triple
  themselves; `JIT#add_module` fills it in from the JIT
- `LLJIT`, `LLJITBuilder`, and `ThreadSafeModule` disposal is idempotent

### Fixed

- ORC callbacks registered through temporary wrappers (`on_error`, transform
  layers, process symbol filters) could be garbage collected while LLVM still
  called them; they now live as long as the `LLJIT`
- Exceptions raised in ORC callbacks no longer unwind through LLVM frames
- The lazy-reexports spec disposed its call-through manager after the `LLJIT`,
  corrupting the heap in about one run in a thousand
- `ObjectFile::Relocation#type_name` read past the end of the string returned by
  `LLVMGetRelocationTypeName`, which LLVM leaves without a terminating NUL; names
  now come from built-in tables for common ELF, COFF and Mach-O targets, and other
  targets report `"Unknown"`
- `LibLLVMM::OrcCSymbolMapPair` lacked the symbol flags field, corrupting every
  pair after the first passed to `orc_absolute_symbols`
- Target initialization no longer references assembly parsers absent on ARC,
  DirectX, NVPTX, SPIRV, and XCore
- Restored upstream LLVM names in Windows linking, version detection, discovery
  errors, and experimental API annotations
- LLVM discovery now prefers a supported unversioned `llvm-config`, then probes
  versioned executables newest-first instead of oldest-first
- `JITCompiler#dispose` and `MemoryBuffer#dispose` never released the
  underlying LLVM object due to a finalize-guard ordering bug
- `Context#parse_ir` and `Module.parse` could double-dispose the
  `MemoryBuffer` on GC finalization; buffer ownership is now transferred to
  LLVM, and reusing a consumed buffer raises
- `LLVMM.run_passes` / `LLVMM.run_passes_on_function` returned the raw error
  ref instead of raising; they now raise with LLVM's error message on failure

## [0.2.0]

### Added

- `LLVMM::JIT` high-level JIT facade: module management, typed `jit.function(...)`
  lookups returning callable Crystal procs, signature verification, and symbol
  resolution (`link_process_symbols`, `link_symbols_from_path`, `define`)
- Full ORCv2 bindings under `LLVMM::Orc`: `LLJITBuilder`, `LLJIT`, `ExecutionSession`,
  `JITDyLib`, `ResourceTracker`, `ThreadSafeContext`, `ThreadSafeModule`,
  `IRTransformLayer`, `ObjectTransformLayer`, `SymbolStringPool`,
  `DefinitionGenerator`, `ObjectLayer`
- `LLVMM::DIBuilder` for debug metadata
- `LLVMM::Disassembler`
- New pass manager entry points: `LLVMM.run_passes`,
  `LLVMM.run_passes_on_function` (LLVM >= 20), `PassBuilderOptions`
- Version-gated bindings for LLVM 18–23 (`IS_LT_190` … `IS_LT_230`)
- `make spec-N` / `make matrix` / `make matrix-strict` for testing across
  installed LLVM versions
- `scripts/api_diff.cr` and a weekly CI workflow to diff the bindings against
  the newest llvmorg tag
- CI matrix covering LLVM 18–23

## [0.1.0]

### Added

- Initial `LLVMM::Context`, `Module`, `Builder`, `Type`, `Value`, `Function`,
  `BasicBlock`, and collection wrappers
- `Target`, `TargetMachine`, `TargetData` and native/all target initialization
- `llvm-config` discovery via `src/llvmm/ext/find-llvm-config.sh` with the
  `LLVM_CONFIG` override
