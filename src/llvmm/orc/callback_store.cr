# src/llvmm/orc/callback_store.cr

# :nodoc:
class LLVMM::Orc::CallbackStore
  abstract class Entry
  end

  class TypedEntry(T) < Entry
    def initialize(@callback : T)
    end
  end

  @callbacks = [] of Entry
  @call_through_managers = [] of LLVMM::Orc::LazyCallThroughManager

  def keep(callback : T) : Void* forall T
    {% if T < Pointer || T.union_types.all? { |t| t == Nil || t < Reference } %}
      @callbacks << TypedEntry.new(callback)
      Box.box(callback)
    {% else %}
      boxed = Box(T).new(callback)
      @callbacks << TypedEntry.new(boxed)
      boxed.as(Void*)
    {% end %}
  end

  def attach(manager : LLVMM::Orc::LazyCallThroughManager) : Nil
    @call_through_managers << manager
  end

  def dispose_dependents : Nil
    @call_through_managers.each &.dispose
    @call_through_managers.clear
  end

  def self.error(exception : Exception) : LibLLVMM::ErrorRef
    message = exception.message || exception.class.name
    LibLLVMM.create_string_error(message.gsub('\0', "\\0"))
  end
end

# :nodoc:
class LLVMM::Orc::ObjectLinkingLayerCreator
  getter exception : Exception?

  def initialize(
    @creator : Proc(LLVMM::Orc::ExecutionSession, String, LibLLVMM::OrcObjectLayerRef),
    @callback_store : LLVMM::Orc::CallbackStore,
  )
    @exception = nil
  end

  def call(es : LibLLVMM::OrcExecutionSessionRef, triple : String) : LibLLVMM::OrcObjectLayerRef
    session = LLVMM::Orc::ExecutionSession.new(es, @callback_store)
    @creator.call(session, triple)
  rescue exception
    @exception = exception
    LibLLVMM.orc_create_rt_dyld_object_linking_layer_with_section_memory_manager(es)
  end
end
