require "../../spec_helper"

private alias V = Awsm::Component::V

private def everything(**changes)
  fields = {
    "flag"    => true,
    "letter"  => 'ß',
    "small"   => -5_i8,
    "big"     => UInt64::MAX,
    "kind"    => V.enum("directory"),
    "access"  => V.flags(["write"]),
    "shape"   => V.variant("circle", 1.5),
    "bytes"   => Bytes[1, 2, 255],
    "names"   => V.list(["", "naïve", "日本"]),
    "maybe"   => V.some(V.tuple(7_u16, 0.25_f32)),
    "outcome" => V.error(3_u32),
  } of String => Awsm::Component::Value
  changes.each { |name, value| fields[name.to_s] = value }
  V.record(fields)
end

describe "component values" do
  it "cross the boundary unchanged in both directions" do
    guest = Guest.new
    guest.call("echo", everything).should eq everything
    other = everything(shape: V.variant("label", "x"), maybe: V.none, outcome: V.ok("yes"), access: V.flags(["read", "write"]), bytes: Bytes.empty)
    guest.call("echo", other).should eq other
    guest.call("echo", everything(shape: V.variant("none"))).should eq everything(shape: V.variant("none"))
  end

  it "accepts record fields in any order" do
    value = everything
    reversed = Awsm::Component::Values::Record.new(value.names.reverse, value.items.reverse)
    Guest.new.call("echo", reversed).as(Awsm::Component::Values::Record).names.should eq value.names
  end

  {
    "a wrong scalar"     => everything(small: 5),
    "an unknown case"    => everything(shape: V.variant("square")),
    "a missing payload"  => everything(shape: V.variant("circle")),
    "an unknown flag"    => everything(access: V.flags(["execute"])),
    "an unknown label"   => everything(kind: V.enum("socket")),
    "a wrong tuple size" => everything(maybe: V.some(V.tuple(7_u16))),
    "invalid UTF-8"      => everything(outcome: V.ok(String.new(Bytes[0xff]))),
    "a missing field"    => V.record({"flag" => true}),
  }.each do |description, value|
    it "rejects #{description}" do
      expect_raises(Awsm::Component::ValueError) { Guest.new.call("echo", value) }
    end
  end

  it "gives access to parts of a value" do
    record = V.record({"a" => 1_u8})
    record["a"].should eq 1_u8
    record["b"]?.should be_nil
    record.to_h.should eq({"a" => 1_u8})
    expect_raises(Awsm::Component::ValueError) { record["b"] }
    V.map({"k" => 1_u8})["k"]?.should eq 1_u8
    V.map({"k" => 1_u8})["x"]?.should be_nil
    V.list([1, 2])[1].should eq 2
    V.tuple(1, "x")[1].should eq "x"
    V.flags(["a"]).includes?("a").should be_true
    V.option(nil).none?.should be_true
    V.some(1).some?.should be_true
    V.ok.ok?.should be_true
    V.error(1).error?.should be_true
  end
end
