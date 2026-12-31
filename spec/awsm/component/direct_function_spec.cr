require "../../spec_helper"

private DIRECT = Awsm::Component.load({{ read_file("#{__DIR__}/../../components/direct.wasm") }}.to_slice)

private class DirectGuest
  getter store : Awsm::Component::Store
  property host : UInt32 -> UInt32 = ->(n : UInt32) { n + 1 }
  getter instance : Awsm::Component::Instance

  def initialize(limits = Awsm::Runtime::ExecutionLimits.default, component = DIRECT)
    @store = Awsm::Component::Store.new(limits)
    linker = Awsm::Component::Linker.new
    linker.func("host") { |_, args| @host.call(args[0].as(UInt32)) }
    @instance = linker.instantiate(@store, component)
  end

  def direct(name)
    @instance.direct(name)
  end

  def join(a : String, b : Bytes?) : String
    direct("join").call do |call|
      call.push(a)
      if b
        call.push(1_u32)
        call.push(b)
      else
        call.push_none(2)
      end
      call.load_string(call.run)
    end
  end
end

describe Awsm::Component::DirectFunction do
  it "passes numbers" do
    add = DirectGuest.new.direct("add")
    result = add.call do |call|
      call.push(-3)
      call.push(10_i64)
      call.push(0.5)
      call.run.unsafe_as(Float64)
    end
    result.should eq 7.5
  end

  it "passes strings, bytes and options, and gives the result back to the guest" do
    guest = DirectGuest.new
    guest.join("grüße ", "123".to_slice).should eq "grüße 123"
    guest.join("", nil).should eq ""
    guest.join("a", Bytes.empty).should eq "a"
    guest.instance.call("live").should eq 0
    guest.instance.call("join", "a", Awsm::Component::V.some("b".to_slice)).should eq "ab"
  end

  it "lets the caller write bytes in place" do
    guest = DirectGuest.new
    result = guest.direct("join").call do |call|
      call.push("n=")
      call.push(1_u32)
      call.push(3) { |bytes| bytes.fill('x'.ord.to_u8) }
      call.load_string(call.run)
    end
    result.should eq "n=xxx"
  end

  it "does not allocate memory, also with a limit for instructions" do
    [nil, 100_000_u64].each do |limit|
      guest = DirectGuest.new(Awsm::Runtime::ExecutionLimits.new(max_instructions: limit))
      join = guest.direct("join")
      body = Bytes.new(100)
      once = -> do
        join.call do |call|
          call.push("key")
          call.push(1_u32)
          call.push(body)
          call.run
        end
      end
      # While it is called, the function is compiled again, which does take memory.
      allocated = Array.new(20) do
        before = GC.stats.total_bytes
        1000.times { once.call }
        GC.stats.total_bytes - before
      end
      allocated.min.should be < 1000
    end
  end

  it "can be compiled before it is needed" do
    {nil, 1_000_000_u64}.each do |instructions|
      component = Awsm::Component.load({{ read_file("#{__DIR__}/../../components/direct.wasm") }}.to_slice)
      component.precompile(metered: !instructions.nil?)
      guest = DirectGuest.new(Awsm::Runtime::ExecutionLimits.new(max_instructions: instructions), component)
      guest.join("a", "b".to_slice).should eq DirectGuest.new.join("a", "b".to_slice)
    end
    # Components can be in components.
    outer = Awsm::Component::AST::Component.new([DIRECT.definition] of Awsm::Component::AST::Definition)
    Awsm::Component.load(outer).precompile
  end

  it "shares one stack among the calls that it takes" do
    guest = DirectGuest.new
    guest.join("a", "b".to_slice)
    stacks = Awsm::Runtime::ValueStack.count
    100.times { guest.join("a", "b".to_slice) }
    Awsm::Runtime::ValueStack.count.should eq stacks
  end

  it "checks the core values" do
    message = "expected 3 core values, got 1"
    expect_raises(Awsm::Component::ValueError, message) { DirectGuest.new.direct("add").call { |call| call.push(1); call.run } }
    expect_raises(Awsm::Component::ValueError, "expected an i64") { DirectGuest.new.direct("add").call { |call| call.push(1); call.push(1) } }
    expect_raises(Awsm::Component::ValueError, "expected only 0 core values") { DirectGuest.new.direct("live").call(&.push(1)) }
    expect_raises(Awsm::Component::ValueError, "already called") { DirectGuest.new.direct("live").call { |call| call.run; call.run } }
    expect_raises(Awsm::Component::ValueError, "UTF-8") { DirectGuest.new.direct("join").call(&.push("\xFF")) }
  end

  it "ends the store after a trap" do
    guest = DirectGuest.new
    trap = guest.direct("trap")
    live = guest.direct("live")
    expect_raises(Awsm::Error::Trap, "unreachable") { trap.call(&.run) }
    expect_raises(Awsm::Component::LockedDown) { live.call(&.run) }
    expect_raises(Awsm::Component::LockedDown) { guest.instance.call("live") }
  end

  it "ends the store when the guest allocates memory it does not have" do
    guest = DirectGuest.new
    guest.direct("break-realloc").call(&.run)
    expect_raises(Awsm::Error::Trap, "beyond end of memory") { guest.join("a", nil) }
  end

  it "limits instructions for each call" do
    guest = DirectGuest.new(Awsm::Runtime::ExecutionLimits.new(max_instructions: 100_000_u64))
    5000.times { guest.join("abc", nil) }
    expect_raises(Awsm::Runtime::GasExhausted) { guest.direct("spin").call(&.run) }
  end

  it "can be interrupted" do
    guest = DirectGuest.new
    spawn do
      sleep 20.milliseconds
      guest.store.core.interrupt
    end
    expect_raises(Awsm::Runtime::Interrupted) { guest.direct("spin").call(&.run) }
  end

  it "can be called by host functions that it calls" do
    guest = DirectGuest.new
    forward = guest.direct("forward")
    guest.host = ->(n : UInt32) do
      n == 0 ? 100_u32 : forward.call { |call| call.push(n - 1); call.run.to_u32 } + guest.instance.call("live").as(UInt32) + 1
    end
    forward.call { |call| call.push(5_u32); call.run }.should eq 105
    forward.call { |call| call.push(0_u32); call.run }.should eq 100
  end

  it "passes on what a host function raises" do
    guest = DirectGuest.new
    guest.host = ->(_n : UInt32) : UInt32 { raise "no" }
    error = expect_raises(Awsm::Component::HostError) { guest.direct("forward").call { |call| call.push(1_u32); call.run } }
    error.cause.try(&.message).should eq "no"
  end

  it "takes turns with other calls" do
    guest = DirectGuest.new
    guest.host = ->(n : UInt32) { Fiber.yield; n + 1 }
    results = Channel(UInt64 | Exception).new
    8.times do |fiber|
      spawn do
        sum = 0_u64
        100.times do |i|
          sum += if i.even?
                   guest.direct("forward").call { |call| call.push(i.to_u32); call.run }
                 else
                   guest.instance.call("forward", i.to_u32).as(UInt32)
                 end
          guest.join("fiber", "#{fiber}".to_slice).should eq "fiber#{fiber}"
        end
        results.send(sum)
      rescue ex
        results.send(ex)
      end
    end
    8.times do
      result = results.receive
      raise result if result.is_a?(Exception)
      result.should eq 5050
    end
  end

  it "is not available for functions that may have to wait" do
    guest = Guest.new
    exports = guest.instance.exports[Guest::TESTS].as(Awsm::Component::Instance).exports
    functions = exports.select { |_, item| item.is_a?(Awsm::Component::Function) }.keys
    functions.should_not be_empty
    functions.each do |name|
      expect_raises(Awsm::Component::ValueError, "cannot be called directly") { guest.instance.direct("#{Guest::TESTS}##{name}") }
    end
  end
end
