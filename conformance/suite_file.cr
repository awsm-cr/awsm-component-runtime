require "json"
require "../src/awsm-component-runtime"

# One file of the test suite, converted with `wasm-tools json-from-wast`, and the
# components that its commands use.
class SuiteFile
  include Awsm

  getter commands : Array(JSON::Any)

  # Components are read from *replacements* instead of the file's own directory if
  # they are there. A replacement in the text format has `.wat` added to its name.
  def initialize(path : String, @replacements : String? = nil)
    @directory = File.dirname(path)
    @commands = JSON.parse(File.read(path))["commands"].as_a
  end

  # Decodes or parses the component of *command*.
  def component(command : JSON::Any) : Component::AST::Component
    name = command["filename"].as_s
    if directory = @replacements
      text = File.join(directory, "#{name}.wat")
      return Component::Text::Parser.parse(File.read(text), text) if File.exists?(text)
      binary = File.join(directory, name)
      return decode(binary) if File.exists?(binary)
    end
    path = File.join(@directory, name)
    command["module_type"].as_s == "text" ? Component::Text::Parser.parse(File.read(path), path) : decode(path)
  end

  private def decode(path : String) : Component::AST::Component
    Component::Binary::Parser.parse(File.open(path, &.getb_to_end))
  end

  # Writes awsm's text of every component that it can decode to *directory*.
  def print(directory : String) : Nil
    commands.each do |command|
      next if !command["filename"]? || command["type"] == "assert_malformed"
      File.write(File.join(directory, "#{command["filename"]}.wat"), Component::Text::Printer.print(component(command)))
    rescue ex : Error::Base
      # Some invalid components are already rejected by the decoder.
      raise ex unless command["type"] == "assert_invalid"
    end
  end

  # Writes the text that the components have in the `.wast` file *source* to
  # *directory*. They are in the same order as the commands that use them.
  def split(source : String, directory : String) : Nil
    text = File.read(source)
    tokens = Awsm::Text::TokenStream.new(text, source)
    users = commands.select(&.["filename"]?)
    until tokens.peek.kind.end_of_file?
      next unless component = component?(text, tokens)
      line, component = component
      user = users.shift? || raise "#{source}:#{line}: no command uses this component"
      raise "#{source}:#{line}: not the component of line #{user["line"]}" unless user["line"] == line
      File.write(File.join(directory, "#{user["filename"]}.wat"), component)
    end
    raise "#{source}: no component for line #{users.first["line"]}" unless users.empty?
  end

  # Reads a command. Returns the line and the text of its component if it has one.
  private def component?(text : String, tokens : Awsm::Text::TokenStream) : {Int32, String}?
    finish = tokens.position
    start = tokens.opening?("component") ? finish : finish + 2
    finish = skip(tokens, finish)
    tokens.position = start
    line = tokens.location.line
    return unless tokens.open?("component") && !tokens.peek.atom?("instance")
    tokens.keyword?("definition")
    if tokens.keyword?("quote")
      content = String.new(tokens.strings)
    else
      first = tokens.peek.offset
      tokens.position = skip(tokens, start) - 1
      content = text.byte_slice(first, tokens.peek.offset - first)
    end
    {line, "(component #{content})"}
  ensure
    tokens.position = finish if finish
  end

  # The position after the expression that starts at *position*.
  private def skip(tokens : Awsm::Text::TokenStream, position : Int32) : Int32
    tokens.position = position
    depth = 0
    loop do
      case tokens.next.kind
      when .left_paren?, .annotation? then depth += 1
      when .right_paren?              then depth -= 1
      when .end_of_file?              then tokens.unexpected
      end
      return tokens.position if depth == 0
    end
  end
end
