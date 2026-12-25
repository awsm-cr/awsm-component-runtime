require "../../spec_helper"

private alias Types = Awsm::Component::Types
private alias StreamReader = Awsm::Component::StreamReader

# Runs the block on several threads, *fibers* times, and collects what went wrong.
private def on_threads(threads : Int32, fibers : Int32, &block : Int32 ->) : Array(String)
  problems = Channel(String?).new
  context = Fiber::ExecutionContext::Parallel.new("stress", threads)
  fibers.times do |id|
    context.spawn do
      block.call(id)
      problems.send(nil)
    rescue ex
      problems.send("#{ex.class}: #{ex.message}")
    end
  end
  Array.new(fibers) { problems.receive }.compact
end

# Uses a guest in ways that involve fibers of the store and of the host. The
# guest has one buffer for all streams, so `count` must not overlap with others.
private def exercise(guest : Guest, random : Random, overlapping : Bool) : Nil
  closed = Channel(Nil).new(1)
  case random.rand(overlapping ? 5 : 6)
  when 0 then guest.call("file-size", "x" * 9).should eq 9_u32
  when 1 then guest.call("slow-sum", 2_u32).should be_a UInt32
  when 2
    writer, reader = guest.store.stream(Types::U8)
    spawn { writer.write(Bytes.new(3000, 1_u8)); writer.close; closed.send(nil) }
    guest.call("sum", reader).should eq 3000_u32
    closed.receive
  when 5
    bytes = guest.call("count", 200_u32).as(StreamReader)
    io = IO::Memory.new
    while chunk = bytes.read_bytes(random.rand(1..90))
      io.write(chunk)
    end
    bytes.close
    io.to_slice.should eq Bytes.new(200, &.to_u8)
  when 3
    source, target = guest.store.future(Types::U32)
    spawn { source.write(42_u32); source.close; closed.send(nil) }
    guest.call("await", target).should eq 42_u32
    closed.receive
  else Fiber.yield
  end
end

describe "components on several threads" do
  it "run in stores of their own" do
    on_threads(6, 12) do |id|
      random = Random.new(id)
      50.times do
        guest = Guest.new
        10.times { exercise(guest, random, overlapping: false) }
        guest.store.close
      end
    end.should be_empty
  end

  it "serve calls to one store" do
    50.times do
      guest = Guest.new
      guest.instance
      on_threads(6, 12) do |id|
        random = Random.new(id)
        40.times { exercise(guest, random, overlapping: true) }
      end.should be_empty
      guest.store.host_operations.should eq 0
      guest.store.close
    end
  end
end
