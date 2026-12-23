# dns

> Status: normative

Bounded DNS wire codecs plus resolver configuration, caching, UDP/TCP transport, and failover.
The wire and policy layers are sans-I/O where possible; live resolution uses explicit host services.

## Scope

- Message codecs cover headers, questions, common typed records, unknown RDATA retention, EDNS,
  compressed-name decoding, and exact TCP framing. Encoders validate names and derive section counts.
- resolv.conf parsing, ndots/search expansion, response/question validation, CNAME answer selection,
  and RFC 2782 SRV priority/weight ordering are separate deterministic operations.
- Resolver adds bounded retries and server failover, UDP truncation fallback to TCP, A/AAAA/SRV/TXT
  convenience queries, and positive/RFC 2308 negative caching with TTL aging.
- DnsTransport.Live uses non-blocking host UDP/TCP with monotonic deadlines. DnsTransport.Memory
  provides scripted transport and control for tests without sockets.

This is not a DNSSEC validator, encrypted-DNS client, or general socket abstraction. Unknown wire
values are retained where modeled, but retention is not DNSSEC authentication or policy validation.

## Trust boundaries and authority

The package ceiling is `caps: [.Clock, .Fs, .Net, .Random]`; tests allow `.Clock` and `.Random`.
There are no package dependencies. Pure wire functions perform no I/O, while filesystem loading,
secure cache seeding/query randomness, and live transport declare narrower `needs` at their APIs.

DecodeLimits bounds sections and compression-pointer traversal. QueryState checks transaction ID,
response flags, opcode, the complete question, truncation, and deadline before accepting data.
The cache uses keyed SecureMap storage: use an explicit key only for deterministic tests or managed
secrets. Cache hits return private responses with aged TTLs, and truncated responses are not cached.

A package capability is a ceiling, not evidence that every function uses that authority. Inspect
the live `needs` signatures when embedding only the pure codec or deterministic resolver pieces.

## Inspect and test

```sh
blood map pkg/dns/ --sig
blood show dns.decode_message dns.Resolver.resolve dns.DnsTransport.Live
blood test pkg/dns/
```
