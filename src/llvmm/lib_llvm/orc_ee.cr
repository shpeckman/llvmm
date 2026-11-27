# src/llvmm/lib_llvm/orc_ee.cr
lib LibLLVMM
  fun orc_create_rt_dyld_object_linking_layer_with_section_memory_manager = LLVMOrcCreateRTDyldObjectLinkingLayerWithSectionMemoryManager(es : OrcExecutionSessionRef) : OrcObjectLayerRef
end
