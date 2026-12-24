# How the Blood compiler writes Blood

```blood
namespace hello
pub fn main() needs { std.sys.Stdio } fails { std.sys.IoError } {
    std.sys.Stdio.write_out("hello, world\n")?
}
```

Read the signature first. This program uses standard I/O, and it can fail with an I/O error. The `?` shows where.

Blood leaves out what the compiler already knows, like a type the context fixes or which `Stdio` to use. The words that stay tell the reader something: `mut` lets a call change a value, `move` takes it, `.clone()` copies it, and `?` passes a failure up. Cut the words that say nothing, and never hide a copy or a failure.

This loop says how to fill a list:

```blood
let names: Vec<str> = []
for entry in entries {
    if entry.ok {
        names.push(entry.name.clone())
    }
}
```

This says what is in it:

```blood
let names = [entry.name.clone() for entry in entries if entry.ok]
```

The `.clone()` stays. Each name belongs to the new list, and the copy is worth seeing.

A dot call drops the mark on its receiver: `names.sort()` edits `names`, and only the verb says so. The [Blood Lexicon](lexicon.md) shows how to choose a verb that does.

[language.md](../skills/blood/references/language.md) has the language rules, [traps.md](../skills/blood/references/traps.md) lists refusals, and [blood-defaults.md](blood-defaults.md) covers tradeoffs. File a GitHub `pain` issue before working around a gap. **Pre-alpha, zero back-compat:** no shims, legacy wrappers, or `@deprecated`; delete the old path and retarget callers, tests, and docs in the same change (the rename tool migrates callers). A few legacy surface spellings (`namespace foo;`, `.len`, `Option.Some { value: }`, and `@target(os = "...")`) remain accepted for now without a lint rule yet (while `@budget(max_steps = ...)` is rejected as `old_syntax`); write the canonical form, and tools emit only the canonical form.

**Conventions map:** [everyday idioms](#5-everyday-idioms-prefer--avoid) · [folder layout](#packages-folders-and-files) · [visibility](#visibility) · [linting](#8-linting) · [build DSLs](#build-dsls-from-ordinary-functions) · [fluent configuration](#reusable-fluent-configuration) · [UI and TUI](guide/ui.md).

## Canonical surface

- **Variants:** `.Some(x)`/`.None` and `.Ok(v)`/`.Err(e)` when the type is known; otherwise qualify (`Option<u64>.None`, `Result<u64, E>.Err(e)`). Bare variants are refused as expressions; single-field named variants take positional arguments, multi-field ones keep braces (`.Note { tag: "ok", score: 1 }`), and unit variants take neither.
- **Patterns:** write leading-dot forms in `match`, `is`, and `let ... else` (`let .Some(x) = value else { return }`), with `|` between cases (`style is .Unified | .Context`); `catch` arms must name the error type explicitly (such as `Error.NotFound`), not a bare or leading-dot variant. Omit `{ .. }` when binding zero fields in `match`, `is`, and nested patterns (`.Check | .Load => .Admitted`, `.Query { cmd: .Defs | .Map } => .Admitted`); keep `..` on partial matches (`.Note { score, .. }`). Consuming matches still refuse silently dropping `linear` payloads. `is` binds tighter than `??`, so write `(a ?? .None) is .Some`. `pat if cond =>` guards are pure and read-only. Blood has no range or slice patterns, so use a guard (`n if n <= 9 =>`).
- **Closures:** trailing `xs.filter { x => x.ok }` and `retry() { refresh() }`; argument position `schedule({ => refresh() })`. Keep `A -> B` as the default for borrowed, non-escaping callbacks (pass them directly; never store a capturing closure in a local or field), and `fn(A) -> B` for capture-free code pointers (a non-capturing, non-failing literal with an expected `fn(...) -> ...` type may be stored); unannotated binders default to read borrows and inherit `mut` when expected, `move` stays explicit, and explicit `: T` stays immutable unless written `{ mut x: T => ... }` or `{ move x: T => ... }`.
- **Arrows and contracts:** omit `-> R` unless parenthesized (`{ (x: T) -> R => body }`). Arrow types are `A -> B` for one bare read-borrow parameter, with other parameter lists parenthesized (`() -> R`, `(A, B) -> R`, `(mut T) -> R`, `(move T) -> R`); contracts are `requires cond` and `ensures { r => cond }`.
- **Control headers:** parenthesize callbacks, their calls, and struct literals in `if`, `while`, `match`, and `for` headers (`if xs.any({ x => x > 0 })` or `if (xs.any { x => x > 0 })`). A loop you `assert` needs parentheses too: `assert (for x in xs { .. } else { true })`.
- **Ownership at calls:** `let i: u64 = 0` is mutable until borrowed; never write `let mut`. Parameters borrow unless marked `mut` (`f(mut x)`; a dot receiver supplies `mut`) or `move` (`f(move v)`). Returning or storing an owner from a borrow needs `move` or `.clone()`; borrowed `[T]`, `view`, and `str` do not keep their lender alive, and `.to_owned()` owns a view.
- **Omit what context fixes:** no trailing `;` (including `namespace hello`); omit `let` and `for` binder types, generic arguments, and numeric suffixes when context fixes them (`Map.new()`, `[]`, `x + 1`, `16_777_216`; keep `Vec.with_capacity<Line>(8)` when nothing else does, and `0u8` or `let gap: u8 = '?' - ' '` when a cue is ambiguous). Char literals take the slot's integer type (`','`, `'\n'`); there is no `b'x'`.
- **Values and prelude:** final expressions are values; bare `return` and `break` yield `()`, an empty block is `{}`, and discard blocks end `{ side_effect(); () }`. Write `s.len()`, not the field form `s.len`. Bare `@prelude` names resolve without `std.`; see [language.md](../skills/blood/references/language.md).

## 1. State a fact once; derive the rest

- **Derive, don't hand-write:** `@derive(Eq, Hash, Ord, Show, bind.Pack)`; `bind.Pack` is the one binary codec. Write a deriver (`@deriver(f)` with `quote { .. }`) for repeating families; manual `std.meta` builders remain for some plans.
- **Data is a `const` table**, not a hand switch (`SCALARS`, `BINOPS`, token kinds, intrinsics). One home per rule. Use `[T]` or `[T; N]` for constants, not `Vec<T>` or `buf<T>` *(target: static `Vec`/`buf` constants retire once static `const` origins land; `str` literals stay unchanged)*.
- **Schema carries format**: derive wire tags/projections where supported; byte readers/writers stay in `compiler/codec/`.

## 2. Make illegal states unrepresentable

This door can be open and locked at the same time:

```blood
pub struct Door { pub open: bool, pub locked: bool }
```

This one can't, so nobody has to check:

```blood
pub enum Door { Open, Closed, Locked }
```

- **One id type per arena:** [`TyId`](../compiler/ir/ty.blood)/[`LocalId`](../compiler/ir/id.blood) wrap `priv raw: u32`; index arenas by `Ordinal`, not bare ints. When a new ID excludes one sentinel (`0` or max), back it with `std.NonZeroU64` or `std.NonMaxU32` so `Option<Id>` keeps the same size.
- **Digests are `blood.Hash`**, never `[u8; 32]`/hex keys. **Enums for stages/modes/policies** (`FaultStage`, `CheckMode`), never `bool` flags; print text once.
- **Refined types for ranges/laws**, e.g. [`type std.text.Ascii = u8 where self < 128`](../std/text.blood).
- **Types carry proofs:** `Planned` is opaque, built only by `Planned.of`; after `if door is .Open`, don't match again.
- **Records for independent choices:** public fields with defaults; `ui.Insets { top: 8.0 }` for one side, [`ui.Insets.all(8.0)`](../pkg/ui/slab/slab.blood) for a common combination.
- **Seal construction** with `priv` fields/variants and a validating companion, e.g. [`Timebase.new`](../pkg/timeline/time.blood) rejects zero numerator/denominator and reduces. See [Visibility](#visibility).
- **Closed failure sets** (`fails { Rejected, Unsupported }`); fail closed naming `Feature` (never `Feature.Other`) via one constructor (`blood.check.gap(at, feature)`).

## 3. Effects at the edges

- **Keep transformations pure.** Pass inputs as parameters; keep file reads/cache writes at the boundary.
- **I/O behind services** wired by `provide` at entry or test (in-memory layers deterministic/cached; layers own `provide`-frame state). State preconditions with `requires lo <= hi`.
- **Wiring `main`:** the compiler does it when it can, which is why the hello program has no `provide`. A public binary `main` with no parameters, type parameters, or `@export` gets a service's `default` layer if that layer is stateless, takes no parameters or generics, can't fail, and fits the manifest's grants. All 15 `std.sys` host services (such as `std.sys.Stdio`) declare explicit `default` layers — there is no implicit machine-layer fallback ([entry_needs.blood](../compiler/query/stage/entry_needs.blood)). Tests and overrides name the layer: `provide { std.sys.Stdio.Null } { ... }`.
- **Layer names:** `Service.Impl`, such as `std.sys.Clock.Fixed` or `http.Client.Live` ([Service layer names](lexicon.md#service-layer-names)). Provide a single-service layer bare; bundles such as `std.sys.Host` group layers.
- **Stateful layers:** `layer S.Impl(params): S fails { .. } { let name: T = ...; defer ...; errdefer ... }` binds `let` steps in order on the `provide` frame (LIFO drop). A step's type is required, unlike a local `let`. Params are `view`/`move`, never `mut`; header `fails` bounds initialization; each `let`/`defer`/`errdefer` is one direct non-generic call (no block, nested call, or explicit type arguments); `errdefer` cannot fail; linear `let` state is consumed once. `Shared<Mutex<T>>` auto-releases at `provide` exit unless holding raw handles/`?Discard` (`defer helper(state)` drains). Details: [Services](../skills/blood/references/language.md#services).

## 4. Memory (Zero-RC, strict ownership)

- **Flat arenas indexed by typed ids:** one `Vec` per node kind, no `Vec<Self>`.
- **Loops:** `for x in xs` borrows, `for x in mut xs` edits in place, `for x in move xs` consumes a `Vec`.
- **`str`:** 24-byte owned value, up to 23 bytes inline (no heap/RC/COW). **Indexing** gives a view: `v[i].f = x` edits in place.
- **Cleanup:** `defer` runs unconditionally LIFO (return, `?`, `fail`, `break`, `continue`); `errdefer` on failure only (handle errors inside; jumps out are `jump_out_of_defer`).
- **Structural ownership:** `@derive(Copy)` copies bitwise, `linear struct`/`enum` consumed once, others affine. Plain `<T>` requires `Discard`; `?Discard` accepts linear; `struct`/`enum` headers carry no implicit `Discard`.
- **`@interior_mut`** only in `std`/compiler realms (one bare marker on non-`Copy` struct); apps use `std.sync`. **Thread-pinned types** (neither `Portable` nor `Shareable`) embed `priv _pin: std.Pinned` today; *(target)* write bare `@thread_pinned` on a `struct` or `enum` (retiring `std.Pinned` after a seed bump and keeping `@repr(transparent)` strictly single-field; a planned privileged `@crossing(...)` stays internal to `std`/compiler, plus `opaque_shared` for FFI packages on plain-scalar fields).
- **Hints/budgets:** `@inline` hints, `@inline(always)` forces, `@inline(never)` keeps hot out-of-line functions out of line (`noinline` without `cold`, keeping `align 64`), and `@cold` marks rare paths (never pair `@cold` with `@inline`; `@inline` on `@intrinsic` allowed, while `@cold`, `@inline(never)`, and `@target_feature` are refused). `@budget(max_steps: ..)` for compile-time code; runtime `@budget(max_heap_allocs: 0)`/`@budget(max_buffer_copies: 0)` trap allocation/copy—put runtime budgets on a private test helper wrapping the hot path.

## 5. Everyday idioms (Prefer → Avoid)

These are today's names. The Lexicon lists the [planned renames](lexicon.md#clean-up-first).

**Say it once.**

| Prefer | Avoid | Why |
|---|---|---|
| `if x is .Some(v) { use(v) }`, `while next() is .Some(v) { .. }` | `match x { .Some(v) => use(v), _ => () }` | One case reads as one question. |
| `for x in xs { .. }` | `for i in 0..xs.len() { .. xs[i] .. }` | The index is noise until you need it. |
| `for i in 1..=n { .. }` | `for i in 1..n + 1 { .. }` | `n + 1` can overflow. |
| `x += 1` | `x = x + 1` | One place, named once. |
| `s.trim()`, `a.eq(b)`, `b.slice(i, j)` on a `buf<T>` | `std.text.trim(s)`, `std.slice.eq(a, b)`, `std.buf.slice(b, i, j)` | The receiver says whose method it is. |
| `"$path at byte ${at + 1}"` | `s.push(path)`, `s.push(" at byte ")`, .. | You can read the message. |
| `let n = raw.to_u64()` | `raw.to_u64()` at each use | Convert once, at the edge. |

**Keep absence and failure in sight.**

| Prefer | Avoid | Why |
|---|---|---|
| `let v = opt?` | `let v = match opt { .Some(v) => v, .None => return .None }` | `?` passes absence up, too. |
| `m.get(k) ?? d` | `match m.get_cloned(k) { .Some(v) => v, .None => d }` | The fallback sits beside the call. Both versions clone on a hit. |
| `load(p) catch { NotFound {} => d, _ => ? }` | `load(p) catch { _ => d }` | Handle the miss you expected and pass on the rest. |
| `.Open => a, .Closed \| .Locked => b` | `.Open => a, _ => b` | Add a variant, and the compiler shows you every match to revisit. |
| `errdefer close(move h)` | `try { .. } catch { e => { close(move h); fail e } }` | The cleanup sits beside the open. |

**Copy only when you mean to.**

| Prefer | Avoid | Why |
|---|---|---|
| `v[i..j]`, `bytes.view_span(span)` | `v.slice(i, j)`, just to read | `Vec.slice` copies the items. |
| `m.get_view(k)` | `(try m.get(k)).ok()` | For a read, borrow the value. Both calls report a miss with `.None`. |
| `m.get_view_str(part)` | `m.get_view(part.to_owned())` | The `_str` lookups accept a `view str` directly. |
| `if move x is .Some(v) { keep(move v) }`, `match move x { .. }` | `if x is .Some(v) { keep(v.clone()) }` | You own `x`, so hand the payload on. |
| `std.mem.take(mut v[i].notes)`, `std.mem.replace(mut x, move y)` | `v[i].notes.clone()`, then `v[i].notes = []` | The storage moves out, and nothing is copied. |
| `b.to_str()?` | `b.to_str()?.clone()` | The string is already yours. |
| `std.bytes.validate_utf8(d)?`, `std.bytes.is_valid_utf8(d)` | `let _ = std.bytes.to_str(d)?` | A check shouldn't build a string. |

**Let the type carry the meaning.**

| Prefer | Avoid | Why |
|---|---|---|
| `e.kind is .WouldBlock` | `code == 11`, or a check on the target OS | `EAGAIN` is 11 on Linux and 35 on macOS. |
| `wait: std.time.Duration` | `wait_ms: u64` | The type carries the unit. |
| `std.u64.MAX` | `18446744073709551615` | You can read it. |
| `@ptr a: [T]`, `std.ffi.Ptr<T>` | `a: u64` | A pointer type says what it points to. |

Tests infer failure rows. `main` defaults to propagating failures with `?`; opt in to `try` and `catch` when a CLI needs a custom diagnostic. Profiling and I/O: [`perf.md`](guide/perf.md).

## 6. Patterns the audit found

- **Don't duplicate facts or discard proofs:** check existing tables/switches first; pass matched payloads; carry context down by value and facts up in the return (no mutable restore stacks).
- **Bulk over per-byte:** `push_bytes`/`append_move`, `blake3_derive_key`, `@derive(Ord)` + `sort_by`.
- **Keys by name, not position:** index rows by enum; compute bitmasks from the key list.
- **No sentinels:** `Option<T>`, never `MAX`/`0`/`""`; pair value+flag in one type; rows over parallel `Vec`s.
- **Std codecs/raw OS bytes:** `std.enc.{push_hex, hex_decode}`, `std.os.args_bytes()`, `std.path.OsPath`, and `std.sys.Env.var(name)`/`var_bytes(name)` under `needs { std.sys.Env }`.
- **Functions over ~60 lines** are usually one big enum match: split by arm family.

## 7. Docs, names and tests

- **`///` docs** only where name/types don't say it (contract, invariant, unit/range, ownership/ordering); `//` notes stay inside items across a branch write-back.
- **Names:** `UpperCamel` types/variants, `snake_case` fns, `SCREAMING` consts; follow the [Blood Lexicon](lexicon.md) and avoid C-style prefixes ([No file-scope prefixes](#no-file-scope-prefixes), [Linting](#8-linting)). Use full domain words by default unless strong prior art or ubiquity justifies a short form (`id`, `len`, `fd`, `url`, `gpu`, `svg`, `--json`); spell out `width`, `height`, `foreground`, `background`, `padding`, `Context`, `Options`, `Config`, `capacity()` *(target)*, and `Error` (never `*Err`; `.Err` is only for `Result`).
- **Companion names:** a new `struct`, `enum`, `layer`, or `service` belonging to one type is `Owner.Companion`; package contracts and typed identifiers keep bare names ([Companion names](lexicon.md#companion-names)).
- **Tests are sentences** (`test "a body edit keeps the sig hash"`), one `assert` per fact, real data, defaults before test literals.

### Tuned kernels

When adding or changing a file dedicated to hand-tuned code, mark it if the technique obscures the operation. Place three ordinary `//` lines after any license and above `namespace`. For example, a marker on `pkg/csv/escape.blood` would look like:

```text
// Kernel: unescape_into uses SIMD to copy runs of non-quote bytes at once.
// Reference: pkg/csv/csv_tests.blood#ref_unescape
// Test: pkg/csv/csv_tests.blood#SIMD unescape_into matches scalar reference across short fields, lone quotes, and high bytes
```

- `Kernel` names the operation and technique. `Reference` points to the plain scalar function by repo-relative `path#symbol`, and `Test` points to the exact test title. That test compares both implementations on the same inputs.
- The reference may live in a test file. Update both pointers if either moves. After regenerating a file from stored items, check that the header survived: projection can drop comments above `namespace`.
- The marker covers the named operation. SIMD or `@overflow(wrap)` alone does not call for it. All usual style and safety rules still apply.

### Packages, folders, and files

- **Match real boundaries:** `pkg/ui/desktop` declares `name: "ui.desktop"` and `namespace ui.desktop` (optional-dependency sibling); never invent a subpackage for an internal split.
- **Dot-chain extensions; flat nouns:** child `package.blood` only across a capability, FFI, or optional-dependency boundary (`ui.desktop`, `sql.pg`, `tls.io`, `http.tls`, `audio.sfx`); keep independent nouns flat (`http`, `toml`, `regex`, `gpu`, `color`, `motion`), never umbrellas (`pkg/text/toml`).
- **Internal splits are plain subfolders:** no `package.blood`; facade `foo.blood` beside `foo/`; fold 3+ `x_*` into `x/`; no catch-all (`util/`, `misc/`, `helpers/`, `common/`) or stutter (`foo/foo.blood`). Keep parent's flat `namespace`; `internal/` is not a general split (see below).
- **Breadth/size:** aim for ~15 non-test `.blood` files per folder and review >25 as qualitative guidance; CI warns at 41 to 60 and fails above 60. Split files for mixed concepts or merge hotspots, not arbitrary line counts.
- **Tests/apps/compiler packages:** `*_tests.blood` in a `"tests"` batch; apps/tools use `kebab-case` dirs/package names (`apps/blood-loc`, `entry: "blood_loc.main"`). Only libraries meant for applications belong in `pkg/`; compiler-only packages (such as `blood_core`, planned move from `pkg/core` once the rewrite engine lands) live under `compiler/`.
- **`<pkg>.internal`:** `pub` helpers shared across sibling child namespaces of one package or for tooling (generated code, external fuzz) live in `namespace <pkg>.internal` in plain `internal/` with short names (`http.internal.register_leaf`); no stability promise *(target: compiler-enforced by package/manifest identity with no new keyword, blocking outside packages)*. Keep ordinary internals private per [Visibility](#visibility).

### Visibility

**Live today (before bare flips to private):** [the parser still treats bare items as public](../compiler/syntax/parse_item_forms_tests.blood). Write `pub` on exported items and `pub struct` fields, and `priv` on hidden items and fields until bare flips; removing existing `priv` can change lookup.

**Planned rules (locked, not yet flipped):**
- **Private by default (`pub` only, no `priv`):** bare top-level items are private, bare struct fields are private, and `@sealed` marks sealed traits and services. Mark true `pub` exports in this repo first, then flip the parser in one release; companion repos update when upgrading.
- **Child-namespace privacy:** same-package child namespaces (`namespace p.worker`) gain home access to their parent's private items and fields while staying isolated from sibling namespaces (`p.cache`) and outside packages, replacing short file-scope prefixes.

- **One owner:** each qualified name once per package; a second `p.helper` is a [duplicate](../compiler/ingest/declaration_tests.blood) even in another file or visibility. Locals/params may shadow; `Left.get`/`Right.get` differ; public names are unique across packages.
- **Short names:** in `namespace p`, `helper()` can use a sibling file's `priv fn helper` in the same package; another package cannot reach it by declaring `namespace p`.
- **Qualified names:** another package may export `p.helper`; `p.helper()` picks the public export. Without one, only the declaring file can use a private helper's qualified name.
- **Methods:** a private companion `priv fn Box.secret` supplies `b.secret()` and `Box.secret(b)` [only in its own file](../compiler/ingest/stage_v3_tests.blood); mark shared methods `pub`.
- **Fields:** with `p.Code` holding `priv raw: u64`, `p.make`/`p.Code.make` are at home in the package; `p.Other.make` is not even in the same file. Keep construction, updates, destructuring, writes, and `mut` borrows [at home](../compiler/query/session/privacy_seal_tests.blood). Plain reads of `code.raw` can work outside for an app type, but app code [cannot read private fields of std/compiler types](../compiler/check/cap_sandbox_tests.blood).
- **Tests:** dotted titles stay in the file's lexical namespace ([`declared_binding`](../compiler/syntax/surface.blood)) and keep home access to `priv` fields and `linear` structs ([`privacy_seal_tests.blood`](../compiler/query/session/privacy_seal_tests.blood)).

### No file-scope prefixes

Never invent 2–4 letter Hungarian/file-scope prefixes (`osw_`, `osh_`, `ohx_`) on functions/types to simulate file scope.

- **Methods/short names:** put public operations on their type as methods (`EventHub.publish(hub, ev)`, not `osh_publish(hub, ev)`); companion methods on distinct types don't collide. Keep free functions short (`core.version()`, not `core.ocr_version()`).
- **Plain subfolders, not submodule namespaces:** see [Packages, folders, and files](#packages-folders-and-files). Today, a file declaring `namespace app.worker` cannot call a free `priv fn` from `app` and has no [home access](#visibility) to `priv` fields of structs from `app` (until the planned child-namespace privacy rule above lands).
- **Match real visibility:** per [Visibility](#visibility), bare items parse as public (unique across packages) until the planned rule lands. A free `priv fn` hides from other packages but shares one-owner/short-name lookup among siblings (only a private companion such as `priv fn Box.secret` is file-local). Write `priv fn` on hidden helpers; check callers before removing `priv`.

## 8. Linting

`blood lint` caches [per-definition checks](../compiler/lint/ask.blood); [RULE_META](../compiler/lint/types.blood) assigns tier/severity. Naming rules and their opt-in: [Lexicon enforcement](lexicon.md#10-enforcement). Warnings gate; advice guides review; style findings appear on normal runs. Suppress a rule with `{"allow":["<rule>"]}` in manifest-root `blood-lint.json`.

`--fix` edits only files its targets name (FILE|DIR|PKG or bare whole tree); callee/unrelated dirty files are never written. Directories are paths, never symbols; a symbol resolves via branch view to its file from the working directory. It stages `unmarked_copy` header edits and anchored expression rewrites, validated in memory across bounded non-overlapping passes.

| Rule | Scope and action |
|---|---|
| `wildcard_enum_match` (warning) | Name every case of closed dispatch enums in production `compiler/`; group with `\|` or bind fallback by name. |
| `checked_arith_in_wrap_helper` (advice) | `@overflow(wrap)` inlines a same-file `@inline` helper with unproved checked trap op; mark helper wrap or trap. |
| `loop_transient_buffer` (advice) | Loop-local growing `Vec`/`Bytes` reallocates each pass; allocate outside and clear/refill. |
| `discarded_allocating_call` (advice) | Discarding an allocating result; use it or avoid it. |
| `unused_needs` (advice) | Written `needs { S }` never reached; drop or let local `provide` cover; extern/marker/bundle pass. |
| `unused_fails` (advice) | Written `fails { E }` never escapes body (including `?`); drop it; target/incomplete skipped, no autofix. |
| `large_copy_struct` (advice) | Concrete `@derive(Copy)` over 64 bytes exact layout; generics skipped. |
| `unused_pure_result` (advice) | Discarded pure non-unit return; bind `let _ = ...` intentionally. |
| `unchecked_hash_mul` (warning) | Trapping multiply by large odd mixing constant with `^`/`>>`; use `@overflow(wrap)`/`.wrapping_mul`/trap. |
| `redundant_overflow_wrap` (advice) | Non-`@inline`, non-generic `@overflow(wrap)` with no wrap op/inline callee; drop it (floats, `/`, and `%` ignore `@overflow(wrap)`). |
| `silent_try_discard` (advice) | Discarded `try` Result outside cleanup/tests; use `?`, `catch`, or log. |
| `remove_front_in_loop` (advice) | `Vec.remove(0)` in loop is `O(n^2)`; index, drain back, `swap_remove(0)`, or ring buffer. |
| `swappable_str_params` (advice) | 4+ consecutive non-`mut` `str` params (excluding `mut out`); group in struct/newtype. |
| `redundant_is_before_match` (advice) | `if x is .Variant { match x }` with no `else`/intervening statement; bind in `is` or match once. |

No formatting/size lints (`compiler/print/` owns formatting); never lint function/param/file length. Fix the root: add the missing primitive/type guard first, then migrate callers.

**Planned lint governance (locked):** default rules for all repos cover real bugs and obvious waste only; the `lexicon` naming preset is a 1-line opt-in (enabled in this repo and companion repos); shareable declarative rule packs come from normal pinned `package.blood` packages (no raw URLs or procedural plugins); the four shrinking `.tsv` debt ratchets (`dual-accept`, `folder-shape`, `std-silent-clone`, `symbol`) retire after shadow-testing a Git merge-tip diff on `(rule, definition, occurrence)` (keeping `docs-budget.tsv` as a normal ceiling); and hardcoded path gates plus `Advice` severity retire once the merge-tip diff works. Rewrites stay explicit (`blood lint --fix`, and `blood rewrite` once shipped), never silently applied on edit.

## 9. Canonical API conventions

1. **Sinks/cursors:** `*_into`/`pack`/`drain` put **`mut out` last**; in-place mutators and appenders (`push_*`/`write_*`/`put_*`/`pad_*`/`*_in_place`) put **`mut out` first**; fixed-slice writers advance **`mut at: u64` in place**.
2. **Three-tier access:** today `v[i]`/`a.at(id)` traps `bounds_check`, `m.get(k)`/`v.get(i) -> T fails { NotFound }` clones on hit, `get_view` returns `Option<view T>`, `get_cloned` and `Map.lookup` clone, and `Arena.get` returns `Option<T>`. Locked target: remove `Map.lookup` first, then switch `get` to `Option<view T>` (add `Option.cloned()` for copies), add `require -> view T fails { NotFound }`, and drop `_view`/`_cloned`/`_opt`.
3. **Search:** prefer `Option<u64>`. `[u8]`: `data.find_byte_opt(x)` returns `.None` on a miss; `find_byte(from, to, x)` returns `to`; the [`mask64` family](../std/bytes/ops.blood) returns a bit mask, zero on no match.
4. **Ranges/spans/capacities:** half-open `(from, to)` (`std.Range` cursor `{ cur, end }`); compact slices `std.bytes.Span { off, len }` or `(at, len)`; inclusive `(lo, hi)`; `with_capacity`/`reserve`/`capacity()` *(target, replacing `cap()`)*; use ordinary `Vec` methods for linear values (the six `Vec.*_linear` wrappers are slated for removal).
5. **Views vs owners:** `*_view`/`*_views` takes `s: str` (borrow default; `s: view str` for view types), returns borrowed view/`[T]`, verified with `@budget(max_heap_allocs: 0)` on a private test helper (see §4). Allocating fns omit `view`. For `as_*` conversions, expose `as_*` alone when borrowing is free (chain `.to_owned()` to copy) and `to_*` only when copying, validating, or unescaping.
6. **Errors:** raise `fails { Error }` so `?`/`??` compose; use `Result<T, E>` for stored outcomes or unconsumed `move item: T` (`try_send`). Prefer `@derive(Copy)` enums over bools. [Error names and shapes](lexicon.md#2-packages-folders-files--errors) are in the Lexicon (never `*Err`; shared-field structs use `kind: Error.Kind` plus `at`, `line`, `column`, `message` in order).
7. **`Options` vs `Config`:** `Options` (`@derive(Copy)`) holds per-call defaults/presets (`csv.Options.rfc4180()`); `Config` holds stateful setup (`http.Config`).
8. **Reserve `try_*` for immediate attempts in new APIs:** calls that never block, wait, or grow/allocate (`Mutex.try_with`, `Channel.try_{send,recv}`, `Vec.try_push`), never ordinary `fails` parsers (`cli.parse*`).
9. **Lifecycles/builders/cursors:** choose the verb from the [Lexicon](lexicon.md#5-lifecycle--resource-matrix). A linear handle's last call takes it by `move`, a builder ends in `finish(move self) -> Out` (`md.Out.finish`), a cursor has `next(mut self) -> Option<T>`, and a reader ends with `expect_end(r)`. AEAD uses `seal`/`open`.
10. **CLI apps (`apps/*`):** align folder, package, and binary names; keep `main` in `main.blood`; derive `cli.Command` for help, version, completions, and usage; use `cli.report(move u)` for `cli.Usage`; keep `--json` as the single alias for `--format=json`. For `EPIPE` errors, call `std.sys.Process.ignore_sigpipe()` before writing and use `std.sys.Stdio.write_out_or_broken_pipe`; for a conventional SIGPIPE exit, hold `std.sys.ignore_sigpipe_scoped()` and finish with `guard.reraise()` on a broken pipe or `guard.restore()` otherwise (inactive guards do nothing). A closed pipe is normal; report other I/O errors.
11. **`Duration`, units, and sentinels:** `std.time.Duration` stays a full-range 8-byte signed-nanosecond `Copy` struct (16-byte `Option<Duration>`, no `i64.MIN` sentinel). Use `Option<std.time.Duration>`, never `0` to mean disabled or infinite. *(target)* Put `Duration` in `@prelude` (sealed `priv ns: i64`, no `std.Default`), with trapping `nanos`..`hours` (`i64`), `checked_*`/`from_nanos_u64`/`from_seconds_f64` failing `std.Overflow`, `to_*` getters (`to_nanos`, `to_millis_ceil`, `to_seconds_f64`, `subsec_nanos`), affine `Instant`, `std.ByteSize`, and 12 homogeneous `Self` traits in `std.ops` (`Duration +/- Duration`, `-Duration`).
12. **Safety by default, C pointers, and runtime checks:** omit redundant `Safe*` prefixes; safety is the default and `raw_trusted` is the escape hatch. Name a fallible twin of an already-safe, fail-closed default with `_strict` (never `try_*` or `_checked`). *(target)* `std.ffi.Ptr`, `std.ffi.MutPtr`, and `std.ffi.CFn` are strictly non-null (drop `.null()`/`.is_null()`; represent nullable pointers as null-niched `Option<...>`, including inside `@repr(C)`). Runtime checks (`BLOOD_RT_SCRUB`, `BLOOD_RT_NOCACHE`, `BLOOD_RT_GUARD`, `BLOOD_RT_LOCKDEP`) stay env-selectable in `--release`.
13. **`@derive` and `service` DSLs:** `@derive` stays the sole AST extension point (no inline macros; *(target, gated on spike)* lazy arguments use a `fn`-only, at-most-once `@lazy` parameter attribute rather than `*_with` twins). Follow [Derive and attribute naming](lexicon.md#derive-and-attribute-naming) for tag casing, shared keys, `{Trait}.Attrs`, and stacked `{T}.{Protocol}.*` companions.

### Build DSLs from ordinary functions

Put the builder first, data and options next, and the content callback last. A library method takes the builder as its receiver; an app helper takes it as its first argument.

```blood
ui.kit.card_toned(mut v, "account", .Elevated, theme) { v =>
    ui.kit.section_heading(mut v, "title", "Account", theme)
    v.text("name", name, ui.StyleId.none())
}
```

The card above is a call site only: [card_toned](../pkg/ui/kit/card.blood) wraps `body` in `v.col`, so for primitive forwarding see [`View.col`](../pkg/ui/view.blood). The [heading](../pkg/ui/kit/surface.blood) adds one item without a callback; pure values often stay records with defaults.

App and component code uses standard scoped builders with inferred binders (`v.col("settings", ui.Box { gap: 8.0 }) { v => ... }` in `pkg/ui`; `v.col(width: .Fill, background: th.base) { v => ... }` in `pkg/tui`); see the [UI guide](guide/ui.md). In `pkg/ui`, prefer revision-memoized `v.col_rev`/`v.row_rev` subtrees where they fit.

**Manual open and close calls:** only primitive builders and public `@inline` `body` forwarders may keep manual `open_*`, `begin_*`, and `end(move g)` pairs. For an `open_*` group, pair each open immediately with `defer v.end(move g)`; for other primitives use the matching closer (`v.end_rich`, `v.end_memo`). Call `body(mut v)` directly, never inside another closure: the compiler can treat `body` as repeated, rejecting moved non-`Copy` outer locals with `LoopMoveCapture`, and separately rejects uncaught `fail`/`?` with `BlockExpand`; `View.end` traps on non-LIFO closes. Keep multi-node `begin_memo`/`end_memo` pairs inside a primitive.

**Style (`pkg/ui`):** start from `ui.Style` values; derive variants with `Style.with_*` or `..base`, and use literals for dense one-offs. `v.style(...) -> ui.StyleId` interns a style for the current frame (`StyleId.none()` for `Style.plain()`), passed up front in `ui.Box { style }` or a leaf parameter, with inline `style: v.style(...)` for one use and a hoisted `let st = v.style(...)` to share it within the frame. Reuse `ui.Style` values across frames, never cache a `StyleId` (a rebuild invalidates it); there are no post-hoc mutating `View` setters.

**Terminal UIs:** containers paint background boxes. A `span` owns only inline cells: nondefault `foreground` and `background` override, defaults inherit the rich foreground and effective background, and attributes OR with the rich and selection attributes. Use full option names, `v.text_untrusted` for external strings, keys on stateful or identifiable nodes, and keyed helpers for container identity; see the [UI guide](guide/ui.md#terminal-uis).

**Planned UI/TUI and native-core rules *(target, not yet shipped)*:** `pkg/ui` and `pkg/tui` share vocabulary, not engines: unkeyed `row`/`col`/`stack`/`grid` with flattened defaulted `Box` args (container defaults `width: .Hug, height: .Hug, align: .Stretch`), mandatory `key` on `scroll`/`list`, `*_keyed` plus `v.keyed`/`v.indexed` (no `key` field on `Box`), `v.memo` for memoization, full field names (`width`, `height`, `padding`, `background`, `border`, `clip`, `Option<f32>` for `max_width`/`max_height`, no `Style.with_*`/`Box.with_*`), split `Style`/`Text`/`Motion`/`Overlay`, headless `Appearance { Dark, Light }`, unified `draw(s, mut v)` and `on(mut s, move msg, mut cmds)`, and container modifiers always targeting the enclosing open container. Apply the same Canon rules to the native UI core, mobile surfaces, and `pkg/objc`: symmetric shared platform surfaces, `std.Flags*` over raw bitmask constants, owner methods, no stuttering `Objc*` prefixes, and no trailing mode `bool`s.

### Reusable fluent configuration

Prefer `with_*` steps when configuring a shared default with named optional choices or a readable DSL. Each returns a configured `Self`. A `Copy` receiver borrows, so the base stays reusable; an owning receiver uses `move` (`std.perf.BenchSample.with_hw(move s, hw)`). The Lexicon covers [in-place edits and getters](lexicon.md#4-mutating-vs-non-mutating-grammar).

`kv.KvDb.with_tx(mut db, body)` is scoped access (borrows `db`, runs `body` on `kv.WriteTx`, restores `db`); `Vec.with_capacity` is a receiverless constructor. Neither is configuration.

`std.perf.stats.VerdictConfig` is `Copy`, and its `_permille` fields are thousandths (two-sided confidence defaults to `950`, minimum real speedup to `20`):

```blood
let base = std.perf.stats.VerdictConfig.default()
let smoke = base.with_min_effect(50)
let ship = base.with_confidence(990).with_min_effect(30)
```

One field change reads as `std.perf.stats.VerdictConfig { min_effect_permille: 50, ..base }`; keep plain records where simpler.

### CLI paths

Keep original argument bytes through parsing and file access for commands that take paths:

1. Read `std.os.args_bytes()` in `main` and pass a slice to `exec_raw(raw: [std.bytes.Bytes])` so tests can supply exact arguments.
2. Parse derived commands (`@derive(cli.Command)`) with `cli.parse_bytes<T>(std.os.args_bytes())` or `cli.parse_versioned_bytes`, using `std.path.OsPath` options and `cli.RawOperand` positionals; on a hand-built `cli.Spec` call `cli.matches_bytes` with `cli.ArgOptions { raw_bytes: true }` or `cli.ArgOptions { raw_pair_value: true }`. Keep paths as `std.path.OsPath` through `std.sys.Fs` `_os` operations; text conversion can merge distinct filenames.
3. Test a non-UTF-8 name beside one containing U+FFFD.

See [btoml's entry point](../apps/btoml/main.blood) and [bdu's parser](../apps/bdu/main.blood) for raw and versioned byte arguments.