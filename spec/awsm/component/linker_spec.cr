require "../../spec_helper"

private alias Component = Awsm::Component
private alias Types = Awsm::Component::Types

describe Awsm::Component::Linker do
  it "matches semver-compatible versions of an interface" do
    Guest.new("test:host/api@1.2.0").call("file-size", "four").should eq 4_u32
    expect_raises(Component::LinkError, "test:host/api@1.0.0") { Guest.new("test:host/api@2.0.0").instance }
  end

  it "finds exported interfaces by semver-compatible names" do
    guest = Guest.new
    guest.instance.call("test:guest/tests@0.3.0#file-size", "four").should eq 4_u32
    guest.instance.func?("test:guest/tests@0.4.0#file-size").should be_nil
  end

  # WIT makes these of a `use` in a world.
  it "needs no definition for another name of an imported resource" do
    text = <<-WAT
      (component
        (import "a:b/c" (instance $c (export "file" (type (sub resource)))))
        (alias export $c "file" (type $file))
        (import "file" (type $used (eq $file)))
        (import "size" (func $size (param "self" (borrow $used)) (result u32)))
        (export "size" (func $size)))
      WAT
    component = Component.load(Component::Binary::Encoder.encode(Component::Text::Parser.parse(text)))
    file = Component::HostResource(String).new("file")
    linker = Component::Linker.new
    linker.interface("a:b/c", &.resource("file", file))
    linker.func("size") { |_, args| file.get(args[0]).size.to_u32 }
    instance = linker.instantiate(Component::Store.new, component)
    instance.call("size", file.borrow("four")).should eq 4_u32

    unknown = Component.load(Component::Binary::Encoder.encode(Component::Text::Parser.parse(%[(component (import "file" (type (sub resource))))])))
    expect_raises(Component::LinkError, "`file` is not defined") { linker.instantiate(Component::Store.new, unknown) }
  end

  it "reports missing and mismatched imports before running anything" do
    expect_raises(Component::LinkError, "`test:host/api@1.0.0` is not defined") do
      Component::Linker.new.instantiate(Component::Store.new, Guest::COMPONENT)
    end
    guest = Guest.new
    guest.linker.interface("test:host/api@1.0.0", &.value("open", 1_u8))
    expect_raises(Component::LinkError, "test:host/api@1.0.0#open") { guest.instance }
  end

  it "checks declared function types" do
    guest = Guest.new
    guest.linker.interface("test:host/api@1.0.0") do |api|
      api.func("open", Types::FuncType.build({"name" => Types::STRING}, result: Types::OwnType.new(guest.file_type))) do |_, args|
        guest.file_type.own(HostFile.new(args[0].as(String)))
      end
    end
    guest.call("file-size", "four").should eq 4_u32

    wrong = Guest.new
    wrong.linker.interface("test:host/api@1.0.0") do |api|
      api.func("open", Types::FuncType.build({"name" => Types::U32})) { |_, _| nil }
    end
    expect_raises(Component::LinkError, "has type func(name: u32)") { wrong.instance }
  end

  it "links functions that are imported directly" do
    component = Component.load(Component::Text::Parser.parse(<<-WAT))
      (component
        (import "double" (func $double (param "n" u32) (result u32)))
        (import "wait" (func $wait async (result u32)))
        (export "run" (func $double))
        (export "rest" (func $wait)))
      WAT
    linker = Component::Linker.new
      .func("double") { |_, args| args[0].as(UInt32) * 2 }
      .concurrent_func("wait") { |_, _| 7_u32 }
    instance = linker.instantiate(Component::Store.new, component)
    instance.call("run", 4_u32).should eq 8_u32
    instance.call("rest").should eq 7_u32
  end

  it "offers the exports of an instance to other components" do
    guest = Guest.new
    linker = Component::Linker.new.instance(guest.instance)
    linker.find(Guest::TESTS).as(Component::Instance).should be guest.instance.instance?(Guest::TESTS)
    linker.instance(guest.instance, "all").find("all").as(Component::Instance).should be guest.instance
    linker.find("other").should be_nil
  end
end

describe Awsm::Component::Instance do
  it "describes its exports" do
    guest = Guest.new
    guest.instance.exports.keys.should eq [Guest::TESTS, "fail"]
    guest.instance.resource?("#{Guest::TESTS}#file").should eq guest.file_type
    guest.instance.func("#{Guest::TESTS}#sum").type.to_s.should eq "async func(bytes: stream<u8>) -> u32"
  end

  it "rejects calls that cannot work" do
    instance = Guest.new.instance
    expect_raises(Awsm::Error::ExportNotFound) { instance.call("nothing") }
    expect_raises(Awsm::Error::NotAFunction) { instance.call(Guest::TESTS) }
    expect_raises(Awsm::Error::WrongNumberOfArguments) { instance.call("fail", 1) }
  end
end
