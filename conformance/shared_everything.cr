# Checks what a `.wast` file says about which components are valid, without help from
# `wasm-tools`, and prints one line per command:
#
#     ok|FAIL <TAB> command <TAB> line <TAB> message
#
#     shared_everything on|off SOURCE.wast
#
# `on` and `off` say whether components may use the shared-everything-threads
# proposal. Valid ones are also encoded and printed, and what that results in has to
# be valid too. See `run_shared_everything.cr`.
require "../src/awsm-component-runtime"

class Checker
  include Awsm

  def initialize(@shared_everything : Bool)
  end

  def check(text : String, tokens : Text::TokenStream) : {String, Int32, String?}
    line = tokens.location.line
    start = tokens.position
    if tokens.opening?("component")
      component = parse(text, tokens)
      load(component)
      load(Component::Binary::Parser.parse(Component::Binary::Encoder.encode(component)))
      load(Component::Text::Parser.parse(Component::Text::Printer.print(component)))
      return {"component", line, nil}
    end
    tokens.next
    command = tokens.keyword_token.text
    error = case command
            when "assert_invalid"   then Error::ValidationError
            when "assert_malformed" then Error::ParseError
            else                         raise "#{tokens.location}: unknown command #{command}"
            end
    message = begin
      load(parse(text, tokens))
      "the component was accepted"
    rescue ex : Error::ValidationError | Error::ParseError
      "expected #{error}, got #{ex.class}: #{ex.message}" unless ex.class <= error
    end
    # What the parser has not read, it left behind.
    tokens.position = start
    skip(tokens)
    {command, line, message}
  end

  private def load(component : Component::AST::Component) : Nil
    Component.load(component, shared_everything: @shared_everything)
  end

  private def parse(text : String, tokens : Text::TokenStream) : Component::AST::Component
    first = tokens.peek.offset
    skip(tokens)
    last = tokens.peek(-1).offset
    Component::Text::Parser.parse(text.byte_slice(first, last - first + 1))
  end

  # Skips an expression.
  private def skip(tokens : Text::TokenStream) : Nil
    depth = 0
    loop do
      case tokens.next.kind
      when .left_paren?, .annotation? then depth += 1
      when .right_paren?              then depth -= 1
      when .end_of_file?              then tokens.unexpected
      end
      break if depth == 0
    end
  end
end

mode, source = ARGV
text = File.read(source)
tokens = Awsm::Text::TokenStream.new(text, source)
checker = Checker.new(mode == "on")
until tokens.peek.kind.end_of_file?
  line = tokens.location.line
  command, line, message = begin
    checker.check(text, tokens)
  rescue ex : Awsm::Error::Base
    # A component that should be valid. The parser has its own stream.
    {"component", line, "#{ex.class}: #{ex.message}"}
  end
  puts "#{message ? "FAIL" : "ok"}\t#{command}\t#{line}\t#{message}"
end
