# src/llvmm/orc/execution_session.cr
# Specifies ORC lookup semantics.
alias LLVMM::Orc::LookupKind = LibLLVMM::OrcLookupKind

# Controls whether a lookup requires a symbol definition.
alias LLVMM::Orc::SymbolLookupFlags = LibLLVMM::OrcSymbolLookupFlags

# Controls which symbols a JITDylib exposes to a lookup.
alias LLVMM::Orc::JITDylibLookupFlags = LibLLVMM::OrcJITDylibLookupFlags

# :nodoc:
class LLVMM::Orc::LookupResult
  property exception : Exception?
  getter values = {} of String => Void*

  def initialize
    @exception = nil
  end
end

# Wraps LLVM's ORCv2 `ExecutionSession`, the top-level ORC context that owns
# the symbol string pool and every `JITDylib` of a JIT instance.
#
# Instances are obtained from `LLJIT#execution_session`. The underlying session
# is owned by the JIT and is disposed together with it; this wrapper never
# takes ownership.
@[Experimental("The C API wrapped by this type is marked as experimental by LLVM.")]
class LLVMM::Orc::ExecutionSession
  protected def initialize(@unwrap : LibLLVMM::OrcExecutionSessionRef, @callback_store : CallbackStore)
  end

  protected def callback_store : CallbackStore
    @callback_store
  end

  def to_unsafe
    @unwrap
  end

  # Interns *name* in the session's symbol string pool and returns the pooled
  # entry. Interning the same name twice yields the same underlying entry.
  #
  # The caller owns a reference to the returned entry and must call
  # `SymbolStringPoolEntry#release` on it when done.
  def intern(name : String) : SymbolStringPoolEntry
    SymbolStringPoolEntry.new(LibLLVMM.orc_execution_session_intern(self, name.check_no_null_byte))
  end

  # Returns the session's symbol string pool. The pool is owned by the session.
  def symbol_string_pool : SymbolStringPool
    SymbolStringPool.new(LibLLVMM.orc_execution_session_get_symbol_string_pool(self))
  end

  # Returns the `JITDylib` named *name*, or `nil` if the session has no dylib
  # with that name.
  def [](name : String) : JITDylib?
    if jd = LibLLVMM.orc_execution_session_get_jit_dylib_by_name(self, name.check_no_null_byte)
      JITDylib.new(jd, @callback_store)
    end
  end

  # Creates a new `JITDylib` with no definition generators and no link order.
  # The dylib is owned by the session and lives until the JIT is disposed.
  def create_bare_jit_dylib(name : String) : JITDylib
    JITDylib.new(LibLLVMM.orc_execution_session_create_bare_jit_dylib(self, name.check_no_null_byte), @callback_store)
  end

  # Creates a new `JITDylib` whose link order contains the dylib itself.
  # The caller must ensure *name* is unique. Raises if platform setup fails.
  def create_jit_dylib(name : String) : JITDylib
    LLVMM.assert LibLLVMM.orc_execution_session_create_jit_dylib(self, out jd, name.check_no_null_byte)
    JITDylib.new(jd, @callback_store)
  end

  # Looks up *symbols* through *search_order* and returns found addresses by name.
  # Search-order entries pair a `JITDylib` with `JITDylibLookupFlags`; symbol entries
  # pair a name with `SymbolLookupFlags`. Weakly referenced missing symbols are omitted.
  # Raises if a required symbol cannot be resolved or materialization fails.
  def lookup(
    search_order : Enumerable(Tuple(JITDylib, JITDylibLookupFlags)),
    symbols : Enumerable(Tuple(String, SymbolLookupFlags)),
    kind : LookupKind = LookupKind::Static,
  ) : Hash(String, Void*)
    order = search_order.to_a
    requested = symbols.to_a
    c_order = Array(LibLLVMM::OrcCJITDylibSearchOrderElement).new(order.size + 1) do |index|
      if index < order.size
        dylib, flags = order[index]
        LibLLVMM::OrcCJITDylibSearchOrderElement.new(jd: dylib.to_unsafe, jd_lookup_flags: flags)
      else
        LibLLVMM::OrcCJITDylibSearchOrderElement.new(jd: LibLLVMM::OrcJITDylibRef.null, jd_lookup_flags: JITDylibLookupFlags::MatchExportedSymbolsOnly)
      end
    end
    c_symbols = Array(LibLLVMM::OrcCLookupSetElement).new(requested.size + 1) do
      LibLLVMM::OrcCLookupSetElement.new(name: LibLLVMM::OrcSymbolStringPoolEntryRef.null, lookup_flags: SymbolLookupFlags::RequiredSymbol)
    end
    entries = [] of SymbolStringPoolEntry
    transferred = false
    result = LookupResult.new

    begin
      requested.each_with_index do |(name, flags), index|
        entry = intern(name)
        entries << entry
        c_symbols[index] = LibLLVMM::OrcCLookupSetElement.new(name: entry.to_unsafe, lookup_flags: flags)
      end
      LibLLVMM.orc_execution_session_lookup(self, kind, c_order.to_unsafe, order.size, c_symbols.to_unsafe, requested.size,
        ->(error : LibLLVMM::ErrorRef, pairs : LibLLVMM::OrcCSymbolMapPairs, count : LibLLVMM::SizeT, ctx : Void*) {
          lookup_result = Box(LookupResult).unbox(ctx)
          begin
            if error
              LLVMM.assert error
            else
              count.times do |index|
                pair = pairs[index]
                lookup_result.values[String.new(LibLLVMM.orc_symbol_string_pool_entry_str(pair.name))] = Pointer(Void).new(pair.address)
              end
            end
          rescue exception
            lookup_result.exception = exception
          end
        }, Box.box(result))
      transferred = true
    ensure
      entries.each(&.release) unless transferred
    end

    if exception = result.exception
      raise exception
    end
    result.values
  end

  # Registers *reporter* as the session's error reporter, replacing any
  # previously registered one. The reporter is invoked with each error that
  # reaches the session, e.g. failing lazy symbol resolutions. Reporter
  # exceptions are ignored because this C callback has no error channel.
  def on_error(&reporter : LLVMM::Error ->) : Nil
    box = @callback_store.keep(reporter)
    LibLLVMM.orc_execution_session_set_error_reporter(self, ->(ctx : Void*, err : LibLLVMM::ErrorRef) {
      begin
        Box(Proc(LLVMM::Error, Nil)).unbox(ctx).call(LLVMM::Error.new(err))
      rescue
      end
    }, box)
  end
end
