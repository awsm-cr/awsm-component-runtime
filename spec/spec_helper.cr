require "spec"

# `crystal spec -Dmt` spreads the fibers of the specs over several threads.
{% if flag?(:mt) %}
  Fiber::ExecutionContext.default.resize(4)
{% end %}

require "../src/awsm-component-runtime"

# A file as implemented by the host.
class HostFile
  getter name : String
  property closed = false

  def initialize(@name : String)
  end
end

# The component in `components/guest.wat` with a host for it.
class Guest
  include Awsm::Component

  TESTS     = "test:guest/tests@0.3.1"
  COMPONENT = Awsm::Component.load({{ read_file("#{__DIR__}/components/guest.wasm") }}.to_slice)

  getter store = Store.new
  getter linker = Linker.new
  getter files = [] of HostFile

  # Runs instead of the default implementation of `slow`.
  property slow : UInt32 -> UInt32 = ->(n : UInt32) { n * 10 }

  getter file_type = HostResource(HostFile).new("file", &.closed=(true))

  def initialize(name : String = "test:host/api@1.0.0")
    @linker.interface(name) do |api|
      api.func("echo") { |_, args| args[0] }
      api.resource("file", @file_type)
      api.func("open") do |_, args|
        file = HostFile.new(args[0].as(String))
        @files << file
        @file_type.own(file)
      end
      api.func("[method]file.size") { |_, args| @file_type.get(args[0]).name.bytesize.to_u32 }
      api.concurrent_func("slow") { |_, args| @slow.call(args[0].as(UInt32)) }
    end
  end

  getter instance : Instance { @linker.instantiate(@store, COMPONENT) }

  def call(name : String, *args) : Value?
    instance.call("#{TESTS}##{name}", *args)
  end
end
