# gcp

> Status: normative

Focused Google Cloud authentication and Cloud Storage support over `http`: GCE metadata-server
access tokens, bounded JSON API operations, resumable uploads, and V4 signed URLs. This is not a
general Google Cloud SDK or a general credential-discovery framework.

## Scope

- TokenCache refreshes and caches metadata-server tokens with expiry skew, bounded deadlines, and
  deterministic bounded retries. GCE_METADATA_HOST can override the default link-local host.
- StorageClient downloads metadata and object bytes with response limits, generation pinning, and
  change-only polling. Strict `gs://bucket/object` parsing rejects missing components, `..`, and
  controls.
- Write support covers simple and resumable uploads, deletion, HEAD probes, copy, rewrite steps,
  and compose. Preconditions are explicit; non-idempotent writes are not automatically retried.
  Resumable state tracks the server-confirmed next offset and chunk alignment.
- V4 signing builds canonical `GOOG4-RSA-SHA256` requests through the caller-provided V4Signer
  service and includes IAM Credentials signBlob request/response helpers. No private-key signing
  implementation is linked into this package.

## Trust boundaries and authority

The package ceiling is `.Clock .Env .Fs .Net .Process .Random .Scheduler`. Its only dependency is
`http`, granted `.Clock .Fs .Net .Process .Random .Scheduler`; `.Env` remains package-local ceiling.
There are no native host bindings. Network, clock, environment, and HTTP client use appears in `needs`.

Metadata transport intentionally permits plain HTTP and private IPs. Use `metadata_fetch_config`
only in a dedicated metadata-client scope, never for ordinary application requests. This is GCE
metadata authentication, not Workload Identity Federation or arbitrary credential probing.

Access tokens, service-account private keys, and resumable session URIs have redacted Show output.
Authentication and storage errors exclude tokens, authorization headers, and response bodies.
Callers remain responsible for protecting actual credentials and signed/session URLs.

## Inspect and test

```sh
blood map pkg/gcp/ --sig
blood show gcp.TokenCache gcp.StorageClient gcp.sign_url gcp.metadata_fetch_config
blood test pkg/gcp/
```
