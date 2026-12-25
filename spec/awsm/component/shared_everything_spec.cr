require "../../spec_helper"

private alias Component = Awsm::Component
private alias Limits = Awsm::Runtime::ExecutionLimits

# A guest whose threads count in shared memory. `$spawn` comes with and without
# `shared`, as `$parallel` and `$cooperative`.
private COUNTING = <<-WAT
  (component
    (core type $start (shared (func (param i32))))
    (core module $libc
      (memory (export "memory") 1 1 shared)
      (table (export "table") shared 8 (ref null (shared func))))
    (core instance $libc (instantiate $libc))
    (core func $parallel-ref (canon thread.spawn-ref shared $start))
    (core func $parallel-indirect (canon thread.spawn-indirect shared $start (core table $libc "table")))
    (core func $cooperative-ref (canon thread.spawn-ref $start))
    (core func $cooperative-indirect (canon thread.spawn-indirect $start (core table $libc "table")))
    (core func $parallelism (canon thread.available-parallelism))
    (core func $yield (canon thread.yield))
    (core module $m
      (type $start (shared (func (param i32))))
      (type $ref (func (param (ref null $start) i32) (result i32)))
      (type $indirect (func (param i32 i32) (result i32)))
      (type $shared-ref (shared (func (param (ref null $start) i32) (result i32))))
      (type $shared-indirect (shared (func (param i32 i32) (result i32))))
      (import "libc" "memory" (memory 1 1 shared))
      (import "libc" "table" (table $table shared 8 (ref null (shared func))))
      (import "" "parallel-ref" (func $parallel-ref (type $shared-ref)))
      (import "" "parallel-indirect" (func $parallel-indirect (type $shared-indirect)))
      (import "" "cooperative-ref" (func $cooperative-ref (type $ref)))
      (import "" "cooperative-indirect" (func $cooperative-indirect (type $indirect)))
      (import "" "parallelism" (func $parallelism (result i32)))
      (import "" "yield" (func $yield (result i32)))

      ;; Address 0 counts, 4 is the number of threads that are done.
      (func $count (type $start) (local $i i32)
        (loop $again
          (drop (i32.atomic.rmw.add (i32.const 0) (i32.const 1)))
          (br_if $again (i32.lt_u (local.tee $i (i32.add (local.get $i) (i32.const 1))) (local.get 0))))
        (drop (i32.atomic.rmw.add (i32.const 4) (i32.const 1)))
        (drop (memory.atomic.notify (i32.const 4) (i32.const -1))))
      ;; Starts threads itself, one less each time.
      (func $breed (type $start)
        (if (local.get 0)
          (then (drop (call $parallel-indirect (i32.const 1) (i32.sub (local.get 0) (i32.const 1))))))
        (call $count (i32.const 100)))
      (func $trap (type $start) unreachable)
      (func $forever (type $start)
        (drop (i32.atomic.rmw.add (i32.const 4) (i32.const 1)))
        (drop (memory.atomic.notify (i32.const 4) (i32.const -1)))
        (loop $again (br $again)))
      (func $other (type $other))
      (type $other (shared (func (param i64))))
      (elem (table $table) (i32.const 0) (ref null (shared func))
        (ref.func $count) (ref.func $breed) (ref.func $trap) (ref.func $forever) (ref.func $other))

      ;; Waits until that many threads are done.
      (func $join (param i32) (local $done i32)
        (loop $again
          (local.set $done (i32.atomic.load (i32.const 4)))
          (if (i32.lt_u (local.get $done) (local.get 0))
            (then
              (drop (memory.atomic.wait32 (i32.const 4) (local.get $done) (i64.const -1)))
              (br $again)))))
      (func (export "refs") (param $threads i32) (param $rounds i32) (result i32) (local $i i32)
        (loop $again
          (drop (call $parallel-ref (ref.func $count) (local.get $rounds)))
          (br_if $again (i32.lt_u (local.tee $i (i32.add (local.get $i) (i32.const 1))) (local.get $threads))))
        (call $join (local.get $threads))
        (i32.atomic.load (i32.const 0)))
      (func (export "breed") (param $threads i32) (result i32)
        (drop (call $parallel-indirect (i32.const 1) (i32.sub (local.get $threads) (i32.const 1))))
        (call $join (local.get $threads))
        (i32.atomic.load (i32.const 0)))
      ;; Starts the function at an index of the table, and may wait for it.
      (func (export "start") (param $function i32) (param $done i32) (result i32)
        (call $parallel-indirect (local.get $function) (i32.const 1))
        (call $join (local.get $done)))
      (func (export "start-cooperative") (param $function i32) (result i32)
        (call $cooperative-indirect (local.get $function) (i32.const 1)))
      (func (export "null") (result i32) (call $parallel-ref (ref.null $start) (i32.const 0)))
      ;; What the count is before and after the other thread got its turn.
      (func (export "cooperate") (result i32) (local $before i32)
        (drop (call $cooperative-ref (ref.func $count) (i32.const 5)))
        (drop (call $cooperative-indirect (i32.const 0) (i32.const 6)))
        (local.set $before (i32.atomic.load (i32.const 0)))
        (loop $again
          (drop (call $yield))
          (br_if $again (i32.ne (i32.atomic.load (i32.const 4)) (i32.const 2))))
        (i32.add (i32.mul (local.get $before) (i32.const 100)) (i32.atomic.load (i32.const 0))))
      (func (export "count") (result i32) (i32.atomic.load (i32.const 0)))
      (func (export "parallelism") (result i32) (call $parallelism)))
    (core instance $i (instantiate $m (with "libc" (instance $libc)) (with "" (instance
      (export "parallel-ref" (func $parallel-ref))
      (export "parallel-indirect" (func $parallel-indirect))
      (export "cooperative-ref" (func $cooperative-ref))
      (export "cooperative-indirect" (func $cooperative-indirect))
      (export "parallelism" (func $parallelism))
      (export "yield" (func $yield))))))
    (func (export "refs") (param "threads" u32) (param "rounds" u32) (result u32) (canon lift (core func $i "refs")))
    (func (export "breed") (param "threads" u32) (result u32) (canon lift (core func $i "breed")))
    (func (export "start") (param "function" u32) (param "done" u32) (result u32) (canon lift (core func $i "start")))
    (func (export "start-cooperative") (param "function" u32) (result u32) (canon lift (core func $i "start-cooperative")))
    (func (export "null") (result u32) (canon lift (core func $i "null")))
    (func (export "cooperate") async (result u32) (canon lift (core func $i "cooperate")))
    (func (export "count") (result u32) (canon lift (core func $i "count")))
    (func (export "parallelism") (result u32) (canon lift (core func $i "parallelism"))))
  WAT

private GUEST = Component.load(Component::Text::Parser.parse(COUNTING, "counting.wat"), shared_everything: true)

private def parallel(threads : Int32 = 4) : Fiber::ExecutionContext
  Fiber::ExecutionContext::Parallel.new("guest", threads)
end

private def guest(limits = Limits.default, context : Fiber::ExecutionContext? = parallel, & : Component::Instance, Component::Store ->) : Nil
  store = Component::Store.new(limits, thread_context: context)
  begin
    yield Component::Linker.new.instantiate(store, GUEST), store
  ensure
    store.close
  end
end

describe "threads of components with the shared-everything-threads proposal" do
  {"on several threads of the operating system": true, "where they are started": false}.each do |where, several|
    describe where do
      context = several ? parallel : nil

      it "run shared functions and share memory" do
        guest(context: context) { |guest| guest.call("refs", 8_u32, 5000_u32).should eq 40_000_u32 }
      end

      it "start others" do
        guest(context: context) { |guest| guest.call("breed", 20_u32).should eq 2000_u32 }
      end

      it "end the store with a trap that the caller sees" do
        guest(context: context) do |guest, store|
          expect_raises(Awsm::Error::Trap, "unreachable") { guest.call("start", 2_u32, 1_u32) }
          store.locked_down?.should be_true
          expect_raises(Component::LockedDown) { guest.call("count") }
        end
      end

      it "end the store with a trap that nobody waits for" do
        guest(context: context) do |guest, store|
          expect_raises(Awsm::Error::Trap) do
            # This may or may not return before the other thread traps.
            guest.call("start", 2_u32, 0_u32)
            loop { guest.call("count"); Fiber.yield }
          end
          store.close
          store.locked_down?.should be_true
        end
      end

      it "end when the store is closed" do
        guest(context: context) do |guest, store|
          guest.call("start", 3_u32, 1_u32)
          store.close
          expect_raises(Component::LockedDown) { guest.call("count") }
        end
      end

      it "end when the core store is interrupted" do
        guest(context: context) do |guest, store|
          guest.call("start", 3_u32, 1_u32)
          spawn { store.core.interrupt }
          expect_raises(Awsm::Runtime::Interrupted) { guest.call("start", 3_u32, 9_u32) }
        end
      end

      it "use up the instructions of the call that started them" do
        guest(Limits.new(max_instructions: 1_000_000_u64), context) do |guest|
          expect_raises(Awsm::Runtime::GasExhausted) { guest.call("start", 3_u32, 2_u32) }
        end
      end
    end
  end

  it "are limited in number, together with those that take turns" do
    guest do |guest, store|
      store.max_threads = 4
      store.max_threads.should eq 4
      # One is the call itself.
      3.times { |i| guest.call("start", 3_u32, i.to_u32 + 1) }
      expect_raises(Awsm::Error::Trap, "no room for more than 4 threads") { guest.call("start", 3_u32, 4_u32) }
    end
  end

  it "count for a memory budget until they end" do
    budget = Awsm::Runtime::MemoryBudget.new(1_u64 << 20)
    context = parallel
    3.times do
      store = Component::Store.new(memory_budget: budget, thread_context: context)
      guest = Component::Linker.new.instantiate(store, GUEST)
      expect_raises(Awsm::Error::Trap, "no room for more threads") do
        20.times { |i| guest.call("start", 3_u32, i.to_u32 + 1) }
      end
      store.close
    end
    # Many more than fit at a time.
    store = Component::Store.new(memory_budget: budget, thread_context: context)
    guest = Component::Linker.new.instantiate(store, GUEST)
    50.times { |i| guest.call("start", 0_u32, i.to_u32 + 1) }
    store.close
  end

  it "take turns without `shared`" do
    guest(&.call("cooperate").should(eq(11_u32)))
  end

  it "have numbers" do
    guest do |guest|
      numbers = Array.new(3) { |i| guest.call("start", 0_u32, i.to_u32 + 1).as(UInt32) }
      numbers.uniq.size.should eq 3
      numbers.all? { |number| number > 0 && number < 1_u32 << 31 }.should be_true
    end
  end

  it "need a function of the right type" do
    { {4, "start function does not match expected type"}, {7, "thread start function is null"}, {8, "thread start function index out of bounds"} }.each do |index, message|
      {"start-cooperative" => [index.to_u32] of Component::Value, "start" => [index.to_u32, 0_u32] of Component::Value}.each do |name, args|
        guest do |guest|
          expect_raises(Awsm::Error::Trap, message) { guest.call(name, args) }
        end
      end
    end
    guest { |guest| expect_raises(Awsm::Error::Trap, "thread start function is null") { guest.call("null") } }
  end

  it "know how many can run at once" do
    guest(context: parallel(3), &.call("parallelism").should(eq(3_u32)))
    guest(context: nil, &.call("parallelism").should(eq(1_u32)))
  end

  it "need the proposal to be allowed" do
    component = Component::Text::Parser.parse(COUNTING, "counting.wat")
    expect_raises(Awsm::Error::ValidationError, "require the shared-everything-threads proposal") { Component.load(component) }
    bytes = Component::Binary::Encoder.encode(component)
    expect_raises(Awsm::Error::ValidationError, "require the shared-everything-threads proposal") { Component.load(bytes) }
    Component.load(bytes, shared_everything: true).type.exports.size.should eq 8
  end

  it "is not allowed by the component that a core module comes from" do
    exporter = Component.load(Component::Text::Parser.parse(<<-WAT, "exporter.wat"), shared_everything: true)
      (component (core module $m (global (shared i32) (i32.const 0))) (export "m" (core module $m)))
      WAT
    text = %[(component (import "m" (core module $m)) (core instance (instantiate $m)))]
    importer = Component::Text::Parser.parse(text, "importer.wat")
    store = Component::Store.new
    linker = Component::Linker.new
    linker.instance(linker.instantiate(store, exporter))
    linker.instantiate(store, Component.load(importer, shared_everything: true))
    expect_raises(Component::LinkError, "require the shared-everything-threads proposal") { linker.instantiate(store, Component.load(importer)) }
  end
end
