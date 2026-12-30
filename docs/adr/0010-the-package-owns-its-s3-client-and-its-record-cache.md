---
status: accepted
---

# ChainTables owns its S3 client and its record cache

ChainTables talks to S3 through four operations of its own, over an HTTP client of
its own, and caches transaction records in a directory of its own. It does not
depend on LazyFiles.jl.

The port is generic — keys and bytes, not slots and records:

```julia
abstract type AbstractObjectStore end

fetch_object(store, key)                    -> Vector{UInt8} | Nothing   # nothing ⟺ absent
put_object_if_absent(store, key, bytes)     -> PutOutcome
stat_object(store, key)                     -> ObjectMeta | Nothing
list_objects(store, prefix; start_after)    -> Vector{ObjectMeta}
```

There is **no delete**. ADR-0002 forbids a client removing anything under a chain
prefix, and a port without the operation makes that unrepresentable rather than
merely forbidden. The slot-to-key mapping lives above the port, in one function,
so the key layout can be redrawn without touching the transport.

*Amended by ADR-0028*: the port stays these four verbs. A gateway bucket's store
routes `put_object_if_absent` through a Lambda function URL and the other three
to S3 directly; the author a record carries comes through an internal
`record_author(store)` dispatch, not a fifth verb.

*Amended by ADR-0046*: attachments are put and fetched by internal streaming
dispatch, `upload_attachment(store, key, io)` and a GET to a file, not by new verbs.

*Amended by #110*: **what every store must do**, the package's own and a user's.
`test/fixtures/object_store_contract.jl` checks it over the in-memory store, the S3
store and the gateway store. ADR-0016 has the rules of the conditional put, ADR-0040
those of `cache_namespace`.

1. An absent key is `nothing` from `fetch_object` and `stat_object`. An empty listing
   is an empty vector.
2. `put_object_if_absent` returns `created = false` only with `status = 412`, and the
   key then holds the bytes it held before. Every other failure throws, a `409` too.
3. A key just created is there for `fetch_object`, `stat_object` and `list_objects`
   alike. Head discovery reads by stat (ADR-0012), so a GET alone is not enough.
4. Bytes are copied at the seam: the caller may change the bytes it put, or the bytes
   it fetched, and the object stays as it was.
5. `stat_object` and `list_objects` report the same `ObjectMeta` for a key: the size of
   the bytes, and the time of the put in whole seconds since the epoch.
6. `list_objects` returns every key under the prefix, however many pages the store
   answers in. The prefix is whole characters, compared exactly: `e` does not match
   `é`. What a prefix that ends inside a character lists is not promised, since nobody
   has asked S3 and nothing needs it. `start_after` is exclusive, and compared by
   bytes. The order is not promised.
7. A failed request throws `TransportError`, never `nothing` or an empty listing:
   `status` is the response's, or `nothing` when no response came. A gateway's refusal
   of a put is `WriteRefusedError` (ADR-0028). A put that may have written, and cannot
   say so, throws `TransportError` with `status = nothing`: a client error to the put,
   or another `ChainTablesError`, tells `commit!` that it wrote nothing (ADR-0045).

A key is 1 to 1024 bytes, which is S3's rule. The port does not check it: a chain's
prefix is at most 100 characters (ADR-0034), so no key of the package's own comes near.

## The chain decides a commit's outcome, not the HTTP status

Issue #5 and issue #8 both named one constraint the hardest thing this decision
had to satisfy: `412` must be available as a value, which the rclone CLI cannot
do — it exits `1` for a lost race and `1` for a broken socket, with
`PreconditionFailed` only as English on stderr.

That constraint does not exist. This ADR requires the committer to read the
slot back after a failed PUT, to tell a lost acknowledgement from a lost race
(ADR-0002 decides the conditional put and says nothing about what follows a
failure), and that read-back answers the whole question from chain state alone:

| The slot then holds | The commit outcome |
| --- | --- |
| our `transaction_hash` | success — only the acknowledgement was lost |
| a different `transaction_hash` | lost the race; raise, carrying identity only |
| nothing | not landed so far, so put again, bounded; never a verdict given to the caller (*amended by ADR-0045*: when the retries run out on a transport failure, `commit!` raises `CommitOutcomeUnknownError` naming the record; when every attempt was a `412` and the read-back found nothing, the put raises `RewrittenChainError`, from `commit!` and `create_chain` alike) |

So the transport owes the protocol only *the PUT succeeded* or *it did not*, plus
text for the error message. The read-back is promoted from a disambiguation to
**the authority**. Owning the client means we get a real status anyway, and
`PutOutcome` carries it — but the outcome of a commit does not depend on it. (*Amended by
#110*: the port does hold a store to it. `created = false` with any other status than
`412` is an `ArgumentError` from `create_chain`, and the `cause` of a
`CommitOutcomeUnknownError` from `commit!`.)

No status protects against a transport that silently *drops* the
`If-None-Match: *` header: that PUT simply succeeds and forks the chain. The
guard for that is a real-S3 integration test asserting the second conditional PUT
fails, which issue #8 has already measured once by hand.

## The transport

A vendored SigV4 signer over stdlib `Downloads`, `SHA` and `Base64`.
`Downloads.request(url; method, headers, input, throw=false)` returns a response
carrying `.status`, and libcurl does not retry on its own, so the rule below —
**the transport never retries** — is obtained rather than configured.

That rule is this ADR's, not ADR-0002's, and it is not a rule against depending
on an S3 client. Its reasons: the read-back has to run *between* attempts, so
the retry budget must live in one place, the commit layer; a transport that
retries on its own hides transient failures the caller should see (the repo's
fail-fast stance); and a hidden backoff turns a one-second failure into a
minute. It is **not** a correctness requirement — a transport that re-issued a
PUT which had already landed would get a `412`, and the read-back resolves a
`412` correctly whatever caused it. A client whose retries can be switched off
entirely satisfies the rule; boto3 does (`total_max_attempts = 1`, and urllib3
underneath is called with `retries = Retry(False)`). AWS.jl does not, which is
why the signer is vendored (see the options below and ADR-0027). Vendoring
matches ADR-0006's call on the CBOR encoder.

- **One request per port call.** The commit layer owns the retry loop, because
  the read-back above has to happen *between* attempts and only the commit layer
  can perform it. Retry on connect failure, timeout, `5xx`, `409` and `429`;
  never on an auth `4xx`. (*Amended by #110*: this said "never on `412`, which is
  terminal". A `412` whose read-back finds a record is terminal: ours is a commit,
  another is a lost race. A `412` whose read-back finds nothing contradicts itself,
  and is put again within the same bound, as the table above says.) (*Amended by
  ADR-0028*: `429` joined the set because a Lambda gateway throttles with it;
  S3 throttles with `503`, so a plain store is unchanged.)
- **`409 Conflict` is a documented third outcome** of a conditional write — a
  delete landing on the key mid-flight — and AWS's guidance is to retry the
  attempt. It is not a lost race and must not be reported as one.
- **Virtual-hosted URLs**, `https://<bucket>.s3.<region>.amazonaws.com/<key>`.
  Path-style still works but is the deprecated direction, and a bucket name
  containing a dot breaks certificate matching under virtual-hosted, so such a
  name is rejected fail-fast with a message that says why.
- **Our own config** reads the same `AWS_*` variables and carries region, key id,
  secret, an optional session token, and an optional endpoint with a path-style
  flag. The endpoint field costs nothing now and is what the S3-compatible-store
  question will need.
- **`If-None-Match` need not be a signed header** (only `host` and `x-amz-*` are
  required), but signing every header we send is free and is what the reference
  implementations do.

## The record cache

Keyed by store namespace (ADR-0040), bucket and key under `first(DEPOT_PATH)/chaintables/records`,
overridable per chain and by `CHAINTABLES_CACHE_DIR` (ADR-0019 fixed the
default: depot-based is machine-wide and needs no dependency), so tests point at
a `mktempdir()`. Fetch to a unique temp file in the destination
directory, then `mv` it in, so an interrupted run never caches a truncated record
and concurrent fetches of one record do not clobber each other.

Two properties are load-bearing and are recorded as such:

- *Amended by ADR-0040*: the cache is keyed by the store's namespace too, so two
  stores never share a file. A hit is still never asked of the store, but it is
  not the chain's word — a cache file can be damaged, or outlive a bucket that
  was emptied and refilled. A reader applies a cached record only once a record
  the store returned names it, fetches a hit that fails again past the cache
  before blaming the chain, and the read-back below asks the store, never the
  cache.
- **A cached record is never re-validated, and that is correct** — not because
  keys are content-addressed, but because ADR-0002 gives every slot at most one
  record for all time, so a key's bytes are immutable by protocol. Any object
  whose key-to-bytes mapping could change must never be read through this cache.
  (*Amended by ADR-0046*: attachments are cached apart from records, shared by
  every chain, and the first read through a copy asks the chain's store.
  *Amended by #92*: no chain prefix has a segment `_attachments`, so a chain's
  record-cache directories never mirror one, and a chain's prefix is never the
  key of another chain's attachment.)
- **Absence is never memoized.** A client polling a slot that is still empty must
  see the transaction record the moment it lands.

## Considered options

- **LazyFiles grows an `AbstractBlobStore` seam and an HTTP write path** — the
  ticket's option (a). Rejected once the seam moved: issue #5 argued for it mainly
  to make an in-process fake possible, and a port in ChainTables does that without a
  breaking change to a working package.
- **LazyFiles keeps the read path, we own only the writes** — two transports, two
  credential paths, two failure taxonomies, and the rclone version floor retained
  for reads alone.
- **LazyFiles keeps only its cache, reached through its own extension interface**
  by defining a blob type whose `fetch!` does our signed GET. This was the
  leading option and is the one the chosen answer differs from by a hair: it uses
  the genuinely extensible half of LazyFiles exactly as designed, and needs no
  changes to it either. It loses on the dependency — LazyFiles hard-depends on
  `Rclone_jll`, pinned to `1.74.3`, so every ChainTables install would download an
  rclone binary it never executes and inherit that artifact's platform matrix.
  Forty lines of cache is not worth it.
- **`AWS.jl`** (checked at 1.94.1) can send arbitrary headers and return a
  status as a value, and its dependency weight alone would not rule it out
  (ADR-0027). It fails the transport rule above: it has two retry layers, an
  outer one that is configurable (`AWSConfig(; max_attempts)`, retrying expired
  credentials, throttling and `RequestTimeout`) and an inner one in both the
  HTTP.jl and `Downloads` backends that is hardcoded to four attempts on connect
  errors, request errors and `5xx`, with one- to eight-second backoff, and
  cannot be turned off. Neither layer retries `409` or `412`, so the read-back
  stays correct under it; the cost is a second retry budget, hidden transient
  failures, and up to ~14 s of backoff per port call. Its URLs are also built
  as `https://s3.<region>.amazonaws.com/…` with no endpoint option, so a
  non-AWS endpoint (ADR-0016) would need its own path anyway.
- **`AWSS3.jl`** cannot send `If-None-Match` at all: `s3_put` builds its header
  dictionary internally and passes keyword arguments past it.
- **`CloudBase.jl`** has a clean, tested `awssign!`, but hard-depends on three
  jlls including `minio_jll`.
- **`HTTP.jl`** would work with `retry=false`, which is mandatory rather than
  optional: it treats PUT as idempotent and retries it on transport errors and
  `408`/`429`/`5xx` (checked at 2.5.5; `409` is not in the set), so out of the
  box it would re-issue the very request whose ambiguity the read-back exists
  to resolve. It is only a transport, though — the signer would still be ours,
  so it buys nothing over `Downloads`.

## Consequences

- **ChainTables adds no dependency for the transport** — stdlib plus the vendored
  encoder and the vendored signer (ADR-0022; this ADR first said *reduce to
  SQLite.jl*). No rclone binary, no version pin inherited from another package,
  and nothing between the chain and the bytes on the wire that we did not write.
  This is not a rule against dependencies; ADR-0027 sets the criterion, and the
  signer stays vendored because AWS.jl fails it.
- **The rclone ≥ 1.74 floor is no longer ours.** Issue #8 found that system rclone
  1.65.2 cannot reach the test bucket (`400 MissingNamespaceHeader`). AWS
  documents `x-amz-bucket-namespace` as a CreateBucket header and states that
  applications need no change to use an account-regional bucket, so that failure
  was most likely rclone's own bucket check rather than the data plane. Either
  way it leaves ChainTables's transport, and the platform question inherits nothing.
- **Issue #6's `--no-session` requirement is retired for ChainTables.** It existed
  because LazyFiles never reads `AWS_SESSION_TOKEN`; a signer of our own signs
  `x-amz-security-token`, so aws-vault sessions, SSO and MFA all work.
- **The key layout is free of filename rules.** LazyFiles rejected `:`, the
  Windows reserved device names, and trailing dots and spaces in any cached key,
  because its cache path had to be portable across operating systems. Our cache
  keeps the same directory shape, so the rule may be worth keeping by choice for
  the same reason — but it is now a choice, not a constraint, and the bucket
  layout question owns it.
- **The test substrate premise changes shape.** The in-process fake implements
  *our* port, not LazyFiles' extension interface, and is a supported test double
  rather than method piracy. To be faithful rather than merely working it must:
  refuse `put_object_if_absent` on an existing key; return `nothing` for absent
  and raise for failure, never conflating them; return listings **shuffled**, so
  a test that relies on order fails; report whole-second `modified` values that
  can **tie**; and match prefixes exactly (rule 6 above).
- **Cold-start replay loses rclone's parallel bulk transfer.** Fetching many
  records now means many ordinary HTTP GETs. That matters only if cold start turns
  out to be download-bound, which is the performance-envelope question the map has
  parked.
- **MinIO cannot be the double for the one behaviour the commit protocol rests
  on**: it supports `If-None-Match` but rejects the `*` wildcard, closed upstream
  as working as intended. Cloudflare R2 honours it; Backblaze B2 documents no
  conditional-write support at all. This is a fact for the S3-compatible-store
  scope question, and it is why the faithful double is an in-process fake rather
  than a local S3 server.
- **Issue #5's twenty gaps mostly stop being gaps rather than getting fixed.**
  ETag is not needed anywhere — there is no `If-Match`, and ADR-0006 verifies a
  cached record by rehashing it. Delimiter listing is wanted only by a future
  compactor. `start_after` is ours to provide. The one finding that survives
  intact is the sharpest one, and it is now our own rule: a never-re-validated
  cache is safe only for objects whose bytes cannot change.

**Amended (julia-style v1.0 adoption 4a, 2026-11-27)**: a failed request throws
`TransportError`, a `ChainTablesError` like every other error the package throws
(ADR-0020). It has the fields `method`, `url` (the signature of a presigned URL left
out), `status` (`nothing` when no response came: a connect failure, a timeout) and
`detail`, the code and message the server sent. It stays one type: the transport says
only whether the request succeeded, `status` decides whether the commit layer retries,
and the commit layer decides what the failure means.
