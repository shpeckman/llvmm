# spec/orc_api_spec.cr
require "./spec_helper"

private def orc_spec_context : Tuple(LLVMM::Orc::ThreadSafeContext, LLVMM::Context)
  {% if LibLLVMM::IS_LT_210 %}
    ts_context = LLVMM::Orc::ThreadSafeContext.new
    {ts_context, ts_context.context}
  {% else %}
    context = LLVMM::Context.new
    {LLVMM::Orc::ThreadSafeContext.new(context), context}
  {% end %}
end

private def with_lljit(&)
  LLVMM.init_native_target
  ts_context, context = orc_spec_context
  lljit = LLVMM::Orc::LLJIT.new(LLVMM::Orc::LLJITBuilder.new)
  begin
    yield lljit, context, ts_context
  ensure
    lljit.dispose
    ts_context.dispose
  end
end

private def orc_module(context : LLVMM::Context, lljit : LLVMM::Orc::LLJIT, name : String, value : Int32 = 42) : LLVMM::Module
  mod = context.new_module(name)
  mod.target = lljit.triple_string
  mod.data_layout_string = lljit.data_layout_string
  int32 = context.int32
  func = mod.functions.add(name, [] of LLVMM::Type, int32)
  func.basic_blocks.append("entry") do |builder|
    builder.ret(int32.const_int(value))
  end
  mod
end

private def add_orc_module(lljit : LLVMM::Orc::LLJIT, context : LLVMM::Context, ts_context : LLVMM::Orc::ThreadSafeContext, name : String, value : Int32 = 42, dylib : LLVMM::Orc::JITDylib = lljit.main_jit_dylib, tracker : LLVMM::Orc::ResourceTracker? = nil) : Nil
  mod = orc_module(context, lljit, name, value)
  tsm = LLVMM::Orc::ThreadSafeModule.new(mod, ts_context)
  if tracker
    lljit.add_llvm_ir_module_with_rt(tracker, tsm)
  else
    lljit.add_llvm_ir_module(dylib, tsm)
  end
end

private def orc_object(context : LLVMM::Context, lljit : LLVMM::Orc::LLJIT, name : String, value : Int32 = 42) : LLVMM::MemoryBuffer
  mod = orc_module(context, lljit, name, value)
  machine = LLVMM::Target.from_triple(lljit.triple_string).create_target_machine(lljit.triple_string)
  machine.emit_obj_to_memory_buffer(mod)
end

private def call_orc_int32(address : Void*) : Int32
  typeof(-> : Int32 { 0 }).new(address, Pointer(Void).null).call
end

private def call_orc_int32_arg(address : Void*, value : Int32 = 0) : Int32
  typeof(->(value : Int32) : Int32 { value }).new(address, Pointer(Void).null).call(value)
end

private def orc_callable_flags : LibLLVMM::JITSymbolFlags
  generic = LibLLVMM::JITSymbolGenericFlags::Exported | LibLLVMM::JITSymbolGenericFlags::Callable
  LibLLVMM::JITSymbolFlags.new(generic_flags: generic.value, target_flags: 0_u8)
end


describe LLVMM::Orc do
  it "keeps IR transform callbacks alive across garbage collection" do
    LLVMM::JIT.new do |jit|
      calls = 0
      jit.@jit.ir_transform_layer.set_transform do |tsm, mr|
        calls += 1
      end

      10.times { GC.collect }
      jit.module("gc_transform") do |mod|
        mod.function("answer", Int32) do |func, builder|
          builder.ret(jit.context.int32.const_int(42))
        end
      end

      jit.function("answer", Int32).call.should eq(42)
      calls.should eq(1)
    end
  end

  it "returns IR transform exceptions as LLVM errors" do
    LLVMM::JIT.new do |jit|
      errors = [] of String
      jit.@jit.execution_session.on_error do |error|
        errors << error.message
      end
      jit.@jit.ir_transform_layer.set_transform do |tsm, mr|
        raise "transform failed"
      end
      jit.module("failed_transform") do |mod|
        mod.function("answer", Int32) do |func, builder|
          builder.ret(jit.context.int32.const_int(42))
        end
      end

      10.times { GC.collect }
      expect_raises(Exception, /Failed to materialize symbols/) do
        jit.function("answer", Int32)
      end
      errors.any?(&.includes?("transform failed")).should be_true
    end
  end

  it "keeps process symbol filters alive and contains filter exceptions" do
    LLVMM::JIT.new do |jit|
      filter_calls = 0
      jit.@jit.main_jit_dylib.link_symbols_from_current_process(jit.@jit.global_prefix) do |name|
        filter_calls += 1
        name == "abs" || name == "_abs"
      end
      10.times { GC.collect }

      mod = jit.new_module("filtered_process_symbols")
      int32 = jit.context.int32
      abs_fn = mod.functions.add("abs", [int32], int32)
      caller_fn = mod.functions.add("filtered_abs", [int32], int32)
      caller_fn.basic_blocks.append("entry") do |builder|
        result = builder.call(abs_fn.function_type, abs_fn, [caller_fn.params[0]])
        builder.ret(result)
      end
      jit.add_module(mod)

      jit.function("filtered_abs", Int32, Int32).call(-9).should eq(9)
      filter_calls.should be > 0
    end

    LLVMM::JIT.new do |jit|
      filter_calls = 0
      jit.@jit.main_jit_dylib.link_symbols_from_current_process(jit.@jit.global_prefix) do |name|
        filter_calls += 1
        raise "filter failed"
      end
      jit.add_ir(<<-IR)
        declare i32 @abs(i32)
        define i32 @contained_filter_error(i32 %value) {
        entry:
          %result = call i32 @abs(i32 %value)
          ret i32 %result
        }
        IR

      jit.function("contained_filter_error", Int32, Int32).call(-9).should eq(9)
      filter_calls.should be > 0
    end
  end

  it "returns module callback exceptions as LLVM errors" do
    ts_context, context = orc_spec_context
    mod = context.new_module("callback_error")
    tsm = LLVMM::Orc::ThreadSafeModule.new(mod, ts_context)

    expect_raises(Exception, "module callback failed") do
      tsm.with_module_do do |borrowed|
        raise "module callback failed"
      end
    end

    tsm.dispose
    tsm.dispose
    ts_context.dispose
    ts_context.dispose
  end

  it "re-raises object linking layer creator exceptions without escaping C" do
    LLVMM.init_native_target
    builder = LLVMM::Orc::LLJITBuilder.new
    builder.set_object_linking_layer_creator do |session, triple|
      raise "creator failed"
    end

    expect_raises(Exception, "creator failed") do
      LLVMM::Orc::LLJIT.new(builder)
    end
    10.times { GC.collect }
  end

  it "supports repeated ORC disposal and garbage collection" do
    builder = LLVMM::Orc::LLJITBuilder.new
    builder.dispose
    builder.dispose

    LLVMM.init_native_target
    lljit = LLVMM::Orc::LLJIT.new(LLVMM::Orc::LLJITBuilder.new)
    lljit.dispose
    lljit.dispose

    error = LLVMM::Error.string("disposable")
    error.consume
    error.consume
    10.times { GC.collect }
  end

  it "runs IR transforms and reports their failures through the session" do
    with_lljit do |lljit, context, ts_context|
      calls = 0
      errors = [] of String
      lljit.execution_session.on_error do |error|
        errors << error.message
      end
      lljit.ir_transform_layer.set_transform do |tsm, mr|
        calls += 1
        tsm.with_module_do do |mod|
          mod.name.should eq("ir_transform")
        end
      end

      add_orc_module(lljit, context, ts_context, "ir_transform", 42)
      10.times { GC.collect }
      call_orc_int32(lljit.lookup("ir_transform")).should eq(42)
      calls.should eq(1)

      lljit.ir_transform_layer.set_transform do |tsm, mr|
        raise "direct transform failed"
      end
      add_orc_module(lljit, context, ts_context, "failed_ir_transform", 42)
      expect_raises(Exception) { lljit.lookup("failed_ir_transform") }
      errors.any?(&.includes?("direct transform failed")).should be_true
    end
  end

  it "runs object transforms for LLJIT object submission" do
    with_lljit do |lljit, context, ts_context|
      calls = 0
      lljit.obj_transform_layer.set_transform do |buffer|
        calls += 1
        LibLLVMM.get_buffer_size(buffer.value).should be > 0
      end

      lljit.add_object_file(lljit.main_jit_dylib, orc_object(context, lljit, "transformed_object", 42))
      10.times { GC.collect }
      call_orc_int32(lljit.lookup("transformed_object")).should eq(42)
      calls.should eq(1)
    end
  end

  it "looks up symbols with explicit search order and flags" do
    with_lljit do |lljit, context, ts_context|
      session = lljit.execution_session
      main = lljit.main_jit_dylib
      other = session.create_jit_dylib("lookup_other")
      add_orc_module(lljit, context, ts_context, "lookup_main", 40, dylib: main)
      add_orc_module(lljit, context, ts_context, "lookup_other", 41, dylib: other)

      results = session.lookup(
        [
          {other, LLVMM::Orc::JITDylibLookupFlags::MatchAllSymbols},
          {main, LLVMM::Orc::JITDylibLookupFlags::MatchExportedSymbolsOnly},
        ],
        [
          {"lookup_other", LLVMM::Orc::SymbolLookupFlags::RequiredSymbol},
          {"lookup_main", LLVMM::Orc::SymbolLookupFlags::RequiredSymbol},
          {"missing_weak", LLVMM::Orc::SymbolLookupFlags::WeaklyReferencedSymbol},
        ]
      )
      results.size.should eq(2)
      call_orc_int32(results["lookup_other"]).should eq(41)
      call_orc_int32(results["lookup_main"]).should eq(40)

      expect_raises(Exception) do
        session.lookup(
          [{main, LLVMM::Orc::JITDylibLookupFlags::MatchExportedSymbolsOnly}],
          [{"missing_required", LLVMM::Orc::SymbolLookupFlags::RequiredSymbol}]
        )
      end
    end
  end

  it "defines absolute symbols at JITDylib level" do
    with_lljit do |lljit, context, ts_context|
      session = lljit.execution_session
      address = Pointer(Void).new(->llvmm_spec_orc_generated_answer(Int32).pointer.address)
      lljit.main_jit_dylib.define(session.intern("absolute_answer"), address)
      call_orc_int32_arg(lljit.lookup("absolute_answer")).should eq(42)
    end
  end

  it "customizes materialization, delegation, and additional definitions" do
    with_lljit do |lljit, context, ts_context|
      session = lljit.execution_session
      main = lljit.main_jit_dylib
      address = Pointer(Void).new(->llvmm_spec_orc_generated_answer(Int32).pointer.address)
      flags = orc_callable_flags
      symbols = [
        {session.intern("custom_a"), flags},
        {session.intern("custom_b"), flags},
      ]

      unit = LLVMM::Orc::MaterializationUnit.custom("custom_unit", symbols) do |mr|
        mr.target_dylib.to_unsafe.should eq(main.to_unsafe)
        mr.execution_session.to_unsafe.should eq(session.to_unsafe)
        mr.symbols.map(&.[0]).sort.should eq(["custom_a", "custom_b"])
        mr.requested_symbols.should contain("custom_a")
        mr.initializer_symbol.should be_nil

        delegated = mr.delegate([session.intern("custom_b")])
        mr.define_materializing([{session.intern("custom_extra"), flags}])
        mr.notify_resolved([
          {session.intern("custom_a"), address},
          {session.intern("custom_extra"), address},
        ])
        mr.notify_emitted
        delegated.notify_resolved([{session.intern("custom_b"), address}])
        delegated.notify_emitted
        delegated.dispose
      end
      main.define(unit)
      unit.dispose

      call_orc_int32_arg(lljit.lookup("custom_a")).should eq(42)
      call_orc_int32_arg(lljit.lookup("custom_b")).should eq(42)
      call_orc_int32_arg(lljit.lookup("custom_extra")).should eq(42)
    end
  end

  it "replaces materialization units and contains materializer exceptions" do
    with_lljit do |lljit, context, ts_context|
      session = lljit.execution_session
      main = lljit.main_jit_dylib
      address = Pointer(Void).new(->llvmm_spec_orc_generated_answer(Int32).pointer.address)
      unit = LLVMM::Orc::MaterializationUnit.custom(
        "replacement_unit",
        [{session.intern("replacement"), orc_callable_flags}]
      ) do |mr|
        replacement = LLVMM::Orc::MaterializationUnit.absolute(session.intern("replacement"), address)
        mr.replace(replacement)
      end
      main.define(unit)
      call_orc_int32_arg(lljit.lookup("replacement")).should eq(42)

      failed = LLVMM::Orc::MaterializationUnit.custom(
        "failed_unit",
        [{session.intern("failed_custom"), orc_callable_flags}]
      ) do |mr|
        raise "custom materializer failed"
      end
      main.define(failed)
      expect_raises(Exception) { lljit.lookup("failed_custom") }
    end
  end

  it "disposes lazy call-through managers before their LLJIT" do
    with_lljit do |lljit, context, ts_context|
      session = lljit.execution_session
      stubs = LLVMM::Orc::IndirectStubsManager.new(lljit.triple_string)
      call_through = LLVMM::Orc::LazyCallThroughManager.new(lljit.triple_string, session)
      add_orc_module(lljit, context, ts_context, "owned_lazy_target", 42)
      lazy = session.create_jit_dylib("owned_lazy")
      lazy.define(LLVMM::Orc::MaterializationUnit.lazy_reexports(
        call_through,
        stubs,
        lljit.main_jit_dylib,
        [{session.intern("owned_lazy_answer"), session.intern("owned_lazy_target"), orc_callable_flags}]
      ))
      results = session.lookup(
        [{lazy, LLVMM::Orc::JITDylibLookupFlags::MatchAllSymbols}],
        [{"owned_lazy_answer", LLVMM::Orc::SymbolLookupFlags::RequiredSymbol}]
      )
      call_orc_int32_arg(results["owned_lazy_answer"]).should eq(42)

      lljit.dispose
      call_through.to_unsafe.null?.should be_true
      call_through.dispose
      stubs.dispose
    end
  end

  it "calls lazy reexports through local managers" do
    with_lljit do |lljit, context, ts_context|
      session = lljit.execution_session
      stubs = LLVMM::Orc::IndirectStubsManager.new(lljit.triple_string)
      call_through = LLVMM::Orc::LazyCallThroughManager.new(lljit.triple_string, session)
      begin
        add_orc_module(lljit, context, ts_context, "lazy_target", 42)
        lazy = session.create_jit_dylib("lazy")
        unit = LLVMM::Orc::MaterializationUnit.lazy_reexports(
          call_through,
          stubs,
          lljit.main_jit_dylib,
          [{session.intern("lazy_answer"), session.intern("lazy_target"), orc_callable_flags}]
        )
        lazy.define(unit)

        results = session.lookup(
          [{lazy, LLVMM::Orc::JITDylibLookupFlags::MatchAllSymbols}],
          [{"lazy_answer", LLVMM::Orc::SymbolLookupFlags::RequiredSymbol}]
        )
        call_orc_int32_arg(results["lazy_answer"]).should eq(42)
      ensure
        call_through.dispose
        call_through.dispose
        stubs.dispose
        stubs.dispose
      end
    end
  end
end

fun llvmm_spec_orc_generated_answer(value : Int32) : Int32
  42
end
