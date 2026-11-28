# src/llvmm/jit.cr

# High-level facade over LLVM's ORCv2 JIT stack (`LLVMM::Orc::LLJIT`).
#
# Modules are built with `#module` in the JIT's own `#context`, submitted with
# `#add_module`, or parsed with `#add_ir`. Compiled functions resolve into callable
# Crystal procs with `#function`. Marked experimental because the ORCv2 C API it
# wraps is marked experimental by LLVM.
#
# Construction initializes the native target (`LLVMM.init_native_target`) and creates
# a target machine for the host CPU and its features (PIC relocation, GlobalISel
# disabled) that generates code at *opt_level*. The optional *passes* argument runs
# a new-pass-manager pipeline on every submitted module. The JIT owns the underlying `Orc::LLJIT`
# instance, its thread-safe context, and every submitted module; `#dispose` releases
# all of them and also runs on GC finalization. Prefer the block form of `.new` to
# guarantee disposal:
#
# ```
# LLVMM::JIT.new(passes: "default<O2>") do |jit|
#   jit.module("example") do |mod|
#     mod.function("add", Int32, Int32, Int32) do |func, builder|
#       builder.ret(builder.add(func.params[0], func.params[1]))
#     end
#   end
#
#   jit.function("add", Int32, Int32, Int32).call(19, 23) # => 42
# end
# ```
@[Experimental("The C API wrapped by this type is marked as experimental by LLVM.")]
class LLVMM::JIT
  # The context in which modules for this JIT are built.
  # Owned by the JIT and disposed together with it.
  getter context : LLVMM::Context

  @target_machine : LLVMM::TargetMachine?

  def initialize(*, @passes : String? = nil, @opt_level : LLVMM::CodeGenOptLevel = LLVMM::CodeGenOptLevel::Default)
    LLVMM.init_native_target
    @ts_ctx = uninitialized LLVMM::Orc::ThreadSafeContext
    @context = uninitialized LLVMM::Context
    {% if LibLLVMM::IS_LT_210 %}
      @ts_ctx = LLVMM::Orc::ThreadSafeContext.new
      @context = @ts_ctx.context
    {% else %}
      @context = LLVMM::Context.new
      @ts_ctx = LLVMM::Orc::ThreadSafeContext.new(@context)
    {% end %}
    @arg_types = {} of String => Array(String)
    @ret_types = {} of String => String
    @trackers = {} of UInt64 => {LLVMM::Orc::ResourceTracker, Array(String)}
    @disposed = false
    @target_machine = nil
    triple = LLVMM.default_target_triple
    machine = LibLLVMM.create_target_machine(LLVMM::Target.from_triple(triple), triple, LLVMM.host_cpu_name, LLVMM.host_cpu_features,
      @opt_level, LLVMM::RelocMode::PIC, LLVMM::CodeModel::Default)
    raise "Couldn't create target machine for #{triple}" if machine.null?
    LibLLVMM.set_target_machine_global_isel(machine, false)
    jtmb = LibLLVMM.orc_jit_target_machine_builder_create_from_target_machine(machine)
    builder = LLVMM::Orc::LLJITBuilder.new
    LibLLVMM.orc_lljit_builder_set_jit_target_machine_builder(builder, jtmb)
    @jit = LLVMM::Orc::LLJIT.new(builder)
  end

  # Creates a JIT and yields it, disposing it when the block returns. When
  # *passes* is given, every submitted module runs that new-pass-manager pipeline.
  def self.new(*, passes : String? = nil, opt_level : LLVMM::CodeGenOptLevel = LLVMM::CodeGenOptLevel::Default, &)
    jit = new(passes: passes, opt_level: opt_level)
    yield jit ensure jit.dispose
  end

  # Creates a new module in this JIT's `#context`. The caller owns the module until
  # `#add_module` takes ownership of it. Submission sets its target triple and data
  # layout from this JIT if they are unset.
  def new_module(name : String) : LLVMM::Module
    @context.new_module(name)
  end

  # Returns the data layout used by this JIT's target.
  def data_layout_string : String
    @jit.data_layout_string
  end

  # Creates a resource tracker for grouping submitted code. Pass it to `#module`,
  # `#add_ir`, or `#add_module`, then call `#remove` to unload that code and free its
  # symbol names for redefinition. The JIT owns the tracker and releases it in
  # `#remove` or `#dispose`.
  def create_resource_tracker : LLVMM::Orc::ResourceTracker
    tracker = @jit.main_jit_dylib.create_resource_tracker
    @trackers[tracker.to_unsafe.address] = {tracker, [] of String}
    tracker
  end

  # Unloads all code submitted with *tracker* and releases the tracker. The functions
  # it defined stop resolving, and their names can be defined again. Procs returned by
  # `#function` or addresses returned by `#address` for those functions become invalid.
  # Raises `ArgumentError` if *tracker* was not created by this JIT's
  # `#create_resource_tracker` or was already removed.
  def remove(tracker : LLVMM::Orc::ResourceTracker) : Nil
    key = tracker.to_unsafe.address
    entry = @trackers[key]? || raise ArgumentError.new("resource tracker does not belong to this JIT or was already removed")
    tracker.remove
    @trackers.delete(key)
    entry[1].each do |name|
      @arg_types.delete(name)
      @ret_types.delete(name)
    end
    tracker.release
  end

  # Builds a module named *name* and yields a `ModuleBuilder`. Verifies and submits
  # the module after the block returns normally. Caller or verification exceptions
  # leave the module unsubmitted. When *tracker* is given, the module's code can be
  # unloaded with `#remove`.
  def module(name : String, tracker : LLVMM::Orc::ResourceTracker? = nil, &) : Nil
    mod = new_module(name)
    yield ModuleBuilder.new(mod, self)
    mod.verify
    add_module(mod, tracker)
  end

  # Parses textual LLVM IR in *source*, verifies it, and submits the resulting module.
  # The configured pass pipeline runs before submission. When *tracker* is given, the
  # module's code can be unloaded with `#remove`.
  def add_ir(source : String, tracker : LLVMM::Orc::ResourceTracker? = nil) : Nil
    buffer = LLVMM::MemoryBuffer.create_copy(source.to_slice, "jit")
    mod = @context.parse_ir(buffer)
    mod.verify
    add_module(mod, tracker)
  end

  # Takes ownership of *mod* and adds it to the main JITDyLib for compilation.
  # The module must have been built in this JIT's `#context` (see `#new_module`) and
  # must not be disposed, modified, or added again afterwards. Unset target triples
  # and data layouts inherit this JIT's values; incompatible values raise
  # `ArgumentError`. The signatures of the
  # functions the module defines are recorded for the runtime checks performed by
  # `#function`; declarations are not recorded. When the JIT was created with
  # *passes*, that pipeline runs before ownership transfer.
  #
  # When *tracker* is given (see `#create_resource_tracker`), the module's code can be
  # unloaded with `#remove`. Raises when the module defines a name that is already
  # defined, or when *tracker* does not belong to this JIT.
  def add_module(mod : LLVMM::Module, tracker : LLVMM::Orc::ResourceTracker? = nil) : Nil
    entry = tracker.try { |t| @trackers[t.to_unsafe.address]? || raise ArgumentError.new("resource tracker does not belong to this JIT or was already removed") }
    prepare(mod)
    optimize(mod)
    signatures = [] of {String, Array(String), String}
    mod.functions.each do |func|
      next if func.basic_blocks.size == 0
      fun_ty = func.function_type
      signatures << {func.name, fun_ty.params_types.map(&.inspect), fun_ty.return_type.inspect}
    end
    tsm = LLVMM::Orc::ThreadSafeModule.new(mod, @ts_ctx)
    if tracker
      @jit.add_llvm_ir_module_with_rt(tracker, tsm)
    else
      @jit.add_llvm_ir_module(@jit.main_jit_dylib, tsm)
    end
    signatures.each do |name, args, ret|
      @arg_types[name] = args
      @ret_types[name] = ret
      entry[1] << name if entry
    end
  end

  # Compiles *mod* to an object file for this JIT's target and returns its
  # bytes, which `#add_object` can load into this or a later JIT on the same
  # host. Like `#add_module`, sets an unset target triple and data layout,
  # raises `ArgumentError` for incompatible ones and runs the JIT's *passes*
  # first. Takes ownership of *mod* and frees it, like `#add_module`; do not
  # use it afterwards.
  def compile(mod : LLVMM::Module) : Bytes
    mod.take_ownership { raise ArgumentError.new("JIT module was already added or compiled") }
    begin
      prepare(mod)
      optimize(mod)
      buffer = target_machine.emit_obj_to_memory_buffer(mod)
      begin
        buffer.to_slice.dup
      ensure
        buffer.dispose
      end
    ensure
      LibLLVMM.dispose_module(mod)
    end
  end

  # Links the object file *object* into the main JITDyLib, for example one
  # returned by `#compile`. Its symbols resolve through `#address`; `#function`
  # does not know their signatures. When *tracker* is given, the object's code
  # can be unloaded with `#remove`. Raises when the object defines a name that
  # is already defined or LLVM cannot load it.
  def add_object(object : Bytes, tracker : LLVMM::Orc::ResourceTracker? = nil) : Nil
    if tracker
      @trackers[tracker.to_unsafe.address]? || raise ArgumentError.new("resource tracker does not belong to this JIT or was already removed")
    end
    buffer = LLVMM::MemoryBuffer.create_copy(object, "jit-object")
    if tracker
      @jit.add_object_file_with_rt(tracker, buffer)
    else
      @jit.add_object_file(@jit.main_jit_dylib, buffer)
    end
  end

  # Lets JIT'd code resolve symbols against the current process by adding a dynamic
  # library search generator for it to the main JITDyLib.
  def link_process_symbols : Nil
    @jit.main_jit_dylib.link_symbols_from_current_process(@jit.global_prefix)
  end

  # Lets JIT'd code resolve symbols against the shared library at *path* by adding a
  # dynamic library search generator for it to the main JITDyLib.
  def link_symbols_from_path(path : String) : Nil
    @jit.main_jit_dylib.link_symbols_from_path(path, @jit.global_prefix)
  end

  # Defines *name* as an absolute symbol for a non-capturing Crystal *function*.
  # Raises `ArgumentError` for a closure, whose captured state cannot be represented
  # by an absolute function address.
  def define(name : String, function : Proc) : Nil
    define_absolute([{name, host_address(function)}])
  end

  # Defines *name* as an absolute symbol pointing at *address* in the main JITDyLib,
  # e.g. to expose a Crystal `fun` to JIT'd code.
  def define(name : String, address : Void*) : Nil
    define_absolute([{name, address.address}])
  end

  # Defines every name in *symbols* as an absolute symbol in one step. Values are
  # non-capturing procs or raw addresses, as in the single-symbol overloads.
  #
  # Nothing is defined when any value is a closure (raises `ArgumentError`) or any
  # name is already defined.
  #
  # ```
  # jit.define({
  #   "rt_cons" => ->rt_cons(UInt64, UInt64),
  #   "rt_car"  => ->rt_car(UInt64),
  # })
  # ```
  def define(symbols : Hash(String, T)) : Nil forall T
    define_absolute(symbols.map { |name, value| {name, host_address(value)} })
  end

  # Returns the address of the JIT-compiled symbol *name*, compiling it on demand.
  #
  # Unlike `#function`, no signature is checked; the caller must know the symbol's
  # type, e.g. to store a function pointer in JIT'd data. Raises if the symbol is
  # not defined or resolves to a null address. The address is valid until the
  # symbol is removed with `#remove` or the JIT is disposed.
  def address(name : String) : Void*
    address = @jit.lookup(name)
    raise "JIT symbol '#{name}' resolved to a null address" if address.null?
    address
  end

  # Looks up the JIT-compiled function *name* and returns it as a callable Crystal
  # `Proc`.
  #
  # The last entry in *types* is the return type; the preceding ones are the argument
  # types, so at least one type must be given (compile-time error otherwise). Before
  # the lookup, the requested signature is checked at runtime against the functions
  # recorded by `#add_module`: an unknown name, wrong arity, or a mismatched argument
  # or return type raises. A symbol that resolves to a null address also raises.
  #
  # Crystal types map to LLVM types as follows:
  #
  # - `Bool` -> `i1`
  # - `Int8`–`Int128` and `UInt8`–`UInt128` -> `i8`–`i128`
  # - `Float32` / `Float64` -> `float` / `double`
  # - `Pointer(T)` -> opaque pointer (`ptr`)
  # - `StaticArray(T, N)` -> `[N x T]`, passed by value
  # - `Struct` -> literal struct of its instance variables, passed by value
  # - `Nil` -> `void` (valid as the return type only; a compile-time error elsewhere)
  #
  # Aggregate element and field types are mapped recursively and must themselves be
  # mappable; any other type is a compile-time error. The returned proc is only valid
  # until the JIT is disposed.
  def function(name : String, *types : *T) forall T
    expected_args, expected_ret = signature_types(*types)
    verify_signature!(name, expected_args, expected_ret)
    address = address(name)
    {{ (
         args = [] of String
         T.type_vars.each_with_index do |t, i|
           unless i == T.type_vars.size - 1
             args << (t < Pointer.class ? "a#{i} : typeof(types[#{i}].null)" : "a#{i} : typeof(types[#{i}].allocate)")
           end
         end
         last = T.type_vars.size - 1
         ret = T.type_vars.last < Pointer.class ? "types[#{last}].null" : "types[#{last}].allocate"
         "typeof(->(" + args.join(", ") + ") : typeof(" + ret + ") { raise \"unreachable\" }).new(address, Pointer(Void).null)"
       ).id }}
  end

  # Disposes the underlying `Orc::LLJIT` instance, its thread-safe context, and every
  # resource tracker created by `#create_resource_tracker`. Idempotent. Invalidates
  # `#context`, all added modules, every tracker, and every proc returned by `#function`.
  def dispose : Nil
    return if @disposed
    @disposed = true
    @trackers.each_value { |(tracker, _)| tracker.release }
    @trackers.clear
    @jit.dispose
    @ts_ctx.dispose
  end

  def finalize
    dispose
  end

  # :nodoc:
  def signature_types(*types : *T) forall T
    {% if T.size == 0 %}
      {% raise "LLVMM::JIT function signatures require at least a return type" %}
    {% end %}
    expected_args = [] of LLVMM::Type
    expected_ret = @context.void_pointer
    {% for t, i in T.type_vars %}
      {% if i == T.type_vars.size - 1 %}
        {% if t < Pointer.class %}
          expected_ret = @context.void_pointer
        {% else %}
          expected_ret = llvm_type_of(typeof(types[{{i}}].allocate))
        {% end %}
      {% else %}
        {% if t.name.stringify == "Nil.class" %}
          {% raise "Nil is only valid as the return type of a JIT function" %}
        {% end %}
        {% if t < Pointer.class %}
          expected_args << @context.void_pointer
        {% else %}
          expected_args << llvm_type_of(typeof(types[{{i}}].allocate))
        {% end %}
      {% end %}
    {% end %}
    {expected_args, expected_ret}
  end

  private def host_address(function : Proc) : UInt64
    raise ArgumentError.new("JIT host functions must be non-capturing") if function.closure?
    function.pointer.address
  end

  private def host_address(address : Void*) : UInt64
    address.address
  end

  private def define_absolute(symbols : Array({String, UInt64})) : Nil
    return if symbols.empty?
    session = LibLLVMM.orc_lljit_get_execution_session(@jit)
    pairs = symbols.map do |name, address|
      entry = LibLLVMM.orc_execution_session_intern(session, name.check_no_null_byte)
      flags = LibLLVMM::JITSymbolFlags.new(
        generic_flags: (LibLLVMM::JITSymbolGenericFlags::Exported | LibLLVMM::JITSymbolGenericFlags::Callable).value,
        target_flags: 0_u8
      )
      LibLLVMM::OrcCSymbolMapPair.new(name: entry, address: address, flags: flags)
    end
    unit = LibLLVMM.orc_absolute_symbols(pairs.to_unsafe, LibC::SizeT.new(pairs.size))
    error = LibLLVMM.orc_jit_dylib_define(@jit.main_jit_dylib, unit)
    LibLLVMM.orc_dispose_materialization_unit(unit) if error
    LLVMM.assert error
  end

  private def prepare(mod : LLVMM::Module) : Nil
    expected_triple = @jit.triple_string
    triple = mod.target
    if triple.empty?
      mod.target = expected_triple
    elsif triple != expected_triple
      raise ArgumentError.new("JIT module '#{mod.name}' has target triple #{triple.inspect}, not #{expected_triple.inspect}")
    end

    expected_layout = @jit.data_layout_string
    layout = mod.data_layout_string
    if layout.empty?
      mod.data_layout_string = expected_layout
    elsif layout != expected_layout
      raise ArgumentError.new("JIT module '#{mod.name}' has data layout #{layout.inspect}, not #{expected_layout.inspect}")
    end
  end

  private def optimize(mod : LLVMM::Module) : Nil
    passes = @passes
    return unless passes

    LLVMM::PassBuilderOptions.new do |options|
      LLVMM.run_passes(mod, passes, target_machine, options)
    end
  end

  private def target_machine : LLVMM::TargetMachine
    @target_machine ||= begin
      triple = LLVMM.default_target_triple
      machine = LLVMM::Target.from_triple(triple).create_target_machine(triple, LLVMM.host_cpu_name, LLVMM.host_cpu_features, @opt_level)
      machine.enable_global_isel = false
      machine
    end
  end

  private def verify_signature!(name : String, expected_args : Array(LLVMM::Type), expected_ret : LLVMM::Type) : Nil
    actual_args = @arg_types[name]?
    actual_args || raise "no function named '#{name}' in the modules added to this JIT"
    signature = "#{@ret_types[name]}(#{actual_args.join(", ")})"

    unless actual_args.size == expected_args.size
      raise "JIT function '#{name}' has signature #{signature} but #{expected_args.size} argument type(s) were given"
    end
    actual_args.each_with_index do |actual, i|
      unless actual == expected_args[i].inspect
        raise "JIT function '#{name}' has signature #{signature}: argument #{i} is #{actual}, not #{expected_args[i].inspect}"
      end
    end
    unless @ret_types[name] == expected_ret.inspect
      raise "JIT function '#{name}' has signature #{signature}: returns #{@ret_types[name]}, not #{expected_ret.inspect}"
    end
  end

  private def llvm_type_of(type : T.class) : LLVMM::Type forall T
    {% if T == Nil %}
      @context.void
    {% elsif T == Bool %}
      @context.int1
    {% elsif T == Int8 %}
      @context.int8
    {% elsif T == Int16 %}
      @context.int16
    {% elsif T == Int32 %}
      @context.int32
    {% elsif T == Int64 %}
      @context.int64
    {% elsif T == Int128 %}
      @context.int128
    {% elsif T == UInt8 %}
      @context.int(8)
    {% elsif T == UInt16 %}
      @context.int(16)
    {% elsif T == UInt32 %}
      @context.int(32)
    {% elsif T == UInt64 %}
      @context.int(64)
    {% elsif T == UInt128 %}
      @context.int128
    {% elsif T == Float32 %}
      @context.float
    {% elsif T == Float64 %}
      @context.double
    {% elsif T < Pointer %}
      @context.void_pointer
    {% elsif T < StaticArray %}
      llvm_type_of({{T.type_vars[0]}}).array({{T.type_vars[1]}})
    {% elsif T < Struct %}
      fields = [] of LLVMM::Type
      {% for ivar in T.instance_vars %}
        fields << llvm_type_of({{ivar.type}})
      {% end %}
      @context.struct(fields)
    {% else %}
      {% raise "LLVMM::JIT cannot map Crystal type #{T} to an LLVM type" %}
    {% end %}
  end
end
