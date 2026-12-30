require "sync/rw_lock"
require "wait_group"
require "awsm-component-ast"
require "awsm-component-wasm"
require "awsm-component-validator"
require "awsm-runtime"

# Runs components: links them with host functions and resources, and converts
# values between guests and the host as defined by the Canonical ABI.
#
# Start with `Component.load`, `Component::Linker` and `Component::Store`.
module Awsm::Component
end

require "./awsm/component/errors"
require "./awsm/component/values/resource"
require "./awsm/component/abi/options"
require "./awsm/component/engine/thread"
require "./awsm/component/engine/table"
require "./awsm/component/engine/task"
require "./awsm/component/engine/parallel_threads"
require "./awsm/component/engine/buffer"
require "./awsm/component/engine/waitable"
require "./awsm/component/engine/copy_end"
require "./awsm/component/engine/store"
require "./awsm/component/engine/instance_state"
require "./awsm/component/host/streams"
require "./awsm/component/values/value"
require "./awsm/component/values/constants"
require "./awsm/component/abi/context"
require "./awsm/component/abi/string_codec"
require "./awsm/component/abi/lift"
require "./awsm/component/abi/lower"
require "./awsm/component/abi/direct_context"
require "./awsm/component/function"
require "./awsm/component/direct_value"
require "./awsm/component/direct_function"
require "./awsm/component/host/direct_host_function"
require "./awsm/component/canon/lower"
require "./awsm/component/canon/resources"
require "./awsm/component/canon/copies"
require "./awsm/component/canon/tasks"
require "./awsm/component/canon/spawning"
require "./awsm/component/compiled_component"
require "./awsm/component/instance"
require "./awsm/component/linker"
require "./awsm/component/instantiation"
require "./awsm/component/host/importer"

# WebAssembly in pure Crystal, made of the shards at https://github.com/awsm-cr.
module Awsm
end
