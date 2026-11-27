# src/llvmm/orc/materialization_unit.cr

# :nodoc:
class LLVMM::Orc::CustomMaterializationUnitState
  getter materialize : Proc(LLVMM::Orc::MaterializationResponsibility, Nil)
  getter discard : Proc(LLVMM::Orc::JITDylib, String, Nil)?
  property callback_store : LLVMM::Orc::CallbackStore?

  def initialize(@materialize, @discard)
    @callback_store = nil
  end
end

# Wraps an owned ORC materialization unit. Units are consumed by successful
# `JITDylib#define` calls or by `MaterializationResponsibility#replace`.
@[Experimental("The C API wrapped by this type is marked as experimental by LLVM.")]
class LLVMM::Orc::MaterializationUnit
  protected def initialize(@unwrap : LibLLVMM::OrcMaterializationUnitRef, @custom_state : CustomMaterializationUnitState? = nil)
  end

  def to_unsafe
    @unwrap
  end

  # Creates a unit defining *symbol* as *address*, consuming the symbol reference.
  def self.absolute(symbol : SymbolStringPoolEntry, address : Void*) : self
    generic = LibLLVMM::JITSymbolGenericFlags::Exported | LibLLVMM::JITSymbolGenericFlags::Callable
    flags = LibLLVMM::JITSymbolFlags.new(generic_flags: generic.value, target_flags: 0_u8)
    pair = LibLLVMM::OrcCSymbolMapPair.new(name: symbol.take_ownership, address: address.address.to_u64, flags: flags)
    new(LibLLVMM.orc_absolute_symbols(pointerof(pair), 1))
  end

  # Creates a custom unit providing *symbols*, consuming their entry references.
  # *initializer*, when present, must be a separate reference also present in *symbols*.
  # The materialize block must resolve and emit, fail, replace, or delegate its
  # responsibility; the wrapper disposes it afterwards. Block exceptions fail
  # materialization. The optional *discard* callback receives overridden symbols.
  def self.custom(
    name : String,
    symbols : Enumerable(Tuple(SymbolStringPoolEntry, LibLLVMM::JITSymbolFlags)),
    initializer : SymbolStringPoolEntry? = nil,
    discard : Proc(JITDylib, String, Nil)? = nil,
    &materialize : MaterializationResponsibility ->
  ) : self
    state = CustomMaterializationUnitState.new(materialize, discard)
    pairs = [] of LibLLVMM::OrcCSymbolFlagsMapPair
    init_symbol = LibLLVMM::OrcSymbolStringPoolEntryRef.null
    created = false
    begin
      symbols.each do |symbol, flags|
        pairs << LibLLVMM::OrcCSymbolFlagsMapPair.new(name: symbol.take_ownership, flags: flags)
      end
      init_symbol = initializer.take_ownership if initializer
      unit = LibLLVMM.orc_create_custom_materialization_unit(name.check_no_null_byte, Box.box(state), pairs.to_unsafe, pairs.size, init_symbol,
        ->(ctx : Void*, raw_mr : LibLLVMM::OrcMaterializationResponsibilityRef) {
          callback_state = Box(CustomMaterializationUnitState).unbox(ctx)
          mr = MaterializationResponsibility.new(raw_mr, callback_state.callback_store.not_nil!)
          begin
            callback_state.materialize.call(mr)
          rescue
            mr.fail_materialization
          ensure
            mr.dispose
          end
        },
        ->(ctx : Void*, jd : LibLLVMM::OrcJITDylibRef, symbol : LibLLVMM::OrcSymbolStringPoolEntryRef) {
          callback_state = Box(CustomMaterializationUnitState).unbox(ctx)
          if callback = callback_state.discard
            begin
              dylib = JITDylib.new(jd, callback_state.callback_store.not_nil!)
              callback.call(dylib, String.new(LibLLVMM.orc_symbol_string_pool_entry_str(symbol)))
            rescue
            end
          end
        },
        ->(ctx : Void*) { })
      created = true
      new(unit, state)
    ensure
      unless created
        pairs.each { |pair| LibLLVMM.orc_release_symbol_string_pool_entry(pair.name) }
        LibLLVMM.orc_release_symbol_string_pool_entry(init_symbol) unless init_symbol.null?
      end
    end
  end

  # Creates lazy callable aliases. Each tuple contains alias name, source name,
  # and symbol flags; both entry references are consumed.
  def self.lazy_reexports(
    call_through : LazyCallThroughManager,
    stubs : IndirectStubsManager,
    source : JITDylib,
    aliases : Enumerable(Tuple(SymbolStringPoolEntry, SymbolStringPoolEntry, LibLLVMM::JITSymbolFlags)),
  ) : self
    pairs = [] of LibLLVMM::OrcCSymbolAliasMapPair
    created = false
    begin
      aliases.each do |name, source_name, flags|
        raw_name = name.take_ownership
        begin
          raw_source_name = source_name.take_ownership
        rescue exception
          LibLLVMM.orc_release_symbol_string_pool_entry(raw_name)
          raise exception
        end
        entry = LibLLVMM::OrcCSymbolAliasMapEntry.new(name: raw_source_name, flags: flags)
        pairs << LibLLVMM::OrcCSymbolAliasMapPair.new(name: raw_name, entry: entry)
      end
      unit = LibLLVMM.orc_lazy_reexports(call_through, stubs, source, pairs.to_unsafe, pairs.size)
      created = true
      new(unit)
    ensure
      unless created
        pairs.each do |pair|
          LibLLVMM.orc_release_symbol_string_pool_entry(pair.name)
          LibLLVMM.orc_release_symbol_string_pool_entry(pair.entry.name)
        end
      end
    end
  end

  # Disposes an unconsumed unit. Idempotent.
  def dispose : Nil
    return if @unwrap.null?
    LibLLVMM.orc_dispose_materialization_unit(self)
    @unwrap = LibLLVMM::OrcMaterializationUnitRef.null
  end

  def finalize
    LibLLVMM.orc_dispose_materialization_unit(self) unless @unwrap.null?
  end

  protected def adopt(callback_store : CallbackStore) : Nil
    if state = @custom_state
      state.callback_store = callback_store
      callback_store.keep(state)
    end
  end

  protected def take_ownership : LibLLVMM::OrcMaterializationUnitRef
    raise "Materialization unit has already been consumed" if @unwrap.null?
    unit = @unwrap
    @unwrap = LibLLVMM::OrcMaterializationUnitRef.null
    unit
  end
end
