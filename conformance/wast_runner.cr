# Executes one file of the Component Model test suite, converted with
# `wasm-tools json-from-wast`, and prints one line per command:
#
#     CMD <TAB> ok|FAIL|ERROR <TAB> type <TAB> line <TAB> message
#
# Nothing is skipped: a command the runner does not understand is an error.
#
#     wast_runner run COMMANDS [REPLACEMENTS [ENCODED]]
#
# runs the commands, with components from the directory REPLACEMENTS where it has
# them. With ENCODED, components are encoded, written to that directory, and
# decoded again before they run.
#
#     wast_runner print COMMANDS DIRECTORY
#     wast_runner split COMMANDS SOURCE.wast DIRECTORY
#
# write the text of the components, as printed by awsm or as it is in the source,
# to a directory of replacements. See `run.py`.
require "./suite_file"

class WastRunner
  include Awsm

  class Mismatch < Exception
  end

  @store = Component::Store.new
  @linker = Component::Linker.new
  @current : Component::Instance?
  @instances = {} of String => Component::Instance
  @definitions = {} of String => Component::CompiledComponent
  @last_definition : Component::CompiledComponent?

  def initialize(@file : SuiteFile, @encoded : String?)
  end

  def run : Nil
    @file.commands.each do |command|
      status, message = begin
        execute(command)
        {"ok", ""}
      rescue ex : Mismatch
        {"FAIL", ex.message.to_s}
      rescue ex
        {"ERROR", "#{ex.class}: #{ex.message}"}
      end
      puts "CMD\t#{status}\t#{command["type"]}\t#{command["line"]}\t#{message.gsub(/\s+/, ' ')[0, 400]}"
      STDOUT.flush
    end
  end

  private def execute(command) : Nil
    case type = command["type"].as_s
    when "module"                then instantiate(command, define(command))
    when "module_definition"     then define(command)
    when "module_instance"       then instantiate_definition(command)
    when "action"                then act(command["action"])
    when "assert_return"         then assert_return(command)
    when "assert_trap"           then assert_trap(command) { act(command["action"]) }
    when "assert_uninstantiable" then assert_trap(command) { Component::Linker.new.instantiate(store, load(command)) }
    when "assert_invalid"        then assert_rejected(command, Error::ValidationError)
    when "assert_malformed"      then assert_rejected(command, Error::ParseError)
    else                              raise "unknown command #{type}"
    end
  end

  # A trap locks down its store, which must not affect unrelated components.
  private def store : Component::Store
    @store = Component::Store.new if @store.locked_down?
    @store
  end

  private def load(command) : Component::CompiledComponent
    component = @file.component(command)
    if directory = @encoded
      encoded = Component::Binary::Encoder.encode(component)
      File.write(File.join(directory, command["filename"].as_s), encoded)
      component = Component::Binary::Parser.parse(encoded)
    end
    Component.load(component)
  end

  private def define(command) : Component::CompiledComponent
    definition = load(command)
    command["name"]?.try { |name| @definitions[name.as_s] = definition }
    @last_definition = definition
  end

  private def instantiate_definition(command) : Nil
    name = command["module"]?.try(&.as_s?)
    definition = name ? @definitions[name] : @last_definition || raise "no component to instantiate"
    instantiate(command, definition)
  end

  private def instantiate(command, definition) : Nil
    @current = nil
    instance = @linker.instantiate(store, definition)
    @current = instance
    if name = command["instance"]? || command["name"]?
      @instances[name.as_s] = instance
      @linker.instance(instance, name.as_s)
    end
  end

  private def act(action) : Component::Value?
    instance = action["module"]?.try(&.as_s?).try { |name| @instances[name] } || @current || raise "no instance"
    raise "unknown action #{action["type"]}" unless action["type"] == "invoke"
    instance.call(action["field"].as_s, action["args"].as_a.map { |arg| value(arg) })
  end

  private def assert_return(command) : Nil
    actual = act(command["action"])
    expected = command["expected"].as_a
    if expected.empty?
      raise Mismatch.new("expected no result, got #{actual.inspect}") unless actual.nil?
    elsif !same?(actual, wanted = value(expected[0]))
      raise Mismatch.new("expected #{wanted.inspect}, got #{actual.inspect}")
    end
  end

  # NaNs are equal if both are the canonical one, which is the only one lifted.
  private def same?(actual, expected) : Bool
    return expected.nan? if actual.is_a?(Float) && expected.is_a?(Float) && actual.nan?
    actual.class == expected.class && actual == expected
  end

  private def assert_trap(command, & : ->) : Nil
    text = command["text"].as_s.lchop("wasm trap: ")
    # The suite uses wasmtime's name for what the core specification calls "unreachable".
    text = "unreachable" if text == "wasm `unreachable` instruction executed"
    begin
      yield
    rescue ex : Error::Trap
      return if ex.message.to_s.includes?(text)
      raise Mismatch.new("expected trap #{text.inspect}, got #{ex.message.inspect}")
    end
    raise Mismatch.new("expected trap #{text.inspect}, but the call returned")
  end

  private def assert_rejected(command, error : Error::Base.class) : Nil
    load(command)
  rescue ex : Error::ValidationError | Error::ParseError
    raise Mismatch.new("expected #{error}, got #{ex.class}: #{ex.message}") unless ex.class <= error
  else
    raise Mismatch.new("expected #{command["text"].inspect}, but the component was accepted")
  end

  private def value(json : JSON::Any) : Component::Value
    value = json["value"]?
    case type = json["type"].as_s
    when "bool"   then value.not_nil!.as_bool
    when "u8"     then value.not_nil!.as_s.to_u8
    when "s8"     then value.not_nil!.as_s.to_i8
    when "u16"    then value.not_nil!.as_s.to_u16
    when "s16"    then value.not_nil!.as_s.to_i16
    when "u32"    then value.not_nil!.as_s.to_u32
    when "s32"    then value.not_nil!.as_s.to_i32
    when "u64"    then value.not_nil!.as_s.to_u64
    when "s64"    then value.not_nil!.as_s.to_i64
    when "f32"    then value.not_nil!.as_s.to_u32.unsafe_as(Float32)
    when "f64"    then value.not_nil!.as_s.to_u64.unsafe_as(Float64)
    when "char"   then value.not_nil!.as_s[0]
    when "string" then value.not_nil!.as_s
    when "enum"   then Component::V.enum(value.not_nil!.as_s)
    when "flags"  then Component::V.flags(value.not_nil!.as_a.map(&.as_s))
    when "tuple"  then Component::Values::Tuple.new(items(value.not_nil!))
    when "list"   then list(value.not_nil!)
    when "record"
      fields = value.not_nil!.as_a
      Component::Values::Record.new(fields.map(&.[0].as_s), fields.map { |field| value(field[1]) })
    when "variant" then Component::V.variant(value.not_nil!["case"].as_s, payload(value.not_nil!["payload"]?))
    when "option"  then Component::V.option(payload(value))
    when "result"
      ok = value.not_nil!["Ok"]?
      ok ? Component::V.ok(payload(ok)) : Component::V.error(payload(value.not_nil!["Err"]?))
    else raise "unknown value type #{type}"
    end
  end

  private def payload(json : JSON::Any?) : Component::Value?
    json.nil? || json.raw.nil? ? nil : value(json)
  end

  private def items(json) : Array(Component::Value)
    json.as_a.map { |item| value(item).as(Component::Value) }
  end

  private def list(json) : Component::Value
    items = items(json)
    return Component::Values::List.new(items) if items.empty? || !items.all?(UInt8)
    Bytes.new(items.size) { |i| items[i].as(UInt8) }
  end
end

case ARGV.shift?
when "run"   then WastRunner.new(SuiteFile.new(ARGV[0], ARGV[1]?.presence), ARGV[2]?).run
when "print" then SuiteFile.new(ARGV[0]).print(ARGV[1])
when "split" then SuiteFile.new(ARGV[0]).split(ARGV[1], ARGV[2])
else              abort "usage: wast_runner run|print|split COMMANDS ..."
end
