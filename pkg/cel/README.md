# cel

> Status: normative

Bounded Common Expression Language lexer, parser, and evaluator over an owned, deterministic value
model. Applications provide activation bindings explicitly; evaluation has no ambient host access.

## Scope

- The parser handles CEL literals, operators, selection, indexing, calls, collections, and the
  standard comprehension macros. Parsed expressions use a flat index-based arena rather than
  recursively owned syntax nodes.
- Runtime values cover null, booleans, signed and unsigned integers, doubles, strings, bytes,
  lists, maps, type values, protobuf Duration, and protobuf Timestamp.
- Evaluation includes short-circuit logic, equality and ordering, arithmetic, field/index access,
  conversions, string and collection operations, regular expressions through `regex`, and time
  helpers. Unknown names, failed overloads, overflow, and invalid operations return closed errors.
- Env contains caller-supplied named values. Later bindings shadow earlier bindings, and map storage
  is deterministic rather than dependent on attacker-controlled hash iteration.

This package is an interpreter, not a separate static CEL type checker, protobuf descriptor bridge,
or general host-function registry. It does not evaluate expressions by reading process state.

## Trust boundaries

The manifest is `caps: []`, with no FFI or I/O. Its sole package dependency is `regex`, granted
`caps: []`. EvalOptions bounds source/output bytes, syntax depth, and evaluation steps; structural
value visits and collection growth are charged rather than allowed to expand without a ceiling.

Limits are part of every parse/evaluate call, so embedders must select values appropriate for their
input and activation sizes. Resource bounds and deterministic values do not make an expression
semantically trusted: authorization decisions remain the embedding application's responsibility.

## Inspect and test

```sh
blood map pkg/cel/ --sig
blood show cel.parse cel.eval cel.evaluate cel.EvalOptions
blood test pkg/cel/
```
