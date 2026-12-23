# capnp

> Status: normative

Bounded Cap'n Proto message, packed-stream, builder, and two-party RPC wire codecs. The package
covers wire representation and checked traversal, not a schema compiler or a networked RPC runtime.

## Scope

- MessageReader parses framed multi-segment input into stable owned storage and exposes checked
  struct, list, text, data, and capability-pointer readers. Pointer extents and arithmetic are
  validated before access.
- ReaderOptions and ReadLimiter enforce nesting, segment, and per-traversal word budgets. Repeated
  traversal consumes the supplied limiter, so aliased objects cannot silently reset its budget.
- MessageBuilder constructs canonical single-segment struct, text, data, and pointer-list messages.
  Callers provide schema layout information such as data-word counts and pointer slots.
- Packed codecs reject truncation and partial words; unpacking enforces a caller-selected output
  ceiling before allocating the expanded stream.
- RPC message types and readers cover Levels 0 and 1 of the two-party protocol with canonical
  unpacked single-segment encoding. They do not schedule calls, manage vats, or open connections.

## Trust boundaries

The manifest is `caps: []`: pure Blood, no FFI, no I/O, and no runtime package dependencies.
`verify` is a test-only dependency. Untrusted buffers require explicit limits; successful framing
alone is not proof that every subsequently traversed pointer is within budget.

Builders are not a `.capnp` parser or generated-code replacement. RPC codecs preserve the protocol
wire model but do not authenticate peers or turn capability table indices into live object references.

## Inspect and test

```sh
blood map pkg/capnp/ --sig
blood show capnp.MessageReader capnp.MessageBuilder capnp.encode_message
blood test pkg/capnp/
```
