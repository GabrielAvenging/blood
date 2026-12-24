# The Blood Lexicon

One meaning, one word. One word, one promise.

With `["Ada", "Bo", "Cam", "Dee"]` and `i = 1`, `remove` keeps order:

```blood
let gone = names.remove(i)?
```

That leaves Ada, Cam, Dee. `swap_remove` skips the shift:

```blood
let gone = names.swap_remove(i)?
```

That leaves Ada, Dee, Cam. Both return Bo; the extra word signals giving up order. Start with the plain verb and name only what differs.

## 1. Core Laws

> **Target state vs. live APIs:** *(target)* marks where `std/` and `pkg/` are going, not what compiles today. The [clean-up table](#clean-up-first) pairs today's names with the planned ones. Until a row lands, call today's name, and in the Blood compiler repo follow `docs/blood-style.md`. Check a name with `blood map` before you call it.

Blood's domain vocabulary is open. Its operation vocabulary is closed. Introduce `Handshake`, `Glyph`, or `Invoice` freely. Do not invent another word for retrieving, converting, or consuming one.

1. **The path is the first word.** Qualification is mandatory. Write `csv.parse_row`, `sql.Error`, and `tls.Handshake.client`. Never repeat information the namespace already supplies.
2. **The verb predicts ownership.** A dot call doesn't show whether it borrows, copies, changes, or consumes its receiver, so the verb has to. Where one verb does more than one of these, like `close`, [§5](#lifecycle-promises) names the exceptions.
3. **The signature declares failure and effects.** `fails` and `needs` carry those promises. Never add `_exn`, `_async`, `io_`, or a generic `try_` to repeat them.
4. **Name only the difference.** Give the type's default the shortest name (`Vec.remove` keeps order, `swap_remove` is O(1); `Map`/`Set.remove` swaps the last entry in O(1), `shift_remove` keeps order). Distinguish other variants with ordered modifiers: `read_u32`, `read_u32_le`, `read_u32_le_into`.

Name tuned kernels by their behavior. Keep public APIs free of `_fast`. When tuning obscures the operation, use the file header in `docs/blood-style.md` (Tuned kernels).

## 2. Packages, Folders, Files & Errors

**A folder is its own package and namespace only at real capability, FFI, or optional-dependency boundaries.** Plain subfolders inside a package stay in the parent package and keep its `namespace`; `docs/blood-style.md` (Packages, folders, and files) is the single authority for folder splits, breadth, file size, and `internal/` policy.

| Item | Rule | Example |
|---|---|---|
| Library folder | `snake_case`; names the package | `noise/` → `noise` |
| Child package | Nested folder with its own `package.blood` | `tls/io/` → `tls.io` |
| Plain subfolder | No `package.blood` | `tls/x509/` stays `tls` |
| Source file | `snake_case`; does not add a namespace; `foo.blood` beside `foo/` is a standard facade | `basis.blood` |
| Test file | Plural `*_tests.blood` beside the source | `basis_tests.blood` |
| Test batch | Always `"tests"` | `Batch "tests"` |
| Apps and tools | `kebab-case` | `blood-fmt`, `image-probe` |
| Types and variants | `UpperCamel` | `Handshake`, `.NotFound` |
| Functions, methods, fields | `snake_case` | `read_exact`, `byte_count` |
| Constants | `SCREAMING_SNAKE_CASE` | `MAX_NESTING_DEPTH` |
| Main package contract error | `Error` | `sql.Error` |
| Error belonging to one type | `Owner.Error` | see [Companion names](#companion-names) |
| Secondary operation error with no owning type | `FooError` | `toml.EditError` |

**Remove redundant prefixes, not exact nouns.**

| Avoid | Write |
|---|---|
| `noise.NoiseBasis` | `noise.Basis` |
| `tls.TlsError` | `tls.Error` |
| `csv.parse_csv` | `csv.parse_row` |
| `tls.hs_client` | `tls.Handshake.client` |
| `image.Value` when the thing is an image | `image.Image` |
| `http.SafeHtml` *(redundant `Safe`)* | bare `Html` + `raw_trusted` *(target)* |

An error variant names the condition: `.Closed`, `.Timeout`, `.InvalidHeader`. Never `.ClosedError`. Always spell out `Error` on error type names, never `*Err` (`.Err` is only for `Result`). Use a flat `enum Error` when variants share no metadata; otherwise use `struct Error` starting with `kind: Error.Kind` plus whichever standard fields apply, in order (`at`, `line`, `column`, `message`), unifying `ErrorKind` and codec `Fault` *(locked target)*.

### Companion names

A companion is a declaration that belongs to one other type. Name a new companion `Owner.Companion`,
with one more dot per nesting level; type, layer, and service names are `UpperCamelCase`, while
functions, fields, and constants keep their own case (`Timebase.new`). Never concatenate the owner
into the leaf (`OwnerError`, `ParticleSoAView`). Sample subordinate names are `Tree.Iter<T>`, `Token.Kind`,
`Error.Kind`, `Client.Request`, `Client.Config`, `Query.Builder`, and `Parse.Options`. Segment case shows structure: `http.Client.Request` lives in `package http` under `Client` (avoiding `http.client.Client`); lowercase `http.client.Request` is a separate child namespace or package. This applies to `struct`, `enum`, `layer`, and companion `service` declarations (`std.sys.Signals.TestControl`), and a `trait` may own companions (live: `fn Trait.helper<I: Trait>`; *(target)* types such as `{Trait}.Attrs`). Refinements and functions never own companions; layers never own companion types (test and capture layers may carry control helper functions, such as `std.sys.Signals.Test.inject`). Never invent a dummy owner type solely to group unrelated names (generated protocol owners `struct {T}.{Protocol} {}` below group one derive's related outputs). Top-level services keep their own name; implementations follow [Service layer names](#service-layer-names). Package contracts (`sql.Error`, `csv.Options`, `http.Config`)
keep bare names in new and existing packages, as do typed identifiers (`TyId`, `ArgId`, `DefId`,
`NodeId`). A companion must not reuse an owner's enum variant name (`Owner.Variant`), or it shadows qualified variant lookup.

Generated companions follow the same form. `@deriver` outputs of kind `fn`, `struct`, `enum`, `layer`
and `impl` may declare dotted patterns (`{T}.Companion`); `const` stays single-segment. A `@deriver` may
target a service (its `{op}` patterns expand per operation), but `service` is not an output kind. Live
examples: `@derive(sql.Table)` emits `User.Cols`, `@derive(sql.Params)` emits `PairParams.Slots`, and
`@derive(http.Api)` emits `ApiTodos.Routes`, `ApiTodos.Route`, `ApiTodos.Url` and `layer ApiTodos.App` today *(target: nested under `ApiTodos.Http.*` below)*.
Generated adapters use the derive target (`ApiTodos`) as owner even though they implement another service (`http.App`). `@derive(std.SoA)` emits `Particle.SoA`, `Particle.SoA.View`, `Particle.SoA.Ref` and `Particle.SoA.Iter`.

### Derive and attribute naming

Locked target for `@derive` and `service` DSLs (existing derives migrate without shims; `@http.get` and `@std.Json` show the live split until multi-owner field attributes land):

- **Tag casing:** `UpperCamel` for the derived trait itself (`@std.Json`, `@sql.Table`, `@cli.Command`, `@http.Api`, `@mcp.Api`). Lowercase `snake_case` for verb, member, and parameter tags whenever a member is its own part (`@http.get`, `@http.header`, `@mcp.tool`, `@sql.column` shared across `Table`/`Row`/`Patch`, `@cli.arg`, `@config.key`). Reuse the capital trait tag for format-only derives with no separate part (`@std.Json`, `@std.Name`, `@http.Query`).
- **Shared keys:** `name:` (first positional argument where unambiguous, e.g. `@sql.Table("users")`, `@sql.column("email_addr")`, `@std.Name("GET")`), `case:` and `field_case:` with enum variants such as `.CamelCase` (replacing `rename_all` / `rename_all_fields`), `description:` defaulting to `///` doc comments (replacing `help` / `about` / `summary`), `alias:`, `skip`, bare boolean flags, and bare `@std.Default` on enum variants. Keep `short:`/`long:` for CLI flags and `env:` for environment variables.
- **Schema structs:** name attribute-schema structs `{Trait}.Attrs` (e.g. `std.Json.Attrs`, `sql.Table.Attrs`, `http.Api.Attrs`), replacing `<Trait>Attrs` and `std.json.Attrs`.
- **Stacked service derives:** nest every protocol derive's generated companions under `{T}.{Protocol}.*` with an emitted owner `struct {T}.{Protocol} {}` (preserving visibility on `priv` services): `Todos.Http.{App,Client,Routes,Route,Url,handle,contract}`, `Todos.Mcp.{App,Client,tools,handle}`. Multiple protocol derives then stack on one `service` with zero collisions.

## 3. Ownership & Conversion Matrix

| Form | Promise | Example |
|---|---|---|
| `as_*` | Borrow → view; O(1), allocation-free, infallible | `body.as_bytes()` |
| `as_*_mut` | Exclusive borrow → mutable view | `buf.as_slice_mut()` |
| `to_*` | Borrow → independent owned representation; copy or allocate | `buf.to_str()?` |
| `into_*` | Move → owned representation; reuse existing storage | `buf.into_str()?` |
| `from_*` | Construct from typed inputs; may validate | `Packet.from_parts(h, body)` |
| `of_*` | Forbidden *(target)*; use `from_*` | `Color.from_rgb(r, g, b)` |
| `parse` | Text grammar → value | `csv.parse_row(text)` |
| `format` | Value → grammatical text | `date.format(d)` |
| `decode` | Encoded bytes → value | `png.decode(bytes)` |
| `encode` | Value → encoded bytes | `png.encode(img)` |
| `clone` | Explicit independent copy of the exact same type | `xs.clone()` |
| `cloned` | Turn `Option<view T>` (or iterator) into owned `T` *(target)* | `m.get(k).cloned()` |
| `to_owned` | Materialize a view as its owned counterpart | `part.to_owned()` |

If a type can borrow for free, expose `as_*` alone with no `to_*` twin; callers chain `.to_owned()` to copy. If it must copy, validate UTF-8, or unescape, expose `to_*` instead. For `std.bytes.Bytes` or `Vec<u8>`, `buf.to_str()?` copies and keeps `buf`; `buf.into_str()?` consumes `buf` and reuses storage (dropping reserved storage on `""`). `clone()` preserves the exact type (`Option<view str>` stays borrowed); `cloned()` owns the inner view (`Option<str>`).

`to_*`, `into_*`, and `from_*` may declare `fails`. Never introduce `try_from_*` merely for validation. A failed consuming conversion that must preserve its input returns a `Result` containing that input.

| Suffix | Rule |
|---|---|
| `_view` | Forbidden *(target)*. Borrowing is the default for projections and slices. |
| `_cloned` | Forbidden on operation names *(target)*. Use `.clone()` or `.cloned()`. |
| `_owned` | Forbidden on operation names *(target)*. Use `.to_owned()` explicitly. |

Today `m.get_view(k)` lends you the value, and `m.get_cloned(k)` makes you a copy. *(target)* Lending needs no extra word, so the copy is the call that stands out: `m.get(k)`, `m.get(k).cloned()`.

Reserve `pack` and `unpack` for `bind.Pack`. Ordinary codecs use `encode` and `decode`.

## 4. Mutating vs. Non-Mutating Grammar

**Imperatives edit in place. Participles return transformed values. `with_` returns a configured value.**

| In place (`mut self`) | Returns a value | Meaning |
|---|---|---|
| `sort()` | `sorted()` *(target)* | Reorder |
| `reverse()` | `reversed()` *(target)* | Reverse order |
| `trim()` *(target)* | `trimmed()` *(target)* | Strip boundaries |
| `dedup()` | `deduped()` *(target)* | Remove duplicates |
| `push(x)` | `with_item(x)` on a builder *(target)* | Add one item |
| `append_move(move xs)` | `concat(a, b)` | Combine sequences |
| `set_timeout(t)` | `with_timeout(t)` | Replace a property |

A transformation may borrow or consume, but never silently clone. To keep both versions today, write `let ranked = xs.clone()`, then `ranked.sort()`; that becomes `xs.clone().sorted()` *(target)*.

For new APIs, a configuration step `with_*` on a `Copy` type borrows its receiver, so the base stays
reusable for branches; on a non-`Copy` owning type the receiver is `move`. For a one-field change from
a reusable base use record spread (`..base`), and keep ordinary records where they are simpler.
In-place updates take `mut` and may return `()`; use them for accumulated state and loops (`Vec.push`,
`Map.insert`) rather than writing `x = x.with_*`. Property getters are bare nouns: `timeout()`, not
`get_timeout()`. A `with_*` call that takes a callback or has no receiver is not automatically a
configuration step, and a callback alone does not settle ownership or scope.

### Removal and reset

| Verb | Removes | Leaves behind |
|---|---|---|
| `take()` | Occupied slot's value | Vacant slot |
| `pop()` | End element | Shorter collection |
| `remove(k)` | Keyed or indexed element | Remaining elements |
| `drain()` | Elements yielded through an iterator | Retained capacity |
| `clear()` | All contents | Capacity and configuration |
| `reset()` | Accumulated operational state | Initial reusable state |
| `wipe()` | Secret material, securely zeroed | Consumed secret |

Use `insert` for keyed or positional insertion. Reserve `add` for arithmetic. Never silently discard linear elements.

## 5. Lifecycle & Resource Matrix

Every linear handle has a named acquisition and a consuming terminal operation.

| Kind | Acquire or construct | Use or advance | Complete or release |
|---|---|---|---|
| Pure value | `new`, `empty`, `default`, `from_*` | Ordinary methods | Scope drop |
| Builder | `builder`, `new` | `set_*`, `with_*` | `finish` |
| Incremental codec or hasher | `new` | `feed`, `step` (`std.crypto` uses `update` today) | `finish` |
| File or store | `open` | `read`, `write`, `flush` | `close`, `abort` |
| Client connection | `connect` | `send`, `recv` | `close` |
| Server | `bind`, `listen` | `accept` | `shutdown` |
| Managed component | `start` | Component operations | `stop`, `shutdown` |
| Lease or lock | `acquire` | Borrowed use | `release` |
| Secret | `generate`, `from_*` | Restricted access | `wipe` |
| Transaction | `begin` | `query`, `exec` | `commit`, `rollback` |
| Iterator | `iter`, `iter_mut`, `into_iter` | `next` | Scope drop |
| `std.sync.Channel` | `new`, `unbounded` | `send`, `recv`, `try_send`, `try_recv`; `close` (shared borrow) | `release`, `close_drain`, `into_vec` (each consumes `move ch`) |
| `std.tasks.CancelSource` | `new`, `share` | `cancel` (shared borrow), `token` (borrowed) | `close(move s)` |
| `std.tasks.Task` | `fork { .. }` | `id` | `join`, `join_ok`, or `cancel` (all consume; `cancel` needs a discardable result and is not `abort`) |
| Process (`std.sys.IoChild`) | `std.sys.spawn_io` | `read_*`, `write_*`, `try_wait`, `wait_within` | `wait`, `close`, `close_exit`, `abort`, `detach` (each consumes) |
| Cache | `new` | `get`, `insert`, `evict` | `clear` or scope drop |

### Lifecycle promises

| Verb | Exact meaning |
|---|---|
| `new` | Construct from required inputs; no hidden I/O |
| `empty` | Explicit empty value when distinct from ordinary construction |
| `default` | Construct with documented policy defaults |
| `of` | Bare constructor for the set or flags holding exactly `x` (`std.Flags8.of`, `std.sys.Interest.of`, `std.sys.ReadySet.of`). `of_*` stays banned; use `from_bits`, not `from_bits_checked` (safety-slot words are `unchecked`/`raw`). |
| `flush` | Publish buffered output; remain usable |
| `finish` | Consume a computation and return its product. Several live exceptions don't consume: `csv.StreamReader.finish(mut r)` only marks end-of-stream |
| `close` | Gracefully end an I/O handle; may fail. Most consume the handle (`grpc.Channel.close(move ch)`). Live exceptions: `std.sync.Channel.close(ch)` borrows so the owner can drain; `pool.Pool.close(mut p)` returns idle/retired resources while leases finish |
| `std.sync.Channel.release(move ch)` | Consumes, closes, and drops queued items; for linear payloads use `close_drain(move ch, drop_item)` or `into_vec(move ch)` |
| `shutdown` | Stop intake, drain outstanding work, then close |
| `abort` | Abandon immediately without completing work |
| `cancel` | Request interruption without waiting: `Task.cancel(move t)` consumes the task handle and the scope exit waits for it; `CancelSource.cancel(s)` is an idempotent shared borrow that marks and wakes waiters; `CancelSource.close(move s)` releases a handle without cancelling |
| `release` | Drop an owned handle or reference; the last one returns the resource to its owner or tears it down, disposing of any contents it owns |

A terminal operation must discharge linear ownership even on failure, or explicitly return the live handle. `defer` changes when consumption happens, not what it means.

## 6. Lookup, Failure & Absence Matrix

**Routine absence is data. A broken requirement is failure. A broken invariant is a bug.**

| Form | Result | Contract |
|---|---|---|
| `xs[i]` | View | Caller proves bounds; traps otherwise |
| `xs.at(i)` | View, `fails { OutOfBounds }` *(target)* | Checked positional access |
| `m.get(k)` | `Option<view V>` *(target)* | Direct key or ID lookup |
| `m.get_mut(k)` | Optional mutable view *(target)* | Exclusive lookup |
| `xs.find(p)` | Optional match | Search by predicate |
| `data.find_byte(b)` | Optional offset *(target)* | Search by byte |
| `slot.take()` | `Option<T>` | Extract owned slot contents |
| `m.remove(k)` | `Option<V>` | Extract owned keyed value |
| `m.require(k)` | View, `fails { NotFound }` *(target)* | Required lookup |
| `opt.expect(msg)` | Value or trap *(target)* | Assert a developer invariant |
| `dns.lookup(name)` | Optional result; may fail *(target)* | External resolution |
| `try_recv()` | Immediate attempt | Never wait, block, or grow |

`get`, `find`, `pop`, and `next` treat absence as normal *(target for `get`, `find`, and `pop`)*. Never return a sentinel index, invented default, or hidden clone.

Today `Vec.find` returns `.None`, `std.text.find`/`Map.find` fail `NotFound`, and `std.bytes.find` returns the end offset.

### Absence and fallback

| Form | Rule |
|---|---|
| `_opt` | Forbidden *(target)*. Optionality belongs to the contract; conditional setters that skip `.None` use `*_if_some`. |
| `_or` | No operation-specific variants. Use `Option.unwrap_or(value)` for eager defaults. |
| `_or_else` | Use `Option.unwrap_or_else(f)` for lazy defaults. |
| `??` | Supply a fallback for a failing expression: `m.get(k) ?? fallback` today, `m.require(k) ?? fallback` *(target)*. |
| `try_*` | Reserve for immediate attempts that never block or grow/allocate (`try_with`, `try_send`, `try_recv`, `Vec.try_push`). Today `Vec.try_pop` returns `Option`. |
| `_strict` | Fallible twin of an already-safe, fail-closed default (never `try_*` or `_checked`; omit when no fail-closed twin exists). |

A failed `try_send` must preserve an unsent owned payload. Never use `try_parse` merely because parsing can fail.

### Predicates and measurements

| Form | Question |
|---|---|
| `contains(x)` | Is this element or key present? |
| `has_body()` | Is this named part present? |
| `is_open()` | Is the receiver in this state? |
| `len()` | How many logical elements? O(1). |
| `count()` | How many elements after computation or filtering? |
| `size()` | How many bytes? |
| `capacity()` | Reserved element slots *(target; renames `cap()`)* |
| `is_empty()` | Is `len() == 0`? |

## 7. Noun & Suffix Taxonomy

Choose nouns by responsibility, not implementation.

| Noun | Exclusive meaning |
|---|---|
| `Error` | Typed, recoverable failure |
| `Fault` | Structured underlying malfunction or broken invariant |
| `Issue` | Diagnostic collected alongside other findings |
| `Warning` | Nonfatal diagnostic severity, preferably `.Warning` |
| `Options` | Defaulted, per-call choices |
| `Config` | Long-lived operational settings |
| `Spec` | Declarative description of what to create |
| `Params` | Bundle of required inputs |
| `Context` | Explicit request-scoped information; never hidden services |
| `State` | Evolving operational data |
| `Handle` | Opaque resource token, usually linear |
| `Service` | Capability contract; use a bare noun such as `Clock` |
| `Layer` | Capability implementation or wiring, such as `Clock.Fixed` |

Ambient capabilities belong in `needs`, not `Context`. Prefer `service Fs` over `service FsService`. Use full names by default unless strong prior art or ubiquity applies (`len`, `id`, `fd`, `--json`); never write `Opts`, `Cfg`, `Ctx`, or `*Ctrl`.

A noun belonging to one type takes `Owner.<Noun>` ([Companion names](#companion-names)).

| Noun | Exclusive meaning |
|---|---|
| `Reader` / `Writer` | Sequential input / output |
| `Decoder` / `Encoder` | Stateful conversion between encoded bytes and values |
| `Parser` | Stateful interpretation of text grammar |
| `Builder` | Staged construction ending in `finish()` |
| `Cursor` | Movable position within existing data |
| `Iter` | Local pull-based traversal |
| `Stream` | Effectful incremental production |
| `Span` | Source coordinates without the underlying data |
| `Range` | Half-open interval `lo..hi` |
| `Slice` | Borrowed contiguous elements |
| `Id` | Opaque identity; no arithmetic |
| `Key` | Associative lookup token |
| `Index` | Zero-based element position |
| `Offset` | Byte displacement from an origin |
| `Count` | Discrete quantity |
| `Kind` | Categorical discriminator without payload |

### Service layer names

Ordinary service implementations use the dotted `Service.Impl` form, both parts `UpperCamelCase`, with the service's name as the first part (`std.sys.Clock.Fixed`, `std.sys.Stdio.Null`, `std.sys.Dns.Memory`, `http.Client.Live`). Wrappers follow the same rule (`S.Wrap`). Generated adapters instead keep their derive target as owner ([Companion names](#companion-names)).

- `.Live` — the production implementation backed by real resources (e.g. OS/network).
- `.Memory` — the in-memory implementation.
- Other suffixes name behavior: `.None` (no-op default), `.Denied` (actively refuses, e.g. `std.sys.Caps.Denied`), `.TestControl` (test hook), `.Fixed`, `.Test`, `.Sim`, `.Null`, `.Empty`, `.Stub`, `.Retry`.

A bundle such as `std.sys.Host` groups layers under one name; provide a single-service layer bare (`provide { std.sys.Clock.Fixed }`).

## 8. Canonical Modifier Word-Order

Every operation follows one fixed grammar. Omit unused slots.

```text
[try_] verb [_selector] [_object] [_representation] [_encoding]
           [_position] [_strategy] [_safety] [_mode]
```

| Slot | Examples |
|---|---|
| Attempt | `try_` |
| Verb | `read`, `find`, `get`, `as`, `sort` |
| Selector | `first`, `last`, `next`, `all` |
| Object | `header`, `byte`, `line` |
| Representation | `u32`, `str`, `bytes` |
| Encoding | `le`, `be`, `utf8`, `hex` |
| Position | `at`, `from`, `until`, `in` |
| Strategy | `by`, `by_key`, `with` |
| Safety | `unchecked`, `raw` |
| Mode | `mut`, `into` |

`into_` consumes the receiver. `_into` writes into a caller-supplied destination.

| Before | After |
|---|---|
| `read_into_u32_le` | `read_u32_le_into` |
| `read_at_u32_le` | `read_u32_le_at` |
| `get_mut_header` | `get_header_mut` |
| `as_mut_bytes` | `as_bytes_mut` |
| `find_byte_last_from` | `find_last_byte_from` |
| `sorted_key_by` | `sorted_by_key` |
| `get_header_mut_unchecked` | `get_header_unchecked_mut` |
| `read_try_into_u32_be` | `try_read_u32_be_into` |

## 9. Cleanup & Compiler Lints

### Clean up first

| # | Today | Planned | Promise it keeps |
|---|---|---|---|
| 1 | `Map.get`, `Vec.get`, and `Vec.pop` fail `NotFound`; `Arena.get` and `Vec.try_pop` return `Option` | `get` returns an optional view, `pop` an `Option`; required access becomes `require` | Routine absence is data. |
| 2 | `get_view(k)`, `get_cloned(k)`, and `Map.lookup(k)`, which clones without saying so | `get(k)` and `get(k).cloned()`; delete `Map.lookup` | A copy shows in the call. |
| 3 | `find_byte_opt(x)` returns `Option`; `find_byte(from, to, x)` returns `to` on a miss | One optional `find_byte` | No sentinels. |
| 4 | `hs_`, `pool_`, `buf_`, `der_` recreate namespaces | Operations on their packages or receiver types | The path is the first word. |
| 5 | `s.trim()` copies; `bytes.view_span`, `std.bytes.of_str`, bare `active()` | `trimmed()`, `slice_in(span)`, `from_*`, `is_active()` | The word says what you get. |
| 6 | Copying `as_str` (6 byte-backed + 3 enum labels), `as_str_view` | Rename to `to_str`; borrow `as_str` on `json.Value`/`msgpack.Value` (and proven UTF-8 once `[u8] -> view str` lands) | `as_*` borrows only. |
| 7 | `std.json.Bad`, `cap()`, 6 `Vec.*_linear` wrappers, 5 public `*Ctx`, flat `ClientRequest`/`ErrorKind`/`Fault` | `std.json.Error`, `capacity()`, ordinary `Vec` methods, `*Context`, `Client.Request`, `Error { kind: Error.Kind, .. }` | One canonical shape. |
| 8 | `Safe*` prefixes, `<Trait>Attrs` / `std.json.Attrs`, `rename`/`rename_all`/`text`/`help`/`summary`, bare `http.Api` outputs, `std.Pinned` | Bare safe names + `raw_trusted`, `{Trait}.Attrs`, `name`/`case`/`description`, `{T}.{Protocol}.*`, `@thread_pinned` | Safety by default; one DSL shape. |

Update `docs/blood-style.md` alongside these APIs so examples teach the same rules as the compiler.

### Add to `compiler/lint/`

| # | Lint | Reject |
|---|---|---|
| 1 | `lex_stutter` | *(Types/errors shipped as `LexStutterError` + `LexStutterType`)*; still add function/receiver prefix checks |
| 2 | `lex_ownership` | Conversion, mutation, and transformation names that contradict receiver or result ownership |
| 3 | `lex_lookup` | Inconsistent absence contracts, sentinel searches, hidden clones, `_opt`, and generic `try_` |
| 4 | `lex_lifecycle` | Non-consuming terminal operations and undisposed linear handles on failure paths |
| 5 | `lex_vocabulary` | Forbidden synonyms, incorrect predicate names, redundant getters, and inverted modifier slots |

Maintain one vocabulary table for diagnostics, documentation, and automatic fixes. Check signatures mechanically where possible.

## 10. Enforcement

Eleven rules run in `blood lint` (`compiler/lint/std_naming.blood`), skipping `blood`/`blood.*`: warnings (`lex_stutter_error`, `derive_output_concat`) and advice (`banned_knob_name`, `error_other_variant`, `multi_letter_generic`, `endian_suffix_missing`, `retired_std_alias`, `lex_stutter_type`, `lex_banned_suffix`, `lex_of_prefix`, `lex_make_constructor`). Today they check public items in non-test `std/` and `pkg/`; `{"lexicon": true}` in `blood-lint.json` opts a repo into ten of them across all paths (`multi_letter_generic` stays non-test `std/`). Suppress by code via `"allow"`. Locked direction: keep `lexicon` a 1-line opt-in preset (on in this repo and companions), bugs on by default, package-shared declarative rule packs via `package.blood`, and retire `Advice` plus hardcoded path gates once a Git merge-tip diff replaces shrinking debt ratchets (see `docs/blood-style.md`).
