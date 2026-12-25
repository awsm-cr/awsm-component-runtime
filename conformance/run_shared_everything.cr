# Runs the tests that wasm-tools has for components that use the proposal
# shared-everything-threads.
#
#     crystal build conformance/shared_everything.cr -o shared_everything
#     crystal run conformance/run_shared_everything.cr -- ./shared_everything
#
# They only say which components are valid, and are the only ones there are: neither the
# proposal nor the Component Model has any. The last release of wasm-tools has an older
# encoding of the built-ins, so awsm reads the files itself. They are pinned.
#
# Every command has to pass, and none may be missing.
require "awsm-ast/conformance/driver"

COMMIT = "c42b6f1e79b4aa64cc5fa570d4bcaba3139a5f2c"

# A file with tests: whether the proposal is on, and how many commands the file has.
record Tests, path : String, proposal : String, commands : Int32

TESTS = [
  Tests.new("tests/cli/shared-everything-threads/builtins.wast", "on", 9),
  Tests.new("tests/cli/component-model/shared-everything-threads/globals.wast", "on", 3),
  Tests.new("tests/cli/component-model/shared-everything-threads/not-accepted.wast", "on", 3),
  Tests.new("tests/cli/missing-features/component-model/shared-everything-threads-builtins.wast", "off", 3),
]

work = File.join(__DIR__, ".work")
parser = OptionParser.new do |options|
  options.banner = "Usage: run_shared_everything RUNNER [options], where RUNNER is built from conformance/shared_everything.cr"
  options.on("--work DIRECTORY", "where the files go") { |directory| work = directory }
end
parser.parse
runner = File.expand_path(ARGV[0]? || Driver.fail(parser.to_s))

root = Driver.locked(work) { |place| Driver.checkout(place, "bytecodealliance/wasm-tools", COMMIT, TESTS.map(&.path)) }
problems = TESTS.flat_map do |tests|
  outcome = Driver.run(runner, [tests.proposal, File.join(root, tests.path)], timeout: 1.minute)
  passed, others = outcome.output.lines.reject(&.empty?).partition(&.starts_with?("ok\t"))
  puts "#{passed.size}/#{tests.commands} #{tests.path}"
  found = others.map { |line| "#{tests.path}: #{line}" }
  found << "#{tests.path}: #{outcome.ending}: #{outcome.error.strip}" unless outcome.success?
  found << "#{tests.path}: #{passed.size + others.size} commands instead of #{tests.commands}" unless passed.size + others.size == tests.commands
  found
end
Driver.report(problems)
puts problems.empty? ? "OK" : "#{problems.size} failures"
exit 1 unless problems.empty?
