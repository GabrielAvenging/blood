# proto.io

> Status: normative

C++-style Protobuf stream, coded-wire, rope, and arena building blocks implemented in pure Blood.
Despite the name, this package performs no operating-system I/O. `proto` remains the canonical
typed field reader/writer; `proto.io` owns buffering, segmentation, stream limits, and allocation
strategies used around wire codecs.

## Scope

- ZeroCopyInputStream and ZeroCopyOutputStream define chunk borrow/commit contracts. Array and
  Slice input, limiting and concatenating adaptors, copying-source adaptors, and gzip/zlib streams
  implement the same in-memory boundaries.
- CodedInputStream reads flat slices directly or drains chunked input once under an explicit byte
  ceiling. CodedOutputStream targets flat storage, growable bytes, or segmented rope output.
- RopeOutputStream preserves owned segments and can transfer an owned Vec payload without copying.
  Aliasing is explicit; flattening is a separate operation for consumers requiring contiguous bytes.
- ProtoArena uses checked offset spans rather than exposed pointers. ArenaString distinguishes
  default, heap, fixed-arena, and mutable-arena storage. TypedArena supplies stable numeric IDs.

## Trust boundaries

The manifest is `caps: []` with no dependencies: no FFI, sockets, files, or ambient host services.
Stream construction, raw reads, output writes, and arena resolution report bounded failures.

Input chunks borrow their stream until the next operation. Rope aliasing does not make borrowed
input immortal: prefer transferring an owned Vec when a segment must own its payload. Arenas are
single-threaded, and reset invalidates earlier spans and typed IDs; do not retain views across it.
Coded stream byte and recursion limits are caller policy, not substitutes for message-schema checks.

This package does not parse `.proto`, generate messages, or implement dynamic MiniTable semantics.

## Inspect and test

```sh
blood map pkg/proto/io/ --sig
blood show proto.io.CodedInputStream proto.io.RopeOutputStream proto.io.ProtoArena
blood test pkg/proto/io/
```
