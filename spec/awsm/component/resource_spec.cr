require "../../spec_helper"

private alias ValueError = Awsm::Component::ValueError

describe Awsm::Component::HostResource do
  it "runs the drop callback when the guest drops the resource" do
    guest = Guest.new
    guest.call("file-size", "four").should eq 4_u32
    guest.files.map(&.closed).should eq [true]
  end

  it "hands ownership to the host" do
    guest = Guest.new
    file = guest.call("open", "a").as(Awsm::Component::Resource)
    guest.file_type.get(file).should be guest.files[0]
    guest.call("size-of", file.borrow).should eq 1_u32
    guest.files[0].closed.should be_false
    guest.store.drop(file)
    guest.files[0].closed.should be_true
    expect_raises(ValueError, "already consumed") { guest.store.drop(file) }
  end

  it "can take the object out of an owned handle" do
    guest = Guest.new
    file = guest.call("open", "a")
    guest.file_type.take(file).should be guest.files[0]
    guest.files[0].closed.should be_false
    expect_raises(ValueError, "already consumed") { guest.file_type.get(file) }
    expect_raises(ValueError, "expected an owned handle") { guest.file_type.take(guest.file_type.borrow(guest.files[0])) }
  end

  it "rejects handles to other resources" do
    other = Awsm::Component::HostResource(String).new("other")
    guest = Guest.new
    expect_raises(ValueError) { guest.call("size-of", other.borrow("x")) }
    expect_raises(ValueError) { guest.file_type.get(other.own("x")) }
    expect_raises(ValueError) { guest.file_type.get(1) }
  end

  it "invalidates borrowed handles when the call ends" do
    guest = Guest.new
    kept = nil.as(Awsm::Component::Resource?)
    guest.linker.interface("test:host/api@1.0.0") do |api|
      api.func("[method]file.size") do |_, args|
        kept = args[0].as(Awsm::Component::Resource)
        0_u32
      end
    end
    guest.call("file-size", "four")
    expect_raises(ValueError, "already consumed") { guest.file_type.get(kept) }
  end
end
