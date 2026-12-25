require "../../spec_helper"

private alias Types = Awsm::Component::Types
private alias StreamReader = Awsm::Component::StreamReader

private class Origin < Awsm::Component::StreamOrigin
end

describe "streams and futures" do
  it "pass data from the host to a guest" do
    guest = Guest.new
    writer, reader = guest.store.stream(Types::U8)
    spawn do
      writer.write(Bytes.new(3000, 1_u8)).should be_true
      writer.copy_from(IO::Memory.new(Bytes[5, 6])).should be_true
      writer.close
    end
    guest.call("sum", reader).should eq 3011_u32
  end

  it "pass data from a guest to the host" do
    guest = Guest.new
    guest.call("count", 5_u32).as(StreamReader).read_bytes.should eq Bytes[0, 1, 2, 3, 4]
    reader = guest.call("count", 5_u32).as(StreamReader)
    reader.read(2).should eq [0_u8, 1_u8]
    io = IO::Memory.new
    reader.copy_to(io).should eq 3
    io.to_slice.should eq Bytes[2, 3, 4]
    reader.read.should be_nil
    reader.close
  end

  it "deliver a value once" do
    guest = Guest.new
    writer, reader = guest.store.future(Types::U32)
    spawn { writer.write(42_u32).should be_true; writer.close }
    guest.call("await", reader).should eq 42_u32
    expect_raises(Awsm::Component::ValueError, "already closed or passed on") { reader.read }
  end

  it "connect two parts of the host" do
    store = Awsm::Component::Store.new
    writer, reader = store.stream(Types::STRING)
    writer.element.should eq Types::STRING
    spawn { writer.write(["a", "b"] of Awsm::Component::Value); writer.close }
    reader.read.should eq ["a", "b"]
    reader.read.should be_nil
    reader.close

    source, target = store.future
    spawn { source.write }
    target.read.should eq Awsm::Component::V.tuple
  end

  it "tell the writer that the reader is gone" do
    store = Awsm::Component::Store.new
    writer, reader = store.stream(Types::U8)
    reader.close
    writer.write(Bytes[1]).should be_false
    expect_raises(Awsm::Component::ValueError) { store.stream(Types::U32)[0].write(Bytes[1]) }
  end

  it "let the writer wait for demand" do
    store = Awsm::Component::Store.new
    writer, reader = store.stream(Types::U8)
    produced = 0
    done = Channel(Nil).new
    spawn do
      while writer.wait_for_reader
        produced += 1
        writer.write(Bytes[produced]).should be_true
      end
      done.send(nil)
    end
    3.times { Fiber.yield }
    produced.should eq 0
    reader.read_bytes(1).should eq Bytes[1]
    reader.read_bytes(1).should eq Bytes[2]
    reader.close
    done.receive
    produced.should eq 2
  end

  it "tell the host at once that the reader went away" do
    store = Awsm::Component::Store.new
    writer, reader = store.stream(Types::U8)
    gone = 0
    writer.on_reader_gone { gone += 1 }
    written = Channel(Bool).new
    spawn { written.send(writer.write(Bytes[1])) }
    reader.read_bytes.should eq Bytes[1]
    written.receive.should be_true
    spawn { written.send(writer.wait_for_reader) }
    Fiber.yield
    gone.should eq 0
    reader.close
    gone.should eq 1
    written.receive.should be_false
    writer.on_reader_gone { gone += 1 }
    gone.should eq 2
  end

  it "let the writer hand over only what the reader takes" do
    store = Awsm::Component::Store.new
    writer, reader = store.stream(Types::U8)
    written = Channel(Int32?).new
    spawn { 2.times { written.send(writer.write_some(Bytes[1, 2, 3])) } }
    reader.read_bytes(2).should eq Bytes[1, 2]
    written.receive.should eq 2
    reader.close
    written.receive.should be_nil
    expect_raises(Awsm::Component::ValueError) { store.stream(Types::U32)[0].write_some(Bytes[1]) }
  end

  it "end an operation in progress when their own end is closed" do
    store = Awsm::Component::Store.new
    writer, reader = store.stream(Types::U8)
    ended = Channel(Bytes?).new
    spawn { ended.send(reader.read_bytes) }
    writer.wait_for_reader.should be_true
    reader.close
    ended.receive.should be_nil
    writer.write(Bytes[1]).should be_false
  end

  it "tell the host which of its own streams came back" do
    store = Awsm::Component::Store.new
    writer, reader = store.stream(Types::U8)
    reader.origin.should be_nil
    writer.origin = origin = Origin.new
    reader.origin.should be origin
    writer.close
    reader.origin.should be_nil
  end
end
