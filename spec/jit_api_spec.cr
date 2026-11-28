# spec/jit_api_spec.cr
require "./spec_helper"

private record Point, x : Int32, y : Int32

describe LLVMM::JIT do
  it "calls functions with scalar signatures" do
    LLVMM::JIT.new do |jit|
      mod = jit.new_module("scal")
      add = mod.functions.add("add", [jit.context.int32, jit.context.int32], jit.context.int32)
      add.basic_blocks.append("entry") do |builder|
        builder.ret(builder.add(add.params[0], add.params[1]))
      end
      jit.add_module(mod)

      jit.function("add", Int32, Int32, Int32).call(19, 23).should eq(42)
    end
  end

  it "maps Int64, Float64, Bool, Nil, and pointers" do
    LLVMM::JIT.new do |jit|
      mod = jit.new_module("breadth")
      int64_ty = jit.context.int64
      float64_ty = jit.context.double

      classify = mod.functions.add("classify", [int64_ty], jit.context.int1)
      classify.basic_blocks.append("entry") do |builder|
        builder.ret(builder.icmp(LLVMM::IntPredicate::SGT, classify.params[0], int64_ty.const_int(0)))
      end

      scale = mod.functions.add("scale", [float64_ty], float64_ty)
      scale.basic_blocks.append("entry") do |builder|
        builder.ret(builder.fmul(scale.params[0], float64_ty.const_double(4.0)))
      end

      sink = mod.functions.add("sink", [jit.context.void_pointer, jit.context.int32], jit.context.void)
      sink.basic_blocks.append("entry") do |builder|
        builder.store(sink.params[1], sink.params[0])
        builder.ret
      end

      jit.add_module(mod)

      jit.function("classify", Int64, Bool).call(-5_i64).should eq(false)
      jit.function("classify", Int64, Bool).call(9_i64).should eq(true)
      jit.function("scale", Float64, Float64).call(1.5).should eq(6.0)

      ptr = Pointer(Int32).malloc(1)
      jit.function("sink", Pointer(Int32), Int32, Nil).call(ptr, 7).should be_nil
      ptr.value.should eq(7)
    end
  end

  it "passes StaticArray and structs by value" do
    LLVMM::JIT.new do |jit|
      mod = jit.new_module("aggregates")
      int32_ty = jit.context.int32
      arr_ty = int32_ty.array(4)
      point_ty = jit.context.struct([int32_ty, int32_ty])

      sum_arr = mod.functions.add("sum_arr", [arr_ty], int32_ty)
      sum_arr.basic_blocks.append("entry") do |builder|
        a = builder.extract_value(sum_arr.params[0], 0)
        b = builder.extract_value(sum_arr.params[0], 1)
        c = builder.extract_value(sum_arr.params[0], 2)
        d = builder.extract_value(sum_arr.params[0], 3)
        builder.ret(builder.add(builder.add(a, b), builder.add(c, d)))
      end

      sum_point = mod.functions.add("sum_point", [point_ty], int32_ty)
      sum_point.basic_blocks.append("entry") do |builder|
        x = builder.extract_value(sum_point.params[0], 0)
        y = builder.extract_value(sum_point.params[0], 1)
        builder.ret(builder.add(x, y))
      end

      jit.add_module(mod)

      values = StaticArray(Int32, 4).new { |i| i + 1 }
      jit.function("sum_arr", StaticArray(Int32, 4), Int32).call(values).should eq(10)
      jit.function("sum_point", Point, Int32).call(Point.new(19, 23)).should eq(42)
    end
  end

  it "raises on unknown names and signature mismatches" do
    LLVMM::JIT.new do |jit|
      mod = jit.new_module("errors")
      inc = mod.functions.add("inc", [jit.context.int32], jit.context.int32)
      inc.basic_blocks.append("entry") do |builder|
        builder.ret(builder.add(inc.params[0], jit.context.int32.const_int(1)))
      end
      jit.add_module(mod)

      expect_raises(Exception, "no function named 'missing'") do
        jit.function("missing", Int32)
      end
      expect_raises(Exception, "returns i32, not i64") do
        jit.function("inc", Int32, Int64)
      end
      expect_raises(Exception, "argument 0 is i32, not i64") do
        jit.function("inc", Int64, Int32)
      end
    end
  end

  it "calls process symbols from JIT'd code" do
    LLVMM::JIT.new do |jit|
      mod = jit.new_module("proc_syms")
      int32_ty = jit.context.int32
      abs_fn = mod.functions.add("abs", [int32_ty], int32_ty)
      caller_fn = mod.functions.add("call_abs", [int32_ty], int32_ty)
      caller_fn.basic_blocks.append("entry") do |builder|
        result = builder.call(abs_fn.function_type, abs_fn, [caller_fn.params[0]], "absval")
        builder.ret result
      end
      jit.add_module(mod)
      jit.link_process_symbols

      jit.function("call_abs", Int32, Int32).call(-7).should eq(7)
    end
  end

  it "calls registered absolute symbols from JIT'd code" do
    LLVMM::JIT.new do |jit|
      mod = jit.new_module("abs_syms")
      int32_ty = jit.context.int32
      helper = mod.functions.add("llvmm_spec_double_it", [int32_ty], int32_ty)
      caller_fn = mod.functions.add("via_helper", [int32_ty], int32_ty)
      caller_fn.basic_blocks.append("entry") do |builder|
        result = builder.call(helper.function_type, helper, [caller_fn.params[0]], "doubled")
        builder.ret result
      end
      jit.add_module(mod)
      address = Pointer(Void).new(->llvmm_spec_double_it(Int32).pointer.address)
      jit.define("llvmm_spec_double_it", address)

      jit.function("via_helper", Int32, Int32).call(21).should eq(42)
    end
  end

  it "builds and calls functions with the module DSL" do
    LLVMM::JIT.new do |jit|
      jit.module("dsl") do |mod|
        mod.function("sum_point", Point, Int32) do |func, builder|
          x = builder.extract_value(func.params[0], 0)
          y = builder.extract_value(func.params[0], 1)
          builder.ret(builder.add(x, y))
        end
      end

      jit.function("sum_point", Point, Int32).call(Point.new(19, 23)).should eq(42)
    end
  end

  it "does not submit modules that fail verification" do
    LLVMM::JIT.new do |jit|
      expect_raises(Exception, "Module validation failed") do
        jit.module("invalid") do |mod|
          mod.function("broken", Int32) do |func, builder|
          end
        end
      end

      expect_raises(Exception, "no function named 'broken'") do
        jit.function("broken", Int32)
      end
    end
  end

  it "runs configured pass pipelines before submission" do
    LLVMM::JIT.new(passes: "default<O2>") do |jit|
      mod = jit.new_module("optimized")
      int32 = jit.context.int32
      func = mod.functions.add("identity", [int32], int32)
      product = uninitialized LLVMM::Value

      func.basic_blocks.append("entry") do |builder|
        product = builder.mul(func.params[0], int32.const_int(0))
        builder.ret(builder.add(func.params[0], product))
      end

      unoptimized = mod.to_s
      jit.add_module(mod)
      mod.to_s.should_not eq(unoptimized)
      jit.function("identity", Int32, Int32).call(42).should eq(42)
    end
  end

  it "raises on invalid configured pass pipelines" do
    LLVMM::JIT.new(passes: "not-a-real-pass") do |jit|
      expect_raises(Exception) do
        jit.module("bad_pipeline") do |mod|
          mod.function("answer", Int32) do |func, builder|
            builder.ret(jit.context.int32.const_int(42))
          end
        end
      end
    end
  end

  it "declares and defines typed host functions" do
    LLVMM::JIT.new do |jit|
      jit.module("typed_host") do |mod|
        helper = mod.function("llvmm_spec_double_it", Int32, Int32)
        mod.function("via_typed_helper", Int32, Int32) do |func, builder|
          result = builder.call(helper.function_type, helper, [func.params[0]])
          builder.ret(result)
        end
      end
      jit.define("llvmm_spec_double_it", ->llvmm_spec_double_it(Int32))

      jit.function("via_typed_helper", Int32, Int32).call(21).should eq(42)

      factor = 2
      closure = ->(x : Int32) { x * factor }
      expect_raises(ArgumentError, "must be non-capturing") do
        jit.define("closure", closure)
      end
    end
  end

  it "parses, verifies, and calls textual IR" do
    LLVMM::JIT.new do |jit|
      jit.add_ir(<<-IR)
        define i32 @answer() {
        entry:
          ret i32 42
        }
        IR

      jit.function("answer", Int32).call.should eq(42)
      expect_raises(Exception) do
        jit.add_ir("this is not LLVM IR")
      end
    end
  end

  it "calls through function pointers and raw addresses" do
    LLVMM::JIT.new do |jit|
      ctx = jit.context
      jit.module("callee") do |mod|
        mod.function("triple", Int32, Int32) do |func, builder|
          builder.ret(builder.mul(func.params[0], ctx.int32.const_int(3)))
        end
      end
      jit.module("indirect") do |mod|
        fn_ty = LLVMM::Type.function([ctx.int32], ctx.int32)
        mod.function("apply", Pointer(Void), Int32, Int32) do |func, builder|
          builder.ret(builder.call(fn_ty, func.params[0], [func.params[1]]))
        end
        mod.function("apply_slot", Pointer(Void), Int32, Int32) do |func, builder|
          target = builder.load(ctx.void_pointer, func.params[0])
          builder.ret(builder.call(fn_ty, target, [func.params[1]]))
        end
      end

      triple = jit.address("triple")
      jit.function("apply", Pointer(Void), Int32, Int32).call(triple, 14).should eq(42)
      slot = Pointer(Void*).malloc(1, triple)
      jit.function("apply_slot", Pointer(Void), Int32, Int32).call(slot.as(Void*), 7).should eq(21)
      expect_raises(Exception) { jit.address("missing") }
    end
  end

  it "builds getelementptr with an Array(Value) of indices" do
    LLVMM::JIT.new do |jit|
      ctx = jit.context
      pair = ctx.struct([ctx.int32, ctx.int32])
      jit.module("gep") do |mod|
        mod.function("second", Pointer(Void), Int32) do |func, builder|
          field = builder.inbounds_gep(pair, func.params[0], [ctx.int32.const_int(0), ctx.int32.const_int(1)])
          builder.ret(builder.load(ctx.int32, field))
        end
      end

      cells = StaticArray[19, 42]
      jit.function("second", Pointer(Void), Int32).call(cells.to_unsafe.as(Void*)).should eq(42)
    end
  end

  it "guarantees tail calls with the tail calling convention" do
    LLVMM::JIT.new do |jit|
      ctx = jit.context
      jit.module("tail") do |mod|
        loop_fn = mod.function("count_down", Int64, Int64, Int64)
        loop_fn.call_convention = LLVMM::CallConvention::Tail
        loop_fn.basic_blocks.append("entry") do |builder|
          done = loop_fn.basic_blocks.append("done")
          step = loop_fn.basic_blocks.append("step")
          builder.cond(builder.icmp(LLVMM::IntPredicate::EQ, loop_fn.params[0], ctx.int64.const_int(0)), done, step)
          builder.position_at_end(done)
          builder.ret(loop_fn.params[1])
          builder.position_at_end(step)
          one = ctx.int64.const_int(1)
          call = builder.call(loop_fn.function_type, loop_fn, [builder.sub(loop_fn.params[0], one), builder.add(loop_fn.params[1], one)])
          call.call_convention = LLVMM::CallConvention::Tail
          call.tail_call_kind = LLVMM::TailCallKind::MustTail
          builder.ret(call)
        end
        mod.function("run_count", Int64, Int64) do |func, builder|
          call = builder.call(loop_fn.function_type, loop_fn, [func.params[0], ctx.int64.const_int(0)])
          call.call_convention = LLVMM::CallConvention::Tail
          builder.ret(call)
        end
        mod.mod.to_s.should contain("musttail call tailcc")
      end

      jit.function("run_count", Int64, Int64).call(10_000_000_i64).should eq(10_000_000_i64)
    end
  end

  it "compiles modules to objects that a later JIT loads" do
    source = <<-IR
      @offset = external global i64

      define i64 @shift(i64 %x) {
      entry:
        %offset = load i64, ptr @offset
        %sum = add i64 %x, %offset
        ret i64 %sum
      }
      IR
    offset = Pointer(Int64).malloc(1, 40_i64)
    object = LLVMM::JIT.new(passes: "default<O1>", opt_level: LLVMM::CodeGenOptLevel::Aggressive) do |jit|
      mod = jit.context.parse_ir(LLVMM::MemoryBuffer.create_copy(source.to_slice, "shift"))
      bytes = jit.compile(mod)
      bytes
    end
    object.size.should be > 0

    LLVMM::JIT.new do |jit|
      jit.define("offset", offset.as(Void*))
      tracker = jit.create_resource_tracker
      jit.add_object(object, tracker)
      shift = Proc(Int64, Int64).new(jit.address("shift"), Pointer(Void).null)
      shift.call(2_i64).should eq(42)
      expect_raises(Exception, "no function named 'shift'") { jit.function("shift", Int64, Int64) }
      jit.remove(tracker)
      expect_raises(Exception) { jit.address("shift") }
      expect_raises(ArgumentError, "already removed") { jit.add_object(object, tracker) }
    end
  end

  it "unloads and redefines code with resource trackers" do
    LLVMM::JIT.new do |jit|
      first = jit.create_resource_tracker
      jit.module("v1", first) do |mod|
        mod.function("version", Int32) { |_, builder| builder.ret(jit.context.int32.const_int(1)) }
      end
      jit.function("version", Int32).call.should eq(1)

      expect_raises(Exception) do
        jit.module("dup") do |mod|
          mod.function("version", Int64) { |_, builder| builder.ret(jit.context.int64.const_int(9)) }
        end
      end
      jit.function("version", Int32).call.should eq(1)

      jit.remove(first)
      expect_raises(Exception, "no function named 'version'") { jit.function("version", Int32) }
      expect_raises(ArgumentError, "already removed") { jit.remove(first) }

      second = jit.create_resource_tracker
      jit.add_ir(<<-IR, second)
        define i32 @version() {
        entry:
          ret i32 2
        }
        IR
      jit.function("version", Int32).call.should eq(2)
      jit.create_resource_tracker
    end
  end

  it "records only defined functions, not declarations" do
    LLVMM::JIT.new do |jit|
      jit.module("decl_only") do |mod|
        helper = mod.function("llvmm_spec_double_it", Int64, Int64)
        mod.function("uses_helper", Int64, Int64) do |func, builder|
          builder.ret(builder.call(helper.function_type, helper, [func.params[0]]))
        end
      end

      expect_raises(Exception, "no function named 'llvmm_spec_double_it'") do
        jit.function("llvmm_spec_double_it", Int64, Int64)
      end
    end
  end

  it "defines many host symbols at once" do
    LLVMM::JIT.new do |jit|
      jit.module("batch") do |mod|
        dbl = mod.function("llvmm_spec_double_it", Int32, Int32)
        neg = mod.function("llvmm_spec_negate", Int64, Int64)
        mod.function("combo", Int32, Int64, Int64) do |func, builder|
          doubled = builder.sext(builder.call(dbl.function_type, dbl, [func.params[0]]), jit.context.int64)
          builder.ret(builder.add(doubled, builder.call(neg.function_type, neg, [func.params[1]])))
        end
      end
      jit.define({
        "llvmm_spec_double_it" => ->llvmm_spec_double_it(Int32),
        "llvmm_spec_negate"    => ->llvmm_spec_negate(Int64),
      })

      jit.function("combo", Int32, Int64, Int64).call(25, 8_i64).should eq(42)

      factor = 3
      expect_raises(ArgumentError, "must be non-capturing") do
        jit.define({"good" => ->llvmm_spec_negate(Int64), "bad" => ->(x : Int64) { x * factor }})
      end
      expect_raises(Exception) do
        jit.define({"llvmm_spec_negate" => ->llvmm_spec_negate(Int64)})
      end
    end
  end

  it "propagates Crystal exceptions raised by host functions through JIT'd frames" do
    LLVMM::JIT.new do |jit|
      jit.module("unwind") do |mod|
        helper = mod.function("llvmm_spec_raise_if_positive", Int32, Int32)
        caller_fn = mod.function("via_raiser", Int32, Int32) do |func, builder|
          builder.ret(builder.call(helper.function_type, helper, [func.params[0]]))
        end
        caller_fn.add_attribute("uwtable", value: "2")
      end
      jit.define("llvmm_spec_raise_if_positive", ->llvmm_spec_raise_if_positive(Int32))

      via = jit.function("via_raiser", Int32, Int32)
      via.call(0).should eq(0)
      expect_raises(Exception, "positive 5") { via.call(5) }
      via.call(-1).should eq(-1)
    end
  end

  it "prepares target triples and data layouts on every submission path" do
    LLVMM::JIT.new do |jit|
      first = jit.new_module("prepared")
      second = jit.context.new_module("caller_built")
      int32 = jit.context.int32

      {first, second}.each_with_index do |mod, index|
        mod.target.should eq("")
        mod.data_layout_string.should eq("")
        func = mod.functions.add("prepared_#{index}", [] of LLVMM::Type, int32)
        func.basic_blocks.append("entry") do |builder|
          builder.ret(int32.const_int(40 + index))
        end
        jit.add_module(mod)
        mod.target.should eq(jit.@jit.triple_string)
        mod.data_layout_string.should eq(jit.data_layout_string)
      end

      jit.add_ir(<<-IR)
        define i32 @prepared_ir() {
        entry:
          ret i32 43
        }
        IR

      jit.function("prepared_0", Int32).call.should eq(40)
      jit.function("prepared_1", Int32).call.should eq(41)
      jit.function("prepared_ir", Int32).call.should eq(43)
    end
  end

  it "rejects incompatible target triples and data layouts" do
    LLVMM::JIT.new do |jit|
      wrong_triple = jit.new_module("wrong_triple")
      wrong_triple.target = "not-the-jit-target"
      expect_raises(ArgumentError, "has target triple") do
        jit.add_module(wrong_triple)
      end

      wrong_layout = jit.new_module("wrong_layout")
      wrong_layout.data_layout_string = "e-p:32:32"
      expect_raises(ArgumentError, "has data layout") do
        jit.add_module(wrong_layout)
      end
    end
  end

  it "survives many create/add/call/dispose cycles" do
    25.times do |i|
      LLVMM::JIT.new do |jit|
        mod = jit.new_module("cycle_#{i}")
        int32_ty = jit.context.int32
        fn = mod.functions.add("roundtrip", [int32_ty], int32_ty)
        fn.basic_blocks.append("entry") do |builder|
          builder.ret(builder.add(fn.params[0], int32_ty.const_int(1)))
        end
        jit.add_module(mod)
        jit.function("roundtrip", Int32, Int32).call(i).should eq(i + 1)
      end
    end
  end
end

fun llvmm_spec_double_it(x : Int32) : Int32
  x * 2
end

fun llvmm_spec_negate(x : Int64) : Int64
  -x
end

fun llvmm_spec_raise_if_positive(x : Int32) : Int32
  raise "positive #{x}" if x > 0
  x
end
