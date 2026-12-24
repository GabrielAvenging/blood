# `pkg/mcp` and `pkg/mcp/stdio`

Pure-Blood, zero-`unsafe`, sans-I/O Model Context Protocol (MCP) server core (`namespace mcp`,
`caps: []`) layered on `pkg/jsonrpc`, paired with a thin newline-delimited JSON-RPC transport
(`pkg/mcp/stdio`, `namespace mcp.stdio`, `caps: [.Stdio]`).

Instead of storing callbacks or erasing effects behind a trait, `mcp.Session` answers protocol
requests (`initialize`, `ping`, cached `*/list`, `logging/setLevel`) directly and yields typed
`mcp.Event` values to your own loop. Handlers run with arbitrary `needs`, `fails`, mutable local
state, and `std.mem.Arena`.

## Supported protocol surface

- **Versions:** `2025-06-18`, `2025-11-25` (default/latest). Clients requesting older or unknown
  versions (such as `2024-11-05` or `2025-03-26`) negotiate to `2025-11-25`.
- **Lifecycle:** `Uninitialized -> Initializing -> Ready`; `ping` works in every phase; pipelined
  requests are accepted in `Initializing` and `Ready`; capabilities are snapshotted at `initialize`;
  unsolicited notifications (`log`, `*/list_changed`) queue only in `Ready`.
- **Primitives:** tools (`inputSchema`, `outputSchema`, `structuredContent`, `Tool.Annotations`,
  `isError`), resources (static or dynamic), static URI templates, prompts (static or dynamic, with
  `Vec<(str, str)>` arguments to avoid unseeded map HashDoS), and cursor-based `Page<T>`.
- **Notifications & hooks:** inbound `notifications/cancelled` (with bounded FIFO
  recent-cancellation tracking), request `_meta.progressToken` (string or integer `i64`;
  notification `_meta` stays an open JSON object), outbound `notifications/progress` via
  `Session.notify_progress(call, Progress { progress, total, message })` (using the token stored for
  `call` and requiring strictly increasing finite `progress`), `logging/setLevel` +
  `notifications/message`, automatic `*/list_changed` on `Session.set_catalog`, and manual
  `Session.notify_list_changed(ListKind)` for dynamic lists.
- **Framing & safety:** `id: null` and JSON-RPC batches are rejected with `-32600` (malformed
  batches such as `[1, bad` return `-32700`). Invalid UTF-8 and lone UTF-16 surrogates return
  `-32700`. Error responses with an unreadable `id` omit `"id"` once `2025-11-25` is negotiated
  (and emit `"id":null` while `Uninitialized` or on `2025-06-18`). `Schema` and `JsonObject` are
  sealed, validated, and compacted with no `\r` or `\n` while preserving exact number lexemes.
  `Schema` validates strict JSON syntax (UTF-8, no lone surrogates) and top-level
  `"type": "object"` only; callers own full JSON Schema dialect validation, input validation, and
  output conformance. `LineFramer` strips a trailing `\r`, skips blank lines, flushes a non-empty
  final line at EOF, and discards overlong lines in O(1) memory until `\n`.
- **Single size limit:** `mcp.stdio.Runner` reads `session.max_message_bytes()` (default 4 MiB)
  as the single source of truth for inbound line length. `mcp.stdio.Config` only sets
  `read_chunk_bytes` (default 64 KiB).

## POSIX `SIGPIPE` note

`std.sys.Stdio.write_out_or_broken_pipe` does not suppress `SIGPIPE` on POSIX. Until
`Stdio.write_out_no_sigpipe` lands, POSIX callers should call `std.sys.Process.ignore_sigpipe()`
(or hold `std.sys.ignore_sigpipe_scoped()`) before driving `mcp.stdio.Runner` so a closed stdout
pipe yields `StopReason.BrokenPipe` instead of terminating the process. `Runner` never writes to
stderr.

## Minimal stdio example

```blood
namespace greet

@derive(std.Json)
@std.Json(deny_unknown_fields)
pub struct GreetArgs {
    pub name: str
}

pub fn main() -> u8 needs { std.sys.Stdio, std.sys.Process } {
    std.sys.Process.ignore_sigpipe()
    try {
        let schema = mcp.Schema.parse(
            r#"{"type":"object","properties":{"name":{"type":"string"}},"required":["name"]}"#,
        )?
        let catalog = mcp.Catalog.new(
            tools: [mcp.Tool.new("greet", "Say hello.", move schema)],
        )?
        let session = mcp.Session.new(mcp.Session.Config.new("greet", "0.1.0"), move catalog)?
        let runner = mcp.stdio.Runner.new()
        while runner.next(mut session)? is .Some(event) {
            match move event {
                .CallTool(call) => {
                    let out = match try call.decode<GreetArgs>() {
                        .Ok(args) => mcp.Tool.Result.text("Hello, ${args.name}!"),
                        .Err(bad) => mcp.Tool.Result.error(bad.format()),
                    }
                    let _ = session.reply_tool(call.id, move out)
                }
                _ => ()
            }
        }
        0
    } catch {
        mcp.Error { message, .. } => { std.sys.Stdio.eprintln("greet: $message"); 1 }
        mcp.stdio.Error { message, .. } => { std.sys.Stdio.eprintln("greet: $message"); 1 }
    }
}
```
