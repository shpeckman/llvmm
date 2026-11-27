# src/llvmm/orc/ir_transform_layer.cr
# Wraps LLVM's ORCv2 `IRTransformLayer`, which applies a user transform to each
# `ThreadSafeModule` before it reaches the compile layer.
#
# Instances are borrowed from `LLJIT#ir_transform_layer`; they are not disposed
# independently and stay valid until the owning `LLJIT` is disposed.
@[Experimental("The C API wrapped by this type is marked as experimental by LLVM.")]
class LLVMM::Orc::IRTransformLayer
  protected def initialize(@unwrap : LibLLVMM::OrcIRTransformLayerRef, @callback_store : CallbackStore)
  end

  def to_unsafe
    @unwrap
  end

  # Sets the transform applied to every module passing through this layer.
  #
  # The block receives the module (borrowed — the layer keeps ownership) and the
  # `MaterializationResponsibility`, and may modify the module in place. Block
  # exceptions are returned to LLVM as string errors. The block is kept alive by
  # the owning `LLJIT` and may be called from JIT worker threads.
  def set_transform(&transform : ThreadSafeModule, LibLLVMM::OrcMaterializationResponsibilityRef ->) : Nil
    box = @callback_store.keep(transform)
    LibLLVMM.orc_ir_transform_layer_set_transform(self, ->(ctx : Void*, mod_in_out : LibLLVMM::OrcThreadSafeModuleRef*, mr : LibLLVMM::OrcMaterializationResponsibilityRef) {
      begin
        tsm = ThreadSafeModule.new(mod_in_out.value, dispose_on_finalize: false)
        Box(Proc(ThreadSafeModule, LibLLVMM::OrcMaterializationResponsibilityRef, Nil)).unbox(ctx).call(tsm, mr)
        Pointer(Void).null.as(LibLLVMM::ErrorRef)
      rescue exception
        CallbackStore.error(exception)
      end
    }, box)
  end
end
