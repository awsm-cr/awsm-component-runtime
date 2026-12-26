require "../../spec_helper"

private alias Limits = Awsm::Runtime::ExecutionLimits

# Calls `run` of the component in *wat*.
private def run(wat : String, limits : Limits = Limits.default, &) : Awsm::Component::Value?
  store = Awsm::Component::Store.new(limits)
  yield store
  Awsm::Component::Linker.new.instantiate(store, Awsm::Component.load(Awsm::Component::Text::Parser.parse(wat))).call("run")
end

private def run(wat : String, limits : Limits = Limits.default) : Awsm::Component::Value?
  run(wat, limits) { }
end

# Counts to 100,000, which takes several times as many instructions.
private WORK = <<-WAT
  (local $i i32) (loop (br_if 0 (i32.lt_u (local.tee $i (i32.add (local.get $i) (i32.const 1))) (i32.const 100000))))
  WAT
private MILLION = Limits.new(max_instructions: 1_000_000_u64)

# A component that calls `body` with built-ins and *funcs* at hand.
private def program(definitions : String, imports : Hash(String, String), body : String, async : Bool = false) : String
  <<-WAT
    (component
      #{definitions}
      (core module $m
        #{imports.join('\n') { |name, type| %[(import "" "#{name}" (func $#{name} #{type}))] }}
        #{body})
      (core instance $i (instantiate $m (with "" (instance #{imports.keys.join(' ') { |name| %[(export "#{name}" (func $#{name}))] }}))))
      (func (export "run") #{async ? "async" : ""} (canon lift (core func $i "run"))))
    WAT
end

describe "Isolation of components" do
  it "counts the instructions of components that a component calls" do
    wat = ->(calls : Int32) do
      program(<<-WAT, {"work" => ""}, <<-BODY)
        (component $inner
          (core module $m (func (export "work") #{WORK}))
          (core instance $i (instantiate $m))
          (func (export "work") (canon lift (core func $i "work"))))
        (instance $inner (instantiate $inner))
        (core func $work (canon lower (func $inner "work")))
        WAT
        (func (export "run") #{"(call $work)" * calls})
        BODY
    end
    run(wat.call(1), MILLION)
    expect_raises(Awsm::Runtime::GasExhausted) { run(wat.call(20), MILLION) }
  end

  it "counts the instructions of callbacks" do
    wat = ->(calls : Int32) { <<-WAT }
      (component
        (core func $return (canon task.return))
        (core module $m
          (import "" "return" (func $return))
          (global $n (mut i32) (i32.const 0))
          (func (export "run") (result i32) (i32.const 1))
          (func (export "callback") (param i32 i32 i32) (result i32)
            #{WORK}
            (global.set $n (i32.add (global.get $n) (i32.const 1)))
            (if (i32.lt_u (global.get $n) (i32.const #{calls})) (then (return (i32.const 1))))
            (call $return)
            (i32.const 0)))
        (core instance $i (instantiate $m (with "" (instance (export "return" (func $return))))))
        (func (export "run") async (canon lift (core func $i "run") async (callback (core func $i "callback")))))
      WAT
    run(wat.call(1), MILLION)
    expect_raises(Awsm::Runtime::GasExhausted) { run(wat.call(20), MILLION) }
  end

  it "counts the instructions of all start functions together" do
    wat = ->(instances : Int32) { <<-WAT }
      (component
        (core module $m (func $start #{WORK}) (start $start) (func (export "run")))
        #{"(core instance (instantiate $m))" * instances}
        (core instance $i (instantiate $m))
        (func (export "run") (canon lift (core func $i "run"))))
      WAT
    run(wat.call(0), MILLION)
    expect_raises(Awsm::Runtime::GasExhausted) { run(wat.call(20), MILLION) }
  end

  it "counts what the host copies between components" do
    wat = ->(calls : Int32) do
      program(<<-WAT, {"take" => "(param i32 i32)"}, <<-BODY)
        (component $inner
          (core module $m
            (memory (export "memory") 17)
            (func (export "realloc") (param i32 i32 i32 i32) (result i32) (i32.const 0))
            (func (export "take") (param i32 i32)))
          (core instance $i (instantiate $m))
          (func (export "take") (param "text" string)
            (canon lift (core func $i "take") (memory (core memory $i "memory")) (realloc (core func $i "realloc")))))
        (instance $inner (instantiate $inner))
        (core module $memory (memory (export "memory") 16))
        (core instance $memory (instantiate $memory))
        (core func $take (canon lower (func $inner "take") (memory (core memory $memory "memory"))))
        WAT
        (func (export "run") #{"(call $take (i32.const 0) (i32.const 0x100000))" * calls})
        BODY
    end
    run(wat.call(1), Limits.new(max_instructions: 100_000_u64))
    expect_raises(Awsm::Runtime::GasExhausted) { run(wat.call(10), Limits.new(max_instructions: 100_000_u64)) }
  end

  it "bounds the handles of a store" do
    wat = program("(core func $new (canon waitable-set.new)) (core func $drop (canon waitable-set.drop))", {"new" => "(result i32)", "drop" => "(param i32)"}, <<-WAT)
      (func (export "run") (local $i i32)
        (loop (call $drop (call $new)) (br_if 0 (i32.lt_u (local.tee $i (i32.add (local.get $i) (i32.const 1))) (i32.const 1000))))
        #{"(drop (call $new))" * 20})
      WAT
    run(wat, &.max_handles=(21)) # The call itself has one.
    expect_raises(Awsm::Error::Trap, "no room for more than 20 handles") { run(wat, &.max_handles=(20)) }
  end

  it "bounds the threads of a store" do
    wat = <<-WAT
      (component
        (core module $table (table (export "table") 1 funcref))
        (core instance $table (instantiate $table))
        (core type $start (func (param i32)))
        (core func $new (canon thread.new-indirect $start (core table $table "table")))
        (core func $later (canon thread.resume-later))
        (core func $suspend (canon thread.suspend))
        (core func $yield (canon thread.yield))
        (core module $m
          (import "" "new" (func $new (param i32 i32) (result i32)))
          (import "" "later" (func $later (param i32)))
          (import "" "suspend" (func $suspend (result i32)))
          (import "" "yield" (func $yield (result i32)))
          (import "" "table" (table 1 funcref))
          (func $thread (param i32) (drop (call $suspend)))
          (elem (i32.const 0) $thread)
          (func (export "run") (local $i i32)
            (loop
              (call $later (call $new (i32.const 0) (i32.const 0)))
              (drop (call $yield))
              (br_if 0 (i32.lt_u (local.tee $i (i32.add (local.get $i) (i32.const 1))) (i32.const 20))))))
        (core instance $i (instantiate $m (with "" (instance
          (export "new" (func $new)) (export "later" (func $later)) (export "suspend" (func $suspend))
          (export "yield" (func $yield)) (export "table" (table $table "table"))))))
        (func (export "run") async (canon lift (core func $i "run"))))
      WAT
    run(wat) { |store| store.max_threads = 21 }
    expect_raises(Awsm::Error::Trap, "no room for more than 20 threads") { run(wat, &.max_threads=(20)) }
  end

  it "bounds the instances that a small component creates" do
    nested = "(component $c)"
    40.times { nested = "(component $c #{nested} (instance (instantiate $c)) (instance (instantiate $c)))" }
    expect_raises(Awsm::Error::Trap, "no room for more than 10000 instances") do
      run("(component #{nested} (instance (instantiate $c)))")
    end
  end

  it "keeps the start of long debug messages, any number of times" do
    wat = program(<<-WAT, {"new" => "(param i32 i32) (result i32)", "drop" => "(param i32)", "message" => "(param i32 i32)", "size" => "(result i32)"}, <<-BODY)
      (core module $memory
        (memory (export "memory") 1040)
        (func (export "realloc") (param i32 i32 i32 i32) (result i32) (i32.const 1024))
        (func (export "size") (result i32) (i32.load offset=4 (i32.const 0))))
      (core instance $memory (instantiate $memory))
      (alias core export $memory "size" (core func $size))
      (core func $new (canon error-context.new (memory (core memory $memory "memory"))))
      (core func $drop (canon error-context.drop))
      (core func $message (canon error-context.debug-message (memory (core memory $memory "memory")) (realloc (core func $memory "realloc"))))
      WAT
      (func (export "run") (local $error i32)
        #{"(call $drop (call $new (i32.const 0) (i32.const 0x4000000)))" * 5}
        (local.set $error (call $new (i32.const 0) (i32.const 0x4000000)))
        (call $message (local.get $error) (i32.const 0))
        (if (i32.ne (call $size) (i32.const 1024)) (then (unreachable))))
      BODY
    run(wat)
  end

  it "limits the work of compiling core modules" do
    body = "(func (export \"run\") #{"i32.const 1 drop " * 20_000})"
    run(program("", {} of String => String, body)).should be_nil
    expect_raises(Awsm::Error::WorkLimitExceeded) do
      run(program("", {} of String => String, body), Limits.new(max_compile_work: 30_000_u64))
    end
    # Validating them fits in this, but not compiling as well.
    expect_raises(Awsm::Error::WorkLimitExceeded) do
      run(program("", {} of String => String, body), Limits.new(max_compile_work: 60_000_u64))
    end
  end

  it "stops compiling core modules when the store is interrupted" do
    component = Awsm::Component.load(Awsm::Component::Text::Parser.parse(
      program("", {} of String => String, "(func (export \"run\") #{"i32.const 1 drop " * 20_000})")))
    result = Channel(Exception?).new(1)
    Fiber::ExecutionContext::Concurrent.new("compile").spawn do
      store = Awsm::Component::Store.new
      spawn { store.core.interrupt }
      Awsm::Component::Linker.new.instantiate(store, component)
      result.send(nil)
    rescue ex
      result.send(ex)
    end
    result.receive.should be_a(Awsm::Runtime::Interrupted)
    Awsm::Component::Linker.new.instantiate(Awsm::Component::Store.new, component).call("run").should be_nil
  end

  it "counts handles, threads and values for the memory budget" do
    # Each run needs a thread. This makes a thousand handles as well.
    handles = program("(core func $new (canon waitable-set.new))", {"new" => "(result i32)"}, <<-WAT)
      (func (export "run") (local $i i32)
        (loop (drop (call $new)) (br_if 0 (i32.lt_u (local.tee $i (i32.add (local.get $i) (i32.const 1))) (i32.const 1000)))))
      WAT
    # Passes a text of 1 MiB to the host.
    values = <<-WAT
      (component
        (import "take" (func $take (param "text" string)))
        (core module $memory (memory (export "memory") 16))
        (core instance $memory (instantiate $memory))
        (core func $take (canon lower (func $take) (memory (core memory $memory "memory"))))
        (core module $m
          (import "" "take" (func $take (param i32 i32)))
          (func (export "run") (call $take (i32.const 0) (i32.const 0x100000))))
        (core instance $i (instantiate $m (with "" (instance (export "take" (func $take))))))
        (func (export "run") (canon lift (core func $i "run"))))
      WAT
    linker = Awsm::Component::Linker.new
    linker.func("take") { |_| nil }
    try = ->(wat : String, budget : Awsm::Runtime::MemoryBudget) do
      store = Awsm::Component::Store.new(memory_budget: budget)
      linker.instantiate(store, Awsm::Component.load(Awsm::Component::Text::Parser.parse(wat))).call("run")
      store.close
    end
    {handles => {200_000, "no room for more handles"}, values => {1_800_000, "no room for the values of a call"}}.each do |wat, (small, message)|
      expect_raises(Awsm::Error::Trap, message) { try.call(wat, Awsm::Runtime::MemoryBudget.new(small.to_u64)) }
      budget = Awsm::Runtime::MemoryBudget.new(16_u64 << 20)
      # It is not used up by those that ended.
      50.times { try.call(wat, budget) }
    end
    expect_raises(Awsm::Error::Trap, "no room for more threads") { try.call(handles, Awsm::Runtime::MemoryBudget.new(1000_u64)) }
  end

  it "takes no longer for values of types with many cases" do
    labels = Array.new(40_000) { |i| %["a#{i}"] }.join(' ')
    started = Time.instant
    run(<<-WAT)
      (component
        (type $label (enum #{labels}))
        (component $inner
          (alias outer 1 $label (type $label'))
          (import "label" (type $label (eq $label')))
          (core module $m
            (memory (export "memory") 8)
            (func (export "realloc") (param i32 i32 i32 i32) (result i32) (i32.const 0))
            (func (export "take") (param i32 i32) (if (i32.ne (local.get 1) (i32.const 200000)) (then unreachable))))
          (core instance $m (instantiate $m))
          (func (export "take") (param "labels" (list $label))
            (canon lift (core func $m "take") (memory (core memory $m "memory")) (realloc (core func $m "realloc")))))
        (instance $inner (instantiate $inner (with "label" (type $label))))
        (core module $memory (memory (export "memory") 8))
        (core instance $memory (instantiate $memory))
        (core func $take (canon lower (func $inner "take") (memory (core memory $memory "memory"))))
        (core module $m
          (import "" "memory" (memory 8))
          (import "" "take" (func $take (param i32 i32)))
          (func (export "run") (local $i i32)
            (loop
              (i32.store16 (local.get $i) (i32.const 39999))
              (br_if 0 (i32.lt_u (local.tee $i (i32.add (local.get $i) (i32.const 2))) (i32.const 400000))))
            (call $take (i32.const 0) (i32.const 200000))))
        (core instance $i (instantiate $m (with "" (instance (export "memory" (memory $memory "memory")) (export "take" (func $take))))))
        (func (export "run") (canon lift (core func $i "run"))))
      WAT
    # Neither time nor memory grows with the cases for each value.
    (Time.instant - started).should be < 10.seconds
  end
end
