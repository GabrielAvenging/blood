# proto.upb

> Status: normative

Dynamic, descriptor-driven Protobuf wire runtime with upb-style compact MiniTables, arena-backed
messages, fasttable dispatch, and one-pass reverse encoding. It complements `proto`: that package
is the canonical typed wire reader/writer for generated codecs, while this package owns dynamic
message slots and runtime descriptors.

## Scope and representation

- MiniTables normalize field representation and feature flags before wire dispatch. A registry
  links submessages by integer IDs, avoiding pointer-linked descriptor graphs.
- Messages cover presence, oneofs, repeated values, maps, required-field checks, and unknown spans.
- Fasttable entries accelerate representable tags; collisions and unsupported shapes use the
  general MiniTable walker rather than changing decoding behavior.
- StringRef distinguishes input-aliased, arena, and owned storage. Reverse encoding uses BackAlloc
  without a size pre-pass, with optional deterministic map ordering and length-prefix output.

This is not a `.proto` parser, code generator, CodedStream implementation, or replacement for
generated message structs. Callers construct normalized descriptors and choose decode/encode policy.

## Trust boundaries

The manifest is `caps: []` with no dependencies: pure Blood, no FFI, and no operating-system I/O.
Decoding enforces depth and malformed-input checks; status is returned rather than trapping.

Aliasing is opt-in through `DecodeOptions.alias_string`. The complete input must outlive every
aliased string and unknown-field span, including values decoded before a later error. Without
aliasing, payloads use arena or owned storage. DecodeResult retains the message and arena on error,
and successfully decoded fields can remain present, so callers must check status before use.

## Inspect and test

```sh
blood map pkg/proto/upb/ --sig
blood show proto.upb.decode proto.upb.encode proto.upb.DecodeOptions
blood test pkg/proto/upb/
```
