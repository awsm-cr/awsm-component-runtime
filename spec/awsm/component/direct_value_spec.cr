require "../../spec_helper"

private alias C = Awsm::Component
private alias V = C::V

private VALUES = C.load({{ read_file("#{__DIR__}/../../components/values.wasm") }}.to_slice)
private ASYNC  = C.load({{ read_file("#{__DIR__}/../../components/values_async.wasm") }}.to_slice)

# Takes a value over as `Value`s, by its type.
private def take(value : C::DirectValue, type : C::Types::ValueType) : C::Value
  case type
  when C::Types::PrimitiveType
    case type.kind
    when .bool?   then value.read(Bool)
    when .u8?     then value.read(UInt8)
    when .s8?     then value.read(Int8)
    when .u16?    then value.read(UInt16)
    when .s16?    then value.read(Int16)
    when .u32?    then value.read(UInt32)
    when .s32?    then value.read(Int32)
    when .u64?    then value.read(UInt64)
    when .s64?    then value.read(Int64)
    when .f32?    then value.read(Float32)
    when .f64?    then value.read(Float64)
    when .char?   then value.read(Char)
    when .string? then value.read(String)
    else               raise "unexpected #{type}"
    end
  when C::Types::ListType
    return value.read(Bytes) if type.element == C::Types::U8
    items = [] of C::Value
    value.each { |item| items << take(item, type.element) }
    V.list(items)
  when C::Types::MapType
    entries = [] of {C::Value, C::Value}
    value.each { |entry| entries << {take(entry[0], type.key).as(C::Value), take(entry[1], type.value).as(C::Value)} }
    C::Values::Map.new(entries)
  when C::Types::RecordType
    C::Values::Record.new(type.names, type.fields.map_with_index { |field, i| take(value[i], field.type).as(C::Value) })
  when C::Types::TupleType
    C::Values::Tuple.new(type.types.map_with_index { |part, i| take(value[i], part).as(C::Value) })
  when C::Types::VariantType
    item = type.cases[value.case_index]
    V.variant(item.name, item.type.try { |payload| take(value.payload, payload) })
  when C::Types::OptionType then V.option(value.payload?.try { |payload| take(payload, type.type) })
  when C::Types::ResultType
    payload = value.payload?.try { |payload| take(payload, (value.case_index == 0 ? type.ok : type.error).not_nil!) }
    value.case_index == 0 ? V.ok(payload) : V.error(payload)
  when C::Types::EnumType  then V.enum(type.labels[value.case_index])
  when C::Types::FlagsType then C::Values::Flags.from_bits(type.labels, value.read(UInt32))
  else                          raise "unexpected #{type}"
  end
end

# The other way round.
private def put(target : C::DirectValue, type : C::Types::ValueType, value : C::Value) : Nil
  case value
  when Bool, Int::Primitive, Float32, Float64, Char, String, Bytes then target.write(value)
  when C::Values::List
    list = type.as(C::Types::ListType)
    target.allocate(value.size) unless list.length
    value.each_with_index { |item, i| put(target[i], list.element, item) }
  when C::Values::Map
    map = type.as(C::Types::MapType)
    target.allocate(value.entries.size)
    value.entries.each_with_index do |(key, item), i|
      put(target[i][0], map.key, key)
      put(target[i][1], map.value, item)
    end
  when C::Values::Record then type.as(C::Types::RecordType).fields.each_with_index { |field, i| put(target[i], field.type, value.items[i]) }
  when C::Values::Tuple  then type.as(C::Types::TupleType).types.each_with_index { |part, i| put(target[i], part, value[i]) }
  when C::Values::Variant
    index = type.as(C::Types::VariantType).case_index(value.name).not_nil!
    put_case(target, index, type.as(C::Types::VariantType).cases[index].type, value.payload)
  when C::Values::Option then put_case(target, value.some? ? 1 : 0, type.as(C::Types::OptionType).type, value.value)
  when C::Values::Result then put_case(target, value.ok? ? 0 : 1, value.ok? ? type.as(C::Types::ResultType).ok : type.as(C::Types::ResultType).error, value.payload)
  when C::Values::Enum   then target.write_case(type.as(C::Types::EnumType).labels.index!(value.name))
  when C::Values::Flags  then target.write(value.labels.sum(0_u32) { |label| 1_u32 << type.as(C::Types::FlagsType).labels.index!(label) })
  else                        raise "unexpected #{value.class}"
  end
end

private def put_case(target : C::DirectValue, index : Int32, type : C::Types::ValueType?, payload : C::Value?) : Nil
  target.write_case(index)
  put(target.payload, type.not_nil!, payload) unless payload.nil?
end

# The component `values.wat`. The host returns its last argument, or what *host* says.
private class Passing
  getter store : C::Store
  getter instance : C::Instance
  # Runs instead of returning the argument.
  property host : (C::DirectHostCall ->)?
  # What the host got.
  getter seen = [] of C::Value

  def initialize(component = VALUES, @direct : Bool = true, instructions : UInt64? = nil)
    # For the memory with 64-bit addresses.
    @store = C::Store.new(Awsm::Runtime::ExecutionLimits.new(max_memory_pages: 65_600_u64, max_instructions: instructions))
    linker = C::Linker.new
    component.info.type.imports.each do |name, entity|
      next unless entity.is_a?(C::Types::FuncType)
      result = entity.result
      if @direct
        linker.direct_func(name) { |call| (host = @host) ? host.call(call) : pass(call, entity) }
      else
        linker.func(name) do |_, args|
          args.each { |arg| @seen << arg }
          name.starts_with?("wide") ? args.last.as(C::Values::Variant).payload : args.last?
        end
      end
    end
    @instance = linker.instantiate(@store, component)
  end

  private def pass(call, type) : Nil
    values = type.params.map_with_index { |param, i| take(call[i], param.type) }
    @seen.concat(values)
    result = type.result || return
    value = values.last
    value = value.as(C::Values::Variant).payload.not_nil! if result == C::Types::STRING
    put(call.result, result, value)
  end

  # Calls a function that can be called directly with one argument of any type.
  def direct(name : String, value : C::Value) : C::Value
    function = @instance.direct(name)
    function.call do |call|
      call.push { |target| put(target, function.type.params[0].type, value) }
      call.run
      take(call.result, function.type.result.not_nil!)
    end
  end

  def poke(address : UInt32, value : UInt32) : Nil
    @instance.call("poke", address, value)
  end
end

private def fields(*values) : C::Value
  V.list(values.to_a.map_with_index { |value, i| V.record({"name" => "field #{i}", "value" => value} of String => C::Value) })
end

private NUMBERS = {
  "a" => true, "b" => 200_u8, "c" => -100_i8, "d" => 60_000_u16, "e" => -30_000_i16, "f" => 4_000_000_000_u32, "g" => -2_000_000_000,
  "h" => UInt64::MAX, "i" => Int64::MIN, "j" => 1.5_f32, "k" => -2.5, "l" => '🦀',
} of String => C::Value
private FIELDS = fields(V.variant("null"), V.variant("boolean", true), V.variant("integer", -5_i64), V.variant("float", 0.25),
  V.variant("text", "grüße, 世界"), V.variant("text", "naïve"), V.variant("text", ""), V.variant("bytes", Bytes[1, 2, 3]))
private MIXED = V.record({
  "color" => V.enum("blue"), "access" => V.flags(["read", "run"]), "rgb" => Bytes[1, 2, 3], "sizes" => V.map({"a" => 1_u32, "b" => 2_u32}),
  "pairs" => V.list([V.tuple(1_u8, 'x'), V.tuple(2_u8, 'é')]), "status" => V.error("no"),
} of String => C::Value)
private WIDE = Array(C::Value).new(16) { |i| i.to_u32 } << V.variant("text", "last")

# What can be done with arguments and results without further ado.
private CALLS = {
  "numbers" => [V.record(NUMBERS), V.record(NUMBERS.merge({"a" => false, "j" => Float32::INFINITY, "l" => 'a'} of String => C::Value))] of C::Value,
  "fields"  => [FIELDS, V.list([] of C::Value)] of C::Value,
  "maybe"   => [V.none, V.some(V.variant("null")), V.some(V.variant("integer", Int64::MIN)), V.some(V.variant("float", -0.5)),
              V.some(V.variant("boolean", true)), V.some(V.variant("text", "yes")), V.some(V.variant("bytes", Bytes[9]))] of C::Value,
  "mixed"  => [MIXED, V.record(MIXED.to_h.merge({"status" => V.ok, "sizes" => V.map({} of String => UInt32), "access" => V.flags} of String => C::Value))] of C::Value,
  "access" => [V.flags(["write"])] of C::Value,
}

# Calls `raw` after *prepare* has written something. Returns how that fails with
# direct functions and with others, which has to be the same.
private def failure(pointer, length, area = 256_u32, &prepare : Passing ->) : String
  errors = {true, false}.map do |direct|
    passing = Passing.new(direct: direct)
    prepare.call(passing)
    error = expect_raises(Awsm::Error::Trap) { passing.instance.call("raw", pointer.to_u32, length.to_u32, area.to_u32) }
    passing.seen.empty?.should be_true unless area != 256
    expect_raises(C::LockedDown) { passing.poke(0_u32, 0_u32) }
    error.message.not_nil!
  end
  errors[0].should eq errors[1]
  errors[0]
end

# Calls `fields` with a host that does something wrong.
private def mistake(name : String = "fields", argument : C::Value = FIELDS, &host : C::DirectHostCall ->) : Exception
  passing = Passing.new
  passing.host = host
  error = nil
  begin
    passing.instance.call(name, argument)
  rescue ex
    error = ex
  end
  expect_raises(C::LockedDown) { passing.poke(0_u32, 0_u32) }
  error.not_nil!
end

describe Awsm::Component::DirectValue do
  it "passes all kinds of values as other functions do" do
    CALLS.each do |name, values|
      direct, boxed = Passing.new, Passing.new(direct: false)
      values.each do |value|
        {direct.direct(name, value), direct.instance.call(name, value), boxed.instance.call(name, value), boxed.direct(name, value)}.each(&.should eq value)
      end
      direct.seen.should eq boxed.seen
    end
  end

  it "passes strings of all encodings, and addresses of 64 bits" do
    %w(fields-utf16 fields-latin1 fields-memory64).each do |name|
      Passing.new.instance.call(name, FIELDS).should eq FIELDS
    end
    CALLS["maybe"].each { |value| Passing.new.instance.call("maybe-memory64", value).should eq value }
  end

  it "passes strings that are UTF-8 as bytes, whatever the guest uses" do
    %w(fields fields-utf16 fields-latin1).each do |name|
      passing = Passing.new
      seen = [] of String
      passing.host = ->(call : C::DirectHostCall) do
        texts = [] of String
        call[0].each { |field| texts << field[0].read_text { |bytes| String.new(bytes) } }
        seen.concat(texts)
        expect_raises(C::ValueError, "not") { call[0].read_text { } }
        list = call.result
        list.allocate(texts.size)
        texts.each_with_index do |text, i|
          list[i][0].write("#{text}é".to_slice)
          list[i][1].write_case(4, "grüße".to_slice)
        end
        nil
      end
      passing.instance.call(name, FIELDS).should eq V.list(seen.map { |text| V.record({"name" => "#{text}é", "value" => V.variant("text", "grüße")} of String => C::Value).as(C::Value) })
      seen.should eq (0...8).map { |i| "field #{i}" }
    end
  end

  it "passes on what goes wrong with bytes of a string" do
    passing = Passing.new
    passing.host = ->(call : C::DirectHostCall) do
      # That is a matter of the host, which can go on.
      expect_raises(ArgumentError, "mine") { call[0][0][0].read_text { raise ArgumentError.new("mine") } }
      list = call.result
      list.allocate(1)
      expect_raises(C::ValueError, "UTF-8") { list[0][0].write(Bytes[0xff]) }
      list[0][0].write("fine".to_slice)
      nil
    end
    passing.instance.call("fields", FIELDS).should eq V.list([V.record({"name" => "fine", "value" => V.variant("null")} of String => C::Value).as(C::Value)])
  end

  it "passes parameters that do not fit into core values" do
    passing = Passing.new
    passing.instance.call("wide", WIDE).should eq "last"
    passing.seen.should eq WIDE
    expect_raises(C::ValueError, "cannot be called directly") { passing.instance.direct("wide") }
  end

  it "passes nothing" do
    calls = 0
    passing = Passing.new
    passing.host = ->(_call : C::DirectHostCall) { calls += 1; nil }
    passing.instance.call("nothing").should be_nil
    passing.instance.direct("nothing").call do |call|
      call.run
      expect_raises(C::ValueError, "no result") { call.result }
    end
    calls.should eq 2
  end

  it "makes NaNs canonical" do
    passing = Passing.new
    nan = 0x7ff8_0000_0000_1234_u64.unsafe_as(Float64)
    passing.instance.direct("maybe").call do |call|
      call.push { |value| value.write_case(1); value.payload.write_case(3, nan) }
      call.run
      call.result.payload.payload.read(Float64).unsafe_as(UInt64).should eq 0x7ff8_0000_0000_0000_u64
    end
  end

  it "leaves what is not written zero, empty or the first case" do
    passing = Passing.new
    passing.instance.direct("fields").call do |call|
      call.push(&.allocate(3))
      call.run
      call.result.each { |field| {field[0].read(String), field[1].case_index}.should eq({"", 0}) }
    end
    passing.host = ->(call : C::DirectHostCall) { call.result[2].write(Bytes[1, 2, 3]) }
    # The guest had something else there.
    64.times { |i| passing.poke(256_u32 + 4 * i, UInt32::MAX) }
    result = passing.instance.call("mixed", MIXED).as(C::Values::Record)
    result["rgb"].should eq Bytes[1, 2, 3]
    result["color"].should eq V.enum("red")
    result["status"].should eq V.ok
    result["sizes"].should eq V.map({} of String => UInt32)
  end

  it "forgets what another case contained" do
    passing = Passing.new
    passing.instance.direct("maybe").call do |call|
      call.push do |value|
        value.write_case(1)
        value.payload.write_case(2, -1_i64)
        value.payload.write_case(4)
      end
      call.run
      call.result.payload.payload.read(String).should eq ""
    end
  end

  it "reads bytes in place" do
    passing = Passing.new
    passing.instance.direct("maybe").call do |call|
      call.push { |value| value.write_case(1); value.payload.write_case(5, "abc".to_slice) }
      call.run
      call.result.payload.payload.bytes.should eq "abc".to_slice
      call.result.payload.payload.size.should eq 3
    end
  end

  it "checks what the caller of a guest does" do
    check = ->(expected : String, block : C::DirectValue ->) do
      fields = Passing.new.instance.direct("fields")
      expect_raises(C::ValueError, expected) { fields.call { |call| call.push { |value| block.call(value) } } }
      nil
    end
    check.call("not String", ->(value : C::DirectValue) { value.write("a") })
    check.call("not Slice(UInt8)", ->(value : C::DirectValue) { value.write("a".to_slice) })
    check.call("not Int32", ->(value : C::DirectValue) { value.write(1) })
    check.call("not a variant", ->(value : C::DirectValue) { value.write_case(1) })
    check.call("not a variant", ->(value : C::DirectValue) { value.case_index; nil })
    check.call("not Slice(UInt8)", ->(value : C::DirectValue) { value.bytes; nil })
    check.call("not Int64", ->(value : C::DirectValue) { value.read(Int64); nil })
    check.call("not String", ->(value : C::DirectValue) { value.read(String); nil })
    check.call("list is too large", ->(value : C::DirectValue) { value.allocate(20_000_000) })
    check.call("UTF-8", ->(value : C::DirectValue) { value.allocate(1); value[0][0].write("\xFF") })
    check.call("not a list", ->(value : C::DirectValue) { value.allocate(1); value[0].allocate(1) })
    check.call("no case 6", ->(value : C::DirectValue) { value.allocate(1); value[0][1].write_case(6) })
    check.call("no case -1", ->(value : C::DirectValue) { value.allocate(1); value[0][1].write_case(-1) })
    check.call("case 0", ->(value : C::DirectValue) { value.allocate(1); value[0][1].write_case(0, 1_i64) })
    check.call("expected a value of type s64, got Int32", ->(value : C::DirectValue) { value.allocate(1); value[0][1].write_case(2, 1) })
    check.call("not a list or record", ->(value : C::DirectValue) { value.allocate(1); value[0][0].size; nil })
    check.call("not Int128", ->(value : C::DirectValue) { value.allocate(1); value[0][1].write_case(2, 1_i128) })
    expect_raises(ArgumentError) { Passing.new.instance.direct("fields").call(&.push(&.allocate(-1))) }
    [-1, 1].each { |index| expect_raises(IndexError) { Passing.new.instance.direct("fields").call(&.push { |value| value.allocate(1); value[index] }) } }
  end

  it "checks flags and lists of a fixed length" do
    expect_raises(C::ValueError, "fewer flags") { Passing.new.instance.direct("access").call(&.push(&.write(8_u32))) }
    expect_raises(C::ValueError, "not UInt8") { Passing.new.instance.direct("access").call(&.push(&.write(1_u8))) }
    expect_raises(C::ValueError, "not UInt8") { Passing.new.instance.direct("access").call(&.push(&.read(UInt8))) }
    expect_raises(C::ValueError, "expected 3 elements, got 2") { Passing.new.instance.direct("mixed").call(&.push(&.[2].write(Bytes[1, 2]))) }
    # Bits that no flag has are ignored.
    passing = Passing.new
    passing.instance.direct("access").call { |call| call.push(0xFF_u32); call.run; call.result.read(UInt32) }.should eq 7
  end

  it "traps where other functions do" do
    failure(1, 0) { }.should eq "unaligned pointer"
    failure(65_536, 1) { }.should contain "out-of-bounds"
    failure(0, 1 << 24) { }.should contain "exceeds the maximum"
    # The fields of the only record: name, name length, case.
    record = ->(name : UInt32, size : UInt32, kind : UInt32) do
      ->(passing : Passing) { {name, size, kind}.each_with_index { |word, i| passing.poke(512_u32 + 4 * i, word) } }
    end
    failure(512, 1, &record.call(65_536_u32, 1_u32, 0_u32)).should contain "out-of-bounds"
    failure(512, 1, &record.call(0_u32, 1_u32 << 28, 0_u32)).should contain "exceeds the maximum"
    failure(512, 1, &record.call(0_u32, 0_u32, 6_u32)).should eq "invalid variant discriminant"
    failure(512, 1) { |passing| record.call(16_u32, 1_u32, 0_u32).call(passing); passing.poke(16_u32, 0xFF_u32) }.should eq "invalid utf-8 sequence"
    failure(512, 1) { |passing| record.call(16_u32, 1_u32, 0_u32).call(passing); passing.poke(16_u32, 0xC3_u32) }.should eq "incomplete utf-8 byte sequence"
    failure(512, 0, 2) { }.should eq "unaligned pointer"
    failure(512, 0, 65_532) { }.should contain "out of bounds"
  end

  it "traps for invalid values without memory" do
    {true, false}.each do |direct|
      expect_raises(Awsm::Error::Trap, "invalid variant discriminant") { Passing.new(direct: direct).instance.call("raw-maybe", 2_u32, 0_u32, 0_u32) }
      expect_raises(Awsm::Error::Trap, "invalid variant discriminant") { Passing.new(direct: direct).instance.call("raw-maybe", 1_u32, 6_u32, 0_u32) }
    end
  end

  it "traps if the guest cannot allocate, even if the host ignores that" do
    { {1_u32, "unreachable"}, {2_u32, "not aligned"}, {3_u32, "beyond end of memory"} }.each do |(way, message)|
      host = ->(call : C::DirectHostCall) { call.result.allocate(1); nil }
      ignoring = ->(call : C::DirectHostCall) do
        begin
          call.result.allocate(1)
        rescue Awsm::Error::Trap
        end
        nil
      end
      {host, ignoring}.each do |block|
        passing = Passing.new
        passing.host = block
        passing.poke(8_u32, way)
        expect_raises(Awsm::Error::Trap, message) { passing.instance.call("raw", 512_u32, 0_u32, 256_u32) }
        expect_raises(C::LockedDown) { passing.instance.call("fail") }
      end
      passing = Passing.new
      passing.poke(8_u32, way)
      expect_raises(Awsm::Error::Trap, message) do
        passing.instance.direct("fields").call { |call| call.push { |value| value.allocate(1) rescue nil } }
      end
      expect_raises(C::LockedDown) { passing.instance.call("fail") }
    end
  end

  it "does not go on with a guest that failed, even if its caller ignores that" do
    passing = Passing.new
    fail = passing.instance.direct("fail")
    expect_raises(Awsm::Error::Trap, "unreachable") { fail.call { |call| call.run rescue nil } }
    expect_raises(C::LockedDown) { fail.call(&.run) }
  end

  it "checks the whole result of a guest" do
    point = ->(words : Array(UInt32)) do
      passing = Passing.new
      words.each_with_index { |word, i| passing.poke(512_u32 + 4 * i, word) }
      passing.instance.direct("point").call { |call| call.push(0_u32); call.push(512_u32); call.run; call.result.size }
    end
    point.call([520_u32, 1_u32]).should eq 1
    expect_raises(Awsm::Error::Trap, "invalid variant discriminant") { point.call([520_u32, 1_u32, 0_u32, 0_u32, 9_u32]) }
    expect_raises(Awsm::Error::Trap, "out-of-bounds") { point.call([520_u32, 9999_u32]) }
    expect_raises(Awsm::Error::Trap, "unaligned pointer") do
      Passing.new.instance.direct("point").call { |call| call.push(0_u32); call.push(2_u32); call.run; call.result }
    end
  end

  it "limits the memory that the values of a call take" do
    # Many items that refer to the same bytes.
    prepare = ->(passing : Passing) do
      passing.store.max_call_size = 100_000_u64
      10.times { |i| {0_u32, 20_000_u32}.each_with_index { |word, k| passing.poke(20_480_u32 + 24 * i + 4 * k, word) } }
    end
    failure(20_480, 10, &prepare).should contain "more than 100000 bytes"
    passing = Passing.new
    prepare.call(passing)
    # Each call may take as much.
    50.times { passing.instance.call("raw", 20_480_u32, 2_u32, 256_u32) }
  end

  it "counts reading and writing as work" do
    passing = Passing.new(instructions: 100_000_u64)
    passing.host = ->(call : C::DirectHostCall) { call.result.allocate(500_000); nil }
    expect_raises(Awsm::Runtime::GasExhausted) { passing.instance.call("fields", V.list([] of C::Value)) }
    text = V.some(V.variant("text", "x" * 10_000_000))
    passing = Passing.new(instructions: 100_000_u64)
    expect_raises(Awsm::Runtime::GasExhausted) { passing.direct("maybe", text) }
  end

  it "grows the memory of the guest" do
    text = V.some(V.variant("text", "x" * 1_000_000))
    Passing.new.direct("maybe", text).should eq text
  end

  it "ends with its part of the call" do
    kept = [] of C::DirectValue
    passing = Passing.new
    maybe = passing.instance.direct("maybe")
    2.times do
      maybe.call do |call|
        expect_raises(C::ValueError, "not called yet") { call.result }
        call.push { |value| kept << value }
        call.run
        expect_raises(C::ValueError, "is over") { kept.last.write_case(0) }
        expect_raises(C::ValueError, "already called") { call.push { } }
        kept << call.result
        expect_raises(C::ValueError, "can be written") { kept.last.write_case(1) }
      end
    end
    kept.size.should eq 4
    kept.each { |value| expect_raises(C::ValueError, "is over") { value.case_index } }
  end

  it "only passes whole parameters at their beginning" do
    Passing.new.instance.direct("maybe").call do |call|
      call.push(0_u32)
      expect_raises(C::ValueError, "no parameter begins at core value 1") { call.push { } }
      call.push_none(2)
      expect_raises(C::ValueError, "no parameter begins at core value 4") { call.push { } }
    end
  end
end

describe Awsm::Component::DirectHostCall do
  it "keeps arguments and results apart" do
    argument = nil
    error = mistake do |call|
      argument = call[0]
      call.result
      call[0].size.should eq 8
      call.result.allocate(call[0].size)
      expect_raises(C::ValueError, "before the result is written") { call[0] }
      argument.not_nil!.size
    end
    error.message.not_nil!.should contain "is over"
    mistake(&.[0].allocate(1)).message.not_nil!.should contain "can be written"
    mistake(&.[1]).cause.should be_a IndexError
    [->(_call : C::DirectHostCall) { nil }, ->(call : C::DirectHostCall) { call.result; nil }].each do |host|
      mistake(&host).message.not_nil!.should contain "has not written its result"
    end
  end

  it "knows its caller" do
    passing = Passing.new
    passing.store.attach([1, 2])
    passing.host = ->(call : C::DirectHostCall) { call.result.write(call.caller.data(Array(Int32)).sum.to_f32) }
    passing.instance.call("half", 1_u8).should eq 3_f32
    passing.instance.direct("half").call { |call| call.push(1_u8); call.run; call.result.read(Float32) }.should eq 3_f32
  end

  it "passes on what the host raises" do
    error = mistake { raise "no" }
    error.should be_a C::HostError
    error.message.should eq "host function fields-host failed: no"
    error.cause.try(&.message).should eq "no"
  end

  it "does not allocate memory" do
    passing = Passing.new(instructions: 100_000_u64)
    passing.host = ->(call : C::DirectHostCall) do
      count = call[0].payload.payload.bytes.size
      call.result.write_case(1)
      call.result.payload.write_case(4, count == 3 ? "three" : "other")
    end
    maybe = passing.instance.direct("maybe")
    sum = 0
    allocated = Array.new(20) do
      before = GC.stats.total_bytes
      1000.times do
        maybe.call do |call|
          call.push { |value| value.write_case(1); value.payload.write_case(5, "abc".to_slice) }
          call.run
          sum += call.result.payload.case_index
        end
      end
      GC.stats.total_bytes - before
    end
    sum.should eq 80_000
    allocated.min.should be < 1000
  end

  it "can call the guest, which may call it again" do
    passing = Passing.new
    maybe = passing.instance.direct("maybe")
    passing.host = ->(call : C::DirectHostCall) do
      depth = call[0].payload.payload.read(Int64)
      Fiber.yield
      inner = depth == 0 ? 0_i64 : maybe.call do |nested|
        nested.push { |value| value.write_case(1); value.payload.write_case(2, depth - 1) }
        nested.run
        nested.result.payload.payload.read(Int64)
      end
      # The argument is still there.
      call[0].payload.payload.read(Int64).should eq depth
      call.result.write_case(1)
      call.result.payload.write_case(2, inner + depth)
    end
    results = Channel(C::Value? | Exception).new
    4.times do
      spawn do
        results.send(passing.instance.call("maybe", V.some(V.variant("integer", 10_i64))))
      rescue ex
        results.send(ex)
      end
    end
    4.times { results.receive.should eq V.some(V.variant("integer", 55_i64)) }
  end

  it "works for functions that are `async`, also if these are called that way" do
    passing = Passing.new(ASYNC)
    passing.instance.call("fields-async", FIELDS).should eq FIELDS
    passing.host = ->(call : C::DirectHostCall) { call.result.write(call[0].read(UInt8) / 2_f32) }
    passing.instance.call("half-async", 3_u8).should eq 1.5_f32
  end

  it "can be called by the host itself" do
    CALLS.each do |name, values|
      passing = Passing.new
      values.each { |value| passing.instance.call("#{name}-again", value).should eq value }
    end
    text = V.variant("text", "x" * 200_000)
    passing = Passing.new
    2.times { passing.instance.call("wide-again", WIDE[0, 16] + [text] of C::Value).should eq text.payload }
    passing.host = ->(call : C::DirectHostCall) { call.result.write(call[0].read(UInt8) / 2_f32) }
    passing.instance.call("half-again", 3_u8).should eq 1.5_f32
    expect_raises(C::ValueError, "expected a value of type u8") { passing.instance.call("half-again", 3) }
    passing = Passing.new
    passing.host = ->(_call : C::DirectHostCall) { nil }
    passing.instance.call("nothing-again").should be_nil
  end

  it "refuses types with handles, and other types than declared" do
    linker = C::Linker.new
    linker.interface("test:host/api@1.0.0") do |api|
      api.direct_func("echo") { }
      api.resource("file", C::HostResource(HostFile).new("file"))
      api.direct_func("open") { }
    end
    expect_raises(C::LinkError, "open cannot be direct") { linker.instantiate(C::Store.new, Guest::COMPONENT) }
    linker = C::Linker.new.direct_func("numbers-host", C::Types::FuncType.new) { }
    expect_raises(C::LinkError, "has type") { linker.instantiate(C::Store.new, VALUES) }
    expect_raises(C::ValueError, "must be bound") { C::Store.new.invoke(linker.find("numbers-host").as(C::Function), [] of C::Value) }
  end
end
