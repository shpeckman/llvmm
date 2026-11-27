# src/llvmm/orc/lljit_builder.cr
# Wraps LLVM's ORCv2 `LLVMOrcLLJITBuilder`, used to configure an `LLJIT`
# before construction.
#
# Ownership transfers to the `LLJIT` built from it: after `LLJIT.new(builder)`
# the builder is consumed and must not be used or disposed. If no `LLJIT` is
# ever built, the builder is disposed on `finalize` or via `#dispose`.
@[Experimental("The C API wrapped by this type is marked as experimental by LLVM.")]
class LLVMM::Orc::LLJITBuilder
  @object_linking_layer_creator : ObjectLinkingLayerCreator?

  protected def initialize(@unwrap : LibLLVMM::OrcLLJITBuilderRef)
    @dispose_on_finalize = true
    @callback_store = CallbackStore.new
    @object_linking_layer_creator = nil
  end

  # Creates a builder with default configuration.
  def self.new
    new(LibLLVMM.orc_create_lljit_builder)
  end

  def to_unsafe
    @unwrap
  end

  protected def callback_store : CallbackStore
    @callback_store
  end

  protected def object_linking_layer_creator : ObjectLinkingLayerCreator?
    @object_linking_layer_creator
  end

  # Sets a custom creator for the object linking layer. The block receives the
  # `ExecutionSession` and target triple, and must return a raw
  # `LibLLVMM::OrcObjectLayerRef` that the built JIT adopts. The block is kept
  # alive by this builder and the resulting `LLJIT`. If the block raises, `LLJIT.new`
  # cleans up the partially built JIT and re-raises the exception.
  def set_object_linking_layer_creator(&creator : ExecutionSession, String -> LibLLVMM::OrcObjectLayerRef) : Nil
    callback = ObjectLinkingLayerCreator.new(creator, @callback_store)
    @object_linking_layer_creator = callback
    box = @callback_store.keep(callback)
    LibLLVMM.orc_lljit_builder_set_object_linking_layer_creator(self, ->(ctx : Void*, es : LibLLVMM::OrcExecutionSessionRef, triple : LibLLVMM::Char*) {
      begin
        Box(ObjectLinkingLayerCreator).unbox(ctx).call(es, String.new(triple))
      rescue
        LibLLVMM.orc_create_rt_dyld_object_linking_layer_with_section_memory_manager(es)
      end
    }, box)
  end

  # Disposes the builder without building an `LLJIT`. Idempotent; also runs on
  # `finalize` unless ownership was transferred to an `LLJIT`.
  def dispose : Nil
    return if @unwrap.null?
    LibLLVMM.orc_dispose_lljit_builder(self)
    @unwrap = LibLLVMM::OrcLLJITBuilderRef.null
  end

  def finalize
    dispose if @dispose_on_finalize && !@unwrap.null?
  end

  # Internal ownership hand-off: disarms this builder's finalizer on the first
  # call. Yields if ownership was already taken, i.e. the builder is being
  # consumed twice.
  def take_ownership(&) : Nil
    if @dispose_on_finalize
      @dispose_on_finalize = false
    else
      yield
    end
  end
end
