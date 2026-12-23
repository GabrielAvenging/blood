# envoy.auth

> Status: normative

Pure-Blood Protobuf codecs for Envoy v3 external authorization: `external_auth.proto` and
`attribute_context.proto`. The package models Authorization/Check requests and responses plus the
attribute, peer, HTTP, TLS-session, header, query, and status values needed by that exchange.

## Scope and boundaries

- CheckRequest retains the encoded AttributeContext for opaque passthrough, with explicit typed
  decoding and construction when an application needs to inspect or create attributes.
- CheckResponse provides allow/deny construction and codecs for dynamic metadata, response headers,
  query parameters, denied HTTP responses, and the supported Google RPC status subset.
- The gRPC method path and HTTP filter name are constants for integration. This package does not
  implement gRPC framing, a client or server, Envoy configuration, TLS, or an authorization policy.
- Decoding uses `proto.Reader` with caller-selectable limits. The default message ceiling is 16 MiB;
  malformed wire data and limit violations return `proto.Error`.

The manifest is `caps: []`. Its only package dependency is `proto`, also granted `caps: []`. There
is no network access, filesystem access, FFI, or hidden policy decision inside the codecs.

Header values are sensitive: the provided Show implementations redact HTTP request header values
and HeaderValue contents. Applications must apply the same care to bodies, metadata, and logs.
This is a focused ext_authz wire surface, not a complete Envoy or xDS API binding.

## Inspect and test

```sh
blood map pkg/envoy/auth/ --sig
blood show envoy.auth.CheckRequest envoy.auth.CheckResponse envoy.auth.default_options
blood test pkg/envoy/auth/
```
