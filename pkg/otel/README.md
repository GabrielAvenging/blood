# otel

Pure-Blood OpenTelemetry distributed tracing SDK and OTLP/HTTP exporter (`namespace otel`).
Zero `unsafe`, zero C FFI; builds on `std`, `pkg/proto`, and `pkg/http`.

## What is included

- **Identifiers & context (`id.blood`)**:
  - 128-bit `TraceId` (`hi`, `lo`) and 64-bit `SpanId` (`raw`) with big-endian binary and strict lowercase hex codecs.
  - `TraceFlags` (`SAMPLED`, `RANDOM`), W3C `TraceState` (32-entry cap, vendor/tenant validation, update-to-front, delete), `SpanContext`, and fast SplitMix64 `IdGenerator` (`IdGenerator.from_random` seeded once from `std.sys.Random`, or deterministic `IdGenerator.seeded`).
- **W3C propagation (`propagate.blood`)**:
  - W3C Trace Context Level 1/2 `traceparent` (`parse_traceparent`, `parse_traceparent_bytes`, `format_traceparent`, `format_traceparent_into`, stack-only zero-alloc `format_traceparent_array`) and `tracestate` (`parse_tracestate`, `parse_tracestate_bytes`).
  - W3C Baggage (`Baggage`, `parse_baggage`, percent-encoding/decoding, properties, 180-entry / 8 KiB limits).
  - Direct `http.ClientHeaders` adapters (`inject_trace_context`, `extract_trace_context`, `inject_baggage`, `extract_baggage`) that read and write raw header bytes without intermediate string copies.
- **Head-based sampling (`sampler.blood`)**:
  - Compact 48-byte `Copy` `Sampler` with precomputed 56-bit thresholds (zero heap allocation, zero dynamic dispatch): `Sampler.always_on`, `Sampler.always_off`, `Sampler.trace_id_ratio`, `Sampler.parent_based`, and `Sampler.parent_based_with`.
- **Spans, limits & bounded batching (`span.blood`, `attribute.blood`)**:
  - `Tracer` (`start_span`, `start_root`, `start_now`) and `Span` (`set_attribute`, `set_str`, `set_int`, `set_float`, `set_bool`, `add_event`, `record_error`, `add_link`, `set_status`, `finish`, `finish_now`).
  - Non-recording spans incur zero heap allocations and skip `Clock.wall()` on `start_now`.
  - OTel `SpanLimits` (128 attributes/events/links defaults, in-place attribute key updates without dropping, UTF-8 code-point boundary truncation, dropped counters) and OTel status precedence (`Ok` locks status).
  - Bounded FIFO `BatchProcessor` (`std.VecDeque`, default 2048 queue / 512 batch, drop-newest on overflow, unsampled filtering, `BatchStats`), thread-safe `SharedBatchProcessor` (`std.sync.Shared<std.sync.Mutex<BatchProcessor>>`), and `MemoryExporter`.
- **Interoperable OTLP codecs & HTTP export (`otlp/proto.blood`, `otlp/json.blood`, `otlp/http.blood`)**:
  - Single-pass OTLP/Protobuf v1.x encoder and decoder over `pkg/proto` (`encode_spans_proto`, `encode_spans_proto_into`, `encode_export_trace_request`, `decode_export_trace_request`, `decode_export_trace_response`), including proto3 `oneof` default preservation (`false`, `0`, `0.0`, `""`), OTLP v1.3+ `Span.flags` remote bits, multi-scope `ScopeSpans` grouping, and `ExportTracePartialSuccess`.
  - OTLP/HTTP JSON v1.x encoder (`encode_spans_json`, `encode_spans_json_into`) with lowerCamelCase keys, lowercase hex trace/span IDs, quoted int64/fixed64 timestamps, and standard base64 `bytesValue`.
  - `OtlpHttpExporter` over `http.Client` with protobuf or JSON encoding, reusable encoding & `std.compress.deflate.CompressScratch` gzip buffers, custom headers, bounded retry on `429`/`502`/`503`/`504` (honoring delta-seconds `Retry-After`) and retryable transport errors, plus `OtlpHttpConfig.from_env()` and `resource_from_env()` for standard `OTEL_*` variables.

## Quick start

```blood
let res: otel.Resource = otel.Resource.with_service_name("checkout-api")
let tracer: otel.Tracer = otel.Tracer.new(otel.TracerConfig {
    scope: otel.Scope.new("checkout.http", "1.0.0"),
    sampler: otel.Sampler.parent_based(otel.SampleRule.ratio(0.25)),
})?
let batch: otel.BatchProcessor = otel.BatchProcessor.new(res, otel.BatchConfig.default())

let parent: otel.SpanContext = otel.extract_trace_context(incoming_headers) ?? otel.SpanContext.invalid()
let span: otel.Span = tracer.start_now("POST /orders", .Server, parent)
span.set_str("http.request.method", "POST")
span.set_int("http.response.status_code", 201i64)
span.set_status(.Ok)
if span.finish_now() is .Some(done) {
    let _ = batch.on_end(move done)
}

let exporter: otel.OtlpHttpExporter = otel.OtlpHttpExporter.new(otel.OtlpHttpConfig.from_env()?)
let _ = exporter.flush_batch(mut batch)?
```

## Capabilities

- Production package declares `caps: [.Clock, .Env, .Fs, .Net, .Process, .Random, .Scheduler]`; `pkg/http` needs all of them except `.Env`. All pure ID, W3C propagation, sampling, span recording, batching, and OTLP protobuf/JSON codecs need no host services (`needs {}`).
- `IdGenerator.from_random` / `Tracer.new` need `std.sys.Random`; `start_now` / `finish_now` need `std.sys.Clock`; `from_env` / `resource_from_env` need `std.sys.Env`; `OtlpHttpExporter.export_*` / `flush_*` need `http.Client` and `std.sys.Clock`.

## Tests

```sh
blood check pkg/otel/
blood lint pkg/otel/
blood test pkg/otel/
blood test --release pkg/otel/
```

## Validation

- Wire interoperability was verified against an external local HTTP `/v1/traces` recipient built with the official OpenTelemetry Collector `go.opentelemetry.io/collector/pdata` (`ptrace.ProtoUnmarshaler`, `ptrace.JSONUnmarshaler`) and `go.opentelemetry.io/proto/otlp` (`ExportTraceServiceRequest` / `ExportTraceServiceResponse`) across protobuf, protobuf+gzip, JSON, JSON+gzip, multi-scope batches, and `ExportTracePartialSuccess` using synthetic spans only.

## Scope & limitations

- **Tracing only**: OTLP Metrics and Logs signals are not yet implemented.
- **Transport**: OTLP/HTTP (`application/x-protobuf` and `application/json`, plain or gzip) only; OTLP/gRPC over `pkg/grpc` is out of scope for this package slice.
- **Batch scheduling**: `BatchProcessor` and `SharedBatchProcessor` provide explicit `should_flush`, `take_batch`, `take_batch_into`, and `take_batch_up_to_into` primitives, while `OtlpHttpExporter` provides `flush_batch`, `flush_all`, `flush_shared_batch`, and count-bounded `flush_shared_all` (caps work at `shared.len()` at entry so sustained concurrent producers cannot starve it; with a single drainer newer arrivals stay buffered for later flushes, while with multiple concurrent drainers it may consume newer arrivals up to that count cap) rather than spawning a hidden background thread; callers running periodic background export drive `SharedBatchProcessor` from their own `std.tasks` scope.
- **Retry & delivery semantics**: `OtlpHttpExporter` retries transient `POST` transport/timeout errors and `429`/`502`/`503`/`504` responses with bounded backoff. Because OTLP does not guarantee deduplication by `TraceId`/`SpanId`, retries provide best-effort at-least-once delivery and may duplicate spans if a collector processed an earlier attempt before failing. Any 2xx response—including `partialSuccess` with `rejectedSpans > 0`—is terminal and never retried.
- **Propagation**: W3C Trace Context and W3C Baggage are supported; legacy B3 / Jaeger header formats are not included.
- **Sampling**: Built-in head-based samplers (`AlwaysOn`, `AlwaysOff`, `TraceIdRatio`, `ParentBased`); dynamic trait-object custom samplers and tail-based sampling are not included.
- **OTLP JSON responses**: `OtlpHttpExporter` decodes `ExportTraceServiceResponse` `partialSuccess` for both `OtlpProtocol.Protobuf` and `OtlpProtocol.Json` (supporting both quoted Proto3 int64 strings and JSON integers for `rejectedSpans`).