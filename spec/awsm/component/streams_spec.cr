require "../../spec_helper"

private alias Types = Awsm::Component::Types
private alias StreamReader = Awsm::Component::StreamReader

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
end
