# src/llvmm/orc/lazy_reexports.cr
# Wraps an owned local ORC indirect-stubs manager.
@[Experimental("The C API wrapped by this type is marked as experimental by LLVM.")]
class LLVMM::Orc::IndirectStubsManager
  protected def initialize(@unwrap : LibLLVMM::OrcIndirectStubsManagerRef)
  end

  # Creates a manager for *triple*.
  def self.new(triple : String)
    new(LibLLVMM.orc_create_local_indirect_stubs_manager(triple.check_no_null_byte))
  end

  def to_unsafe
    @unwrap
  end

  # Disposes the manager. Idempotent; call before disposing its execution session.
  def dispose : Nil
    return if @unwrap.null?
    LibLLVMM.orc_dispose_indirect_stubs_manager(self)
    @unwrap = LibLLVMM::OrcIndirectStubsManagerRef.null
  end

  def finalize
    LibLLVMM.orc_dispose_indirect_stubs_manager(self) unless @unwrap.null?
  end
end

# Wraps an owned local ORC lazy-call-through manager.
@[Experimental("The C API wrapped by this type is marked as experimental by LLVM.")]
class LLVMM::Orc::LazyCallThroughManager
  protected def initialize(@unwrap : LibLLVMM::OrcLazyCallThroughManagerRef)
  end

  # Creates a manager for *triple* in *session*. Lazy failures jump to
  # *error_handler*; supply a valid handler if lazy compilation can fail.
  #
  # The `LLJIT` owning *session* disposes the manager before itself, so the manager
  # never outlives the session.
  def self.new(triple : String, session : ExecutionSession, error_handler : Void* = Pointer(Void).null)
    LLVMM.assert LibLLVMM.orc_create_local_lazy_call_through_manager(triple.check_no_null_byte, session, error_handler.address.to_u64, out manager)
    new(manager).tap { |created| session.callback_store.attach(created) }
  end

  def to_unsafe
    @unwrap
  end

  # Disposes the manager. Idempotent.
  def dispose : Nil
    return if @unwrap.null?
    LibLLVMM.orc_dispose_lazy_call_through_manager(self)
    @unwrap = LibLLVMM::OrcLazyCallThroughManagerRef.null
  end

  def finalize
    LibLLVMM.orc_dispose_lazy_call_through_manager(self) unless @unwrap.null?
  end
end
