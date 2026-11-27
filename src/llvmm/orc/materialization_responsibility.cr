# src/llvmm/orc/materialization_responsibility.cr
# Wraps ORC's uniquely owned responsibility for materializing a symbol set.
# Instances are passed to custom materializers and must be disposed after their
# symbols are resolved and emitted, failed, replaced, or delegated.
@[Experimental("The C API wrapped by this type is marked as experimental by LLVM.")]
class LLVMM::Orc::MaterializationResponsibility
  protected def initialize(@unwrap : LibLLVMM::OrcMaterializationResponsibilityRef, @callback_store : CallbackStore)
  end

  def to_unsafe
    @unwrap
  end

  # Returns the JITDylib receiving these definitions.
  def target_dylib : JITDylib
    JITDylib.new(LibLLVMM.orc_materialization_responsibility_get_target_dylib(self), @callback_store)
  end

  # Returns the execution session performing materialization.
  def execution_session : ExecutionSession
    ExecutionSession.new(LibLLVMM.orc_materialization_responsibility_get_execution_session(self), @callback_store)
  end

  # Returns names and flags for all covered symbols.
  def symbols : Array(Tuple(String, LibLLVMM::JITSymbolFlags))
    pairs = LibLLVMM.orc_materialization_responsibility_get_symbols(self, out count)
    begin
      Array.new(count) do |index|
        pair = pairs[index]
        {String.new(LibLLVMM.orc_symbol_string_pool_entry_str(pair.name)), pair.flags}
      end
    ensure
      LibLLVMM.orc_dispose_c_symbol_flags_map(pairs)
    end
  end

  # Returns the initializer pseudo-symbol name, or `nil` when absent.
  def initializer_symbol : String?
    symbol = LibLLVMM.orc_materialization_responsibility_get_initializer_symbol(self)
    String.new(LibLLVMM.orc_symbol_string_pool_entry_str(symbol)) unless symbol.null?
  end

  # Returns covered symbol names with pending lookups.
  def requested_symbols : Array(String)
    symbols = LibLLVMM.orc_materialization_responsibility_get_requested_symbols(self, out count)
    begin
      Array.new(count) do |index|
        String.new(LibLLVMM.orc_symbol_string_pool_entry_str(symbols[index]))
      end
    ensure
      LibLLVMM.orc_dispose_symbols(symbols)
    end
  end

  # Resolves *symbols* to addresses, consuming their symbol-entry references.
  # All covered symbols must be resolved before `#notify_emitted`.
  def notify_resolved(symbols : Enumerable(Tuple(SymbolStringPoolEntry, Void*))) : Nil
    covered = self.symbols.to_h
    pairs = [] of LibLLVMM::OrcCSymbolMapPair
    called = false
    begin
      symbols.each do |symbol, address|
        flags = covered[symbol.to_s]
        pairs << LibLLVMM::OrcCSymbolMapPair.new(name: symbol.take_ownership, address: address.address.to_u64, flags: flags)
      end
      error = LibLLVMM.orc_materialization_responsibility_notify_resolved(self, pairs.to_unsafe, pairs.size)
      called = true
      LLVMM.assert error
    ensure
      pairs.each { |pair| LibLLVMM.orc_release_symbol_string_pool_entry(pair.name) } unless called
    end
  end

  # Marks all covered symbols as emitted without registering dependencies.
  def notify_emitted : Nil
    LLVMM.assert LibLLVMM.orc_materialization_responsibility_notify_emitted(self, Pointer(LibLLVMM::OrcCSymbolDependenceGroup).null, 0)
  end

  # Claims additional definitions during materialization, consuming symbol-entry
  # references in *symbols*.
  def define_materializing(symbols : Enumerable(Tuple(SymbolStringPoolEntry, LibLLVMM::JITSymbolFlags))) : Nil
    pairs = [] of LibLLVMM::OrcCSymbolFlagsMapPair
    called = false
    begin
      symbols.each do |symbol, flags|
        pairs << LibLLVMM::OrcCSymbolFlagsMapPair.new(name: symbol.take_ownership, flags: flags)
      end
      error = LibLLVMM.orc_materialization_responsibility_define_materializing(self, pairs.to_unsafe, pairs.size)
      called = true
      LLVMM.assert error
    ensure
      pairs.each { |pair| LibLLVMM.orc_release_symbol_string_pool_entry(pair.name) } unless called
    end
  end

  # Marks materialization as failed and removes unresolved covered symbols.
  def fail_materialization : Nil
    LibLLVMM.orc_materialization_responsibility_fail_materialization(self)
  end

  # Transfers covered symbols to *unit*. The unit is consumed even on failure.
  def replace(unit : MaterializationUnit) : Nil
    unit.adopt(@callback_store)
    LLVMM.assert LibLLVMM.orc_materialization_responsibility_replace(self, unit.take_ownership)
  end

  # Delegates *symbols* to a new responsibility, consuming their entry references.
  def delegate(symbols : Enumerable(SymbolStringPoolEntry)) : MaterializationResponsibility
    entries = symbols.to_a
    raw = [] of LibLLVMM::OrcSymbolStringPoolEntryRef
    called = false
    begin
      entries.each { |symbol| raw << symbol.take_ownership }
      error = LibLLVMM.orc_materialization_responsibility_delegate(self, raw.to_unsafe, raw.size, out delegated)
      called = true
      LLVMM.assert error
      MaterializationResponsibility.new(delegated, @callback_store)
    ensure
      raw.each { |symbol| LibLLVMM.orc_release_symbol_string_pool_entry(symbol) } unless called
    end
  end

  # Disposes this responsibility after completion or failure. Idempotent.
  def dispose : Nil
    return if @unwrap.null?
    LibLLVMM.orc_dispose_materialization_responsibility(self)
    @unwrap = LibLLVMM::OrcMaterializationResponsibilityRef.null
  end

  def finalize
    LibLLVMM.orc_dispose_materialization_responsibility(self) unless @unwrap.null?
  end
end
