# Conformance

Runs the test suite of the [Component Model specification](https://github.com/WebAssembly/component-model/tree/main/test) against the parsers, printer, encoder, validator and runtime.

```bash
crystal build conformance/wast_runner.cr -o wast_runner
crystal run conformance/run.cr -- ./wast_runner --form binary
```

This needs `wasm-tools` 1.264.0 and fetches the suite at a pinned commit. `--form` says what runs:

| Form | Components |
| --- | --- |
| `binary` | binaries that `wasm-tools` makes of the suite |
| `reencode` | those, decoded and encoded by awsm |
| `source` | the text in the `.wast` files, parsed and encoded by awsm |
| `printed` | `wasm-tools print` of the binaries, parsed and encoded by awsm |
| `print` | awsm's text of the binaries, parsed by `wasm-tools` |

- Valid components must decode and validate, and instantiate where the suite says so.
- Malformed and invalid ones must be rejected with `Awsm::Error::ParseError` and `Awsm::Error::ValidationError` respectively. The wording of these errors is not compared.
- `assert_return` and `assert_trap` run. Trap messages must contain the text that the suite expects.
- In all forms but `binary`, `wasm-tools validate` must agree with the suite on what awsm encoded.

Components that have no text are used as binaries in the last two forms: the malformed ones, and in `print` the invalid ones that awsm does not decode. The runner prints how many were used as text.

Every command has to pass. There is no list of known failures.

## shared-everything-threads

The only tests for components that use this proposal are those of wasm-tools. They say which components are valid:

```bash
crystal build conformance/shared_everything.cr -o shared_everything
crystal run conformance/run_shared_everything.cr -- ./shared_everything
```

The specs in `spec/awsm/component/shared_everything_spec.cr` run such components.
