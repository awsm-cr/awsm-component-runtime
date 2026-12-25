require "awsm-ast/conformance/testsuite"

# Runs one file of the Component Model test suite in one form.
class FileTest
  # What replaces the binaries that wasm-tools made of the components.
  enum Form
    Binary
    Reencode
    Source
    Printed
    Print

    def description : String
      case self
      in .binary?   then "the binaries that wasm-tools makes of the suite's components"
      in .reencode? then "what awsm encodes after decoding those"
      in .source?   then "what awsm encodes after parsing the text in the .wast files"
      in .printed?  then "what awsm encodes after parsing `wasm-tools print` of the binaries"
      in .print?    then "what `wasm-tools parse` makes of awsm's text of the binaries"
      end
    end
  end

  # The programs that a test uses. *transform* makes replacements for the binaries.
  record Programs, runner : String, tools : String, transform : String?, timeout : Time::Span

  # What went wrong with a command. Line 0 stands for the whole file.
  record Failure, type : String, line : Int64, status : String, message : String

  # Everything but future syntax for names, which the suite expects to be rejected.
  FEATURES = "all,-cm-nested-names"
  REJECTED = {"assert_malformed", "assert_invalid"}

  getter script : Testsuite::Script
  getter commands : Array(JSON::Any)
  getter failures = [] of Failure
  # How many components were given to awsm, or taken from it, as text.
  getter texts = 0
  # How many components *transform* replaced.
  getter replaced = 0

  # Files go to *directory*, which has to be this file's own.
  def initialize(@script, @form : Form, @programs : Programs, @directory : String)
    @commands = script.commands
  end

  def run : Nil
    replacements = replacements()
    encoded = @form.binary? && @programs.transform.nil? ? nil : empty("encoded")
    execute(replacements, encoded)
    validate(encoded) if encoded
  end

  private def replacements : String?
    if transform = @programs.transform
      directory = empty("replaced")
      attempt("transform", transform, [@script.json, directory])
      @replaced = Dir.children(directory).size
    else
      directory = case @form
                  in .binary?, .reencode? then return
                  in .source?             then split
                  in .printed?            then print_with_tools
                  in .print?              then print_with_awsm
                  end
    end
    require_all(directory)
    directory
  end

  # The text that components have in the script.
  private def split : String
    directory = empty("source")
    attempt("split", @programs.runner, ["split", @script.json, @script.path, directory])
    @texts = Dir.children(directory).size
    directory
  end

  private def print_with_tools : String
    directory = empty("printed")
    components.each do |command|
      next if command["type"] == "assert_malformed"
      outcome = tool(["print", File.join(File.dirname(@script.json), name(command)), "-o", File.join(directory, "#{name(command)}.wat")])
      outcome.success? ? (@texts += 1) : fail(command, "UNPRINTABLE", error(outcome))
    end
    directory
  end

  private def print_with_awsm : String
    texts, parsed = empty("texts"), empty("parsed")
    attempt("print", @programs.runner, ["print", @script.json, texts])
    components.each do |command|
      text = File.join(texts, "#{name(command)}.wat")
      next unless File.exists?(text)
      @texts += 1
      outcome = tool(["parse", text, "-o", File.join(parsed, name(command))])
      fail(command, "UNPARSABLE", error(outcome)) unless outcome.success?
    end
    parsed
  end

  # The runner uses the original of what has no replacement, which would hide that one is
  # missing. Components that are to be rejected may have none.
  private def require_all(directory : String) : Nil
    components.each do |command|
      next if command["type"].as_s.in?(REJECTED)
      path = File.join(directory, name(command))
      fail(command, "NOTREPLACED", "nothing replaces #{name(command)}") unless File.exists?(path) || File.exists?("#{path}.wat")
    end
  end

  private def execute(replacements : String?, encoded : String?) : Nil
    arguments = ["run", @script.json, replacements || ""]
    arguments << encoded if encoded
    outcome = Driver.run(@programs.runner, arguments, timeout: @programs.timeout)
    missing = @commands.map { |command| {command["type"].as_s, command["line"].as_i64} }.tally
    outcome.output.each_line do |line|
      fields = line.split('\t')
      next unless fields.size == 5 && fields[0] == "CMD"
      command = {fields[2], fields[3].to_i64}
      missing.update(command) { |count| count - 1 } if missing.has_key?(command)
      failures << Failure.new(*command, fields[1], fields[4]) unless fields[1] == "ok"
    end
    missing.each do |command, count|
      count.times { failures << Failure.new(*command, "NOTRUN", "process ended early (#{outcome.ending})") }
    end
    failures << Failure.new("process", 0, "EXIT", outcome.ending) if failures.empty? && !outcome.success?
  end

  # Compares the verdicts of wasm-tools on what awsm encoded with those of the suite.
  private def validate(directory : String) : Nil
    components.each do |command|
      path = File.join(directory, name(command))
      unless File.exists?(path)
        fail(command, "NOTENCODED", "awsm did not encode it") unless command["type"].as_s.in?(REJECTED)
        next
      end
      next if command["type"] == "assert_malformed"
      outcome = tool(["validate", "--features", FEATURES, path])
      next if outcome.status && outcome.success? != (command["type"] == "assert_invalid")
      fail(command, "VALIDITY", outcome.success? ? "wasm-tools accepts the encoded component" : error(outcome))
    end
  end

  private def components : Array(JSON::Any)
    @commands.select(&.["filename"]?)
  end

  private def name(command : JSON::Any) : String
    command["filename"].as_s
  end

  private def empty(name : String) : String
    Driver.empty(File.join(@directory, name))
  end

  private def tool(arguments : Array(String)) : Driver::Outcome
    Driver.run(@programs.tools, arguments, timeout: @programs.timeout)
  end

  # Runs a program that prepares all components of the file.
  private def attempt(step : String, program : String, arguments : Array(String)) : Nil
    outcome = Driver.run(program, arguments, timeout: @programs.timeout)
    failures << Failure.new(step, 0, "ERROR", error(outcome)) unless outcome.success?
  end

  private def fail(command : JSON::Any, status : String, message : String) : Nil
    failures << Failure.new(command["type"].as_s, command["line"].as_i64, status, message)
  end

  private def error(outcome : Driver::Outcome) : String
    "#{outcome.ending}: #{outcome.error.strip.gsub('\n', ' ')}"
  end
end
