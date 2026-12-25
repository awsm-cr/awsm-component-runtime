# Runs the official Component Model test suite against awsm.
#
#     crystal build conformance/wast_runner.cr -o wast_runner
#     crystal run conformance/run.cr -- ./wast_runner --form binary
#
# Every command in every .wast file is accounted for, and has to pass. Each file runs in
# its own process, so a crash or hang fails that file's remaining commands instead of
# hiding them. There is deliberately no list of known failures.
#
# In all forms but `binary`, `wasm-tools validate` has to accept the components that are
# valid according to the suite, and reject those that are not.
#
# Other shards can use the suite with `--transform PROGRAM`. It gets the path of a file's
# commands and a directory, and writes equivalent binaries to the directory, which run
# instead of the original ones.
#
# Needs `wasm-tools` on PATH (or WASM_TOOLS). The suite is pinned in awsm-ast's
# conformance/testsuite.cr.
require "./file_test"

form, transform, filter, timeout, verbose = FileTest::Form::Binary, nil.as(String?), "", 30.seconds, false
work, jobs = File.join(__DIR__, ".work"), System.cpu_count.to_i
parser = OptionParser.new do |options|
  options.banner = "Usage: run RUNNER [options], where RUNNER is built from conformance/wast_runner.cr"
  options.on("--form NAME", "what to run:\n#{FileTest::Form.values.join('\n') { |value| "#{value.to_s.downcase}: #{value.description}" }}") do |name|
    form = FileTest::Form.parse?(name) || Driver.fail("no form #{name}")
  end
  options.on("--transform PROGRAM", "makes replacements of the binaries") { |program| transform = File.expand_path(program) }
  options.on("--filter TEXT", "only files whose name contains this") { |text| filter = text }
  options.on("--timeout SECONDS", "for each process (30)") { |seconds| timeout = seconds.to_f.seconds }
  options.on("--work DIRECTORY", "where scripts and components go") { |directory| work = directory }
  options.on("-j N", "files at a time") { |number| jobs = number.to_i }
  options.on("-v", "print every failure") { verbose = true }
end
parser.parse
runner = File.expand_path(ARGV[0]? || Driver.fail(parser.to_s))
tools = Driver.tool("WASM_TOOLS", "wasm-tools")

scripts = Driver.locked(work) { |place| Testsuite.scripts(place, tools, jobs, Testsuite::COMPONENTS) }
scripts.select!(&.name.includes?(filter))

# Different forms can run at the same time.
Driver.locked(File.join(work, "ours", transform ? "transform" : form.to_s.downcase)) do |place|
  programs = FileTest::Programs.new(runner, tools, transform, timeout)
  files = Driver.map(scripts, jobs) do |script|
    file = FileTest.new(script, form, programs, File.join(place, script.file_name))
    file.run
    file
  end
  total = files.flat_map(&.commands.map(&.["type"].as_s)).tally
  # A command can fail in several ways.
  failed = files.flat_map { |file| file.failures.map { |failure| {failure.type, failure.line} }.uniq! }.map(&.[0]).tally
  (total.keys | failed.keys).sort!.each do |type|
    count = total.fetch(type, 0)
    puts "%-22s%7d/%d" % {type, count - failed.fetch(type, 0), count}
  end
  puts "%-22s%7d/%d" % {"TOTAL", total.values.sum - failed.values.sum, total.values.sum}
  Driver.fail("no commands were run") if total.empty?
  texts, replaced = files.sum(&.texts), files.sum(&.replaced)
  puts "#{texts} components as text" if texts > 0
  puts "#{replaced} components replaced" if transform
  problems = files.flat_map do |file|
    file.failures.map { |failure| "#{file.script.name}:#{failure.line} #{failure.type} #{failure.status} #{failure.message}" }
  end
  Driver.report(problems, verbose ? Int32::MAX : 40)
  puts problems.empty? ? "OK" : "#{problems.size} failures"
  exit 1 unless problems.empty?
end
