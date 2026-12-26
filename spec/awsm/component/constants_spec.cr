require "../../spec_helper"

private alias Component = Awsm::Component
private alias V = Awsm::Component::V

private def instantiate(text : String, linker = Component::Linker.new) : Component::Instance
  component = Component.load(Component::Binary::Encoder.encode(Component::Text::Parser.parse(text)))
  linker.instantiate(Component::Store.new, component)
end

private def value(instance : Component::Instance, name : String) : Component::Value
  instance.exports[name].as(Component::ValueItem).value
end

describe "Values of components" do
  it "are constants of any type" do
    instance = instantiate(<<-WAT)
      (component
        (type $kind (enum "file" "directory"))
        (export $kind' "kind" (type $kind))
        (type $entry (record (field "name" string) (field "size" u64)))
        (export $entry' "entry" (type $entry))
        (value $a u32 42)
        (value $b string "naïve")
        (value $c (list u8) (list 1 2 255))
        (value $d (tuple bool char f64) (tuple true "x" 1.5))
        (value $e (option s8) (some -5))
        (value $f (result u16 (error string)) (error "no"))
        (value $g $entry' (record "a" 7))
        (value $h $kind' (enum "directory"))
        (export "a" (value $a)) (export "b" (value $b)) (export "c" (value $c)) (export "d" (value $d))
        (export "e" (value $e)) (export "f" (value $f)) (export "g" (value $g)) (export "h" (value $h)))
      WAT
    {"a" => 42_u32, "b" => "naïve", "c" => Bytes[1, 2, 255], "d" => V.tuple(true, 'x', 1.5), "e" => V.some(-5_i8), "f" => V.error("no"),
     "g" => V.record({"name" => "a", "size" => 7_u64}), "h" => V.enum("directory")}.each { |name, expected| value(instance, name).should eq expected }
  end

  it "go through start functions" do
    linker = Component::Linker.new
    linker.value("input", 20_u32)
    instance = instantiate(<<-WAT, linker)
      (component
        (import "input" (value $input u32))
        (value $more u32 1)
        (core module $m
          (memory (export "memory") 1)
          (func (export "add") (param i32 i32) (result i32) (i32.add (local.get 0) (local.get 1))))
        (core instance $m (instantiate $m))
        (func $add (param "a" u32) (param "b" u32) (result u32) (canon lift (core func $m "add")))
        (start $add (value $input) (value $more) (result (value $sum)))
        (value $two u32 2)
        (start $add (value $sum) (value $two) (result (value $total)))
        (export "total" (value $total)))
      WAT
    value(instance, "total").should eq 23_u32
  end

  it "have to be of the type that is imported" do
    source = %[(component (type $t' (record (field "a" (list string)))) (import "t" (type $t (eq $t'))) (import "v" (value $v $t)) (export "w" (value $v)))]
    given = ->(item : Component::Value) { value(instantiate(source, Component::Linker.new.tap(&.value("v", item))), "w") }
    given.call(V.record({"a" => V.list(["x"])})).should eq V.record({"a" => V.list(["x"])})
    [1_u32, V.record({"b" => V.list(["x"])}), V.record({"a" => V.list([1_u8])}), V.record({"a" => V.list([String.new(Bytes[0xff])])})].each do |item|
      expect_raises(Component::LinkError, "import `v`") { given.call(item) }
    end
  end

  it "have to be equal to a value if the import says so" do
    source = %[(component (value $a string "x") (import "v" (value $v (eq $a))) (export "a" (value $a)) (export "v2" (value $v)))]
    value(instantiate(source, Component::Linker.new.tap(&.value("v", "x"))), "v2").should eq "x"
    expect_raises(Component::LinkError, "not equal to value 0") { instantiate(source, Component::Linker.new.tap(&.value("v", "y"))) }
  end
end
