require "../../spec_helper"

private class Counter
  property value = 0
end

describe Awsm::Component::Store do
  it "gives host functions access to host state" do
    guest = Guest.new
    counter = guest.store.attach(Counter.new)
    guest.linker.interface("test:host/api@1.0.0") do |api|
      api.func("[method]file.size") { |caller, _| (caller.data(Counter).value += 1).to_u32 }
    end
    guest.call("file-size", "x").should eq 1_u32
    guest.call("file-size", "x").should eq 2_u32
    counter.value.should eq 2
    guest.store.data?(String).should be_nil
    expect_raises(Awsm::Component::ValueError) { guest.store.data(String) }
  end

  it "is locked down by a trap" do
    guest = Guest.new
    expect_raises(Awsm::Error::Trap, "unreachable") { guest.instance.call("fail") }
    guest.store.locked_down?.should be_true
    expect_raises(Awsm::Component::LockedDown) { guest.call("file-size", "x") }
  end

  it "turns exceptions of host functions into traps" do
    guest = Guest.new
    guest.linker.interface("test:host/api@1.0.0", &.func("open") { |_, _| raise IO::Error.new("disk on fire") })
    error = expect_raises(Awsm::Component::HostError, "disk on fire") { guest.call("file-size", "x") }
    error.cause.should be_a IO::Error
    guest.store.locked_down?.should be_true
  end

  it "rejects host results of the wrong type" do
    guest = Guest.new
    guest.linker.interface("test:host/api@1.0.0", &.func("[method]file.size") { |_, _| "many" })
    expect_raises(Awsm::Component::ValueError, "expected a value of type u32") { guest.call("file-size", "x") }
  end

  it "runs concurrent host functions at the same time" do
    guest = Guest.new
    started = Channel(Nil).new(2)
    release = Channel(Nil).new
    guest.slow = ->(n : UInt32) { started.send(nil); release.receive; n * 10 }
    spawn { 2.times { started.receive }; 2.times { release.send(nil) } }
    guest.call("slow-sum", 1_u32).should eq 30_u32
  end

  it "runs concurrent host functions that need not wait on the guest's stack" do
    guest = Guest.new
    fibers = [] of String?
    check = ->(_caller : Awsm::Component::Caller, args : Array(Awsm::Component::Value)) { args[0] == 1_u32 }
    guest.linker.interface("test:host/api@1.0.0") do |api|
      api.concurrent_func("slow", immediate: check) do |_, args|
        fibers << Fiber.current.name
        args[0].as(UInt32) * 10
      end
    end
    guest.call("slow-sum", 1_u32).should eq 30_u32
    fibers.count("awsm host slow").should eq 1
    fibers.size.should eq 2
  end

  it "serves calls from several fibers" do
    guest = Guest.new
    guest.slow = ->(n : UInt32) { sleep(n.milliseconds); n }
    results = Channel(Awsm::Component::Value?).new
    guest.instance
    5.times { |i| spawn { results.send(guest.call("file-size", "x" * i)) } }
    Array.new(5) { results.receive.as(UInt32) }.sort.should eq [0, 1, 2, 3, 4]
  end

  it "ends blocked tasks when closed" do
    guest = Guest.new
    guest.slow = ->(_n : UInt32) { sleep(10.seconds); 0_u32 }
    guest.instance
    done = Channel(Exception?).new
    spawn do
      guest.call("slow-sum", 1_u32)
      done.send(nil)
    rescue ex
      done.send(ex)
    end
    sleep(20.milliseconds)
    guest.store.close
    done.receive.should be_a Awsm::Component::LockedDown
  end

  it "returns from a synchronous call before other threads run" do
    component = Awsm::Component.load(Awsm::Component::Text::Parser.parse(<<-WAT))
      (component
        (core module $Table (table (export "t") 1 funcref))
        (core instance $table (instantiate $Table))
        (core module $Core
          (import "" "new" (func $new (param i32 i32) (result i32)))
          (import "" "resume-later" (func $resume-later (param i32)))
          (import "" "t" (table $t 1 funcref))
          (func $thread (param i32) unreachable)
          (elem (table $t) (i32.const 0) func $thread)
          (func (export "run") (result i32)
            (call $resume-later (call $new (i32.const 0) (i32.const 0)))
            (i32.const 42)))
        (core type $start (func (param i32)))
        (core func $new (canon thread.new-indirect $start (core table $table "t")))
        (core func $resume-later (canon thread.resume-later))
        (core instance $core (instantiate $Core (with "" (instance
          (export "new" (func $new))
          (export "resume-later" (func $resume-later))
          (export "t" (table $table "t"))))))
        (func (export "run") (result u32) (canon lift (core func $core "run"))))
      WAT
    store = Awsm::Component::Store.new
    Awsm::Component::Linker.new.instantiate(store, component).call("run").should eq 42_u32
  end

  it "bounds what the values of one call take in host memory" do
    # Passes a list of as many strings as asked, which are all the same megabyte.
    component = Awsm::Component.load(Awsm::Component::Text::Parser.parse(<<-WAT))
      (component
        (import "keep" (func $keep (param "names" (list string))))
        (core module $memory (memory (export "memory") 32))
        (core instance $memory (instantiate $memory))
        (core func $keep (canon lower (func $keep) (memory (core memory $memory "memory"))))
        (core module $program
          (import "" "memory" (memory 32))
          (import "" "keep" (func $keep (param i32 i32)))
          (func (export "run") (param $count i32)
            (local $i i32)
            loop
              (i32.store (i32.shl (local.get $i) (i32.const 3)) (i32.const 0x100000))
              (i32.store offset=4 (i32.shl (local.get $i) (i32.const 3)) (i32.const 0x100000))
              (br_if 0 (i32.lt_u (local.tee $i (i32.add (local.get $i) (i32.const 1))) (local.get $count)))
            end
            (call $keep (i32.const 0) (local.get $count))))
        (core instance $program (instantiate $program (with "" (instance
          (export "memory" (memory $memory "memory")) (export "keep" (func $keep))))))
        (func (export "run") (param "count" u32) (canon lift (core func $program "run"))))
      WAT
    sizes = [] of Int32
    linker = Awsm::Component::Linker.new.func("keep") { |_, args| sizes << args[0].as(Awsm::Component::Values::List).size; nil }
    linker.instantiate(Awsm::Component::Store.new, component).call("run", 100_u32)
    expect_raises(Awsm::Error::Trap, "take more than 268435456 bytes") do
      linker.instantiate(Awsm::Component::Store.new, component).call("run", 100_000_u32)
    end
    store = Awsm::Component::Store.new
    store.max_call_size = 5_u64 << 20
    instance = linker.instantiate(store, component)
    2.times { instance.call("run", 4_u32) }
    expect_raises(Awsm::Error::Trap, "take more than") { instance.call("run", 5_u32) }
    sizes.should eq [100, 4, 4]
  end
end
