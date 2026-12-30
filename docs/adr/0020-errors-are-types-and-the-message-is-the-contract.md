---
status: accepted
---

# Errors are types, and the message is the contract

Every failure ChainTables raises is a concrete type under one abstract supertype,
`ChainTables.ChainTablesError <: Exception`, and every type's **message** is held to a
three-part contract: what happened, the evidence, and the next move — naming the
function to call, where there is one.

The contract spans two levels. **Across implementations**, it is each error's
**kind** and its **structured fields**: another implementation of the format
raises the same kind, with the same fields, in the same condition, however its
language spells an error. **The kind names in the table are normative.** They
were derived from the Julia type's name without `Error`, in snake case, with an
acronym as one word (`AttachmentURLExpiredError` is `attachment_url_expired`,
not `attachment_u_r_l_expired`); a new kind is added to the table, not derived. A
field that holds a `reason` takes only the values listed under **Reason values**
below; each kind's list is closed unless its row says it is open, and only
`write_refused`'s is. A field that holds a host-language value is marked *binding*
in the table: its presence is the Julia binding's, and another binding carries
its own language's equivalent or none. **The message text**, and the Julia type
and function names in the table, are **the Julia binding's contract**: another
binding writes its own messages, naming its own functions.

| error | kind: fields | raised by | the user's next move |
|---|---|---|---|
| `StaleHeadError` | `stale_head`: `path`, `chain_id`, `slot`, `chain_slot`, `reason` | commit | sync, recompute the row set, build again |
| `LostRaceError` | `lost_race`: `bucket`, `prefix`, `chain_id`, `slot`, `transaction_hash`, `reason` | commit, create_chain | the same — another client took the slot |
| `WriteBuilderError` | `write_builder`: none | the write builder | fix the call |
| `PinnedCopyError` | `pinned_copy`: `path`, `slot` | sync, write_builder, commit | `unpin!`, or use a live copy |
| `FingerprintMismatchError` | `fingerprint_mismatch`: `path`, `chain_id`, `slot`, `expected`, `computed` (fingerprints), `record_client`, `this_client` (the record's `client` map and this client's own, as ADR-0006 defines it) | apply, commit pre-check, verify | `repair!(copy)` |
| `DivergenceError` | `divergence`: `path`, `chain_id`, `slot`, `expected`, `computed` (fingerprints), `tables` | repair | this machine cannot reproduce the chain |
| `UnsupportedStoreError` | `unsupported_store`: `endpoint` | commit, create_chain | use AWS, or set `assume_first_writer_wins` |
| `RewrittenChainError` | `rewritten_chain`: `path`, `bucket`, `prefix`, `chain_id`, `slot`, `expected`, `found` (transaction hashes) | sync, commit, create_chain, repair, commit_log, as_of, slot_at: any fetch whose bytes contradict what the copy applied; from commit and create_chain also a put refused as existing (`412`) at every attempt while the slot reads empty (ADR-0045) | stop; the bucket was written from outside the protocol |
| `ChainNotFoundError` | `chain_not_found`: `bucket`, `prefix` | sync, as_of, slot_at | wrong bucket or prefix, **or** a truncated chain |
| `NotALocalCopyError` | `not_a_local_copy`: `path`, `file`, `reason` | open | this file is not ours |
| `LayoutVersionError` | `layout_version`: `path`, `file` | open | a newer client wrote it; rebuild, or upgrade |
| `WrongChainError` | `wrong_chain`: `path`, `bucket`, `prefix`, `bound`, `opened` (chain ids) | open, sync | this copy belongs to another chain |
| `LocalCopyInconsistentError` | `local_copy_inconsistent`: `path`, `chain_id`, `slot`, `file`, `reason` | open, load | a damaged copy — a head not self-consistent, or a table file whose bytes do not hash to its name: `repair!(copy)`; no readable head: delete the directory and sync |
| `MalformedRecordError` | `malformed_record`: `chain_id`, `slot`, `op` | apply | none under this format version: the committer had a bug, the chain is dead beyond that slot (ADR-0025) |
| `WriteRefusedError` | `write_refused`: `chain_id`, `slot`, `key`, `gateway`, `caller`, `reason` | commit, create_chain, put_attachment, touch_attachment | stop and have a person act: the bucket's operator adds the name to the gateway policy, grants the writer permission set or redeploys a gateway with no mint route (`"no_mint_route"`), or a mismatch is reported as a bug — `reason` says which (ADR-0028, ADR-0046) |
| `GatewayMismatchError` | `gateway_mismatch`: `chain_id`, `slot`, `key`, `bucket`, `gateway` | commit, create_chain, put_attachment, touch_attachment | the gateway fills another bucket than the one this chain reads, minted a URL outside it, or mints again after S3 refused an upload as present (412) instead of answering `present`: pair the bucket with its own gateway, as one `Bucket` (ADR-0029, ADR-0046); or it minted the headers S3 checks missing, wrong or more than once, or a URL with no signature: the bucket's operator redeploys it (`gateway/deploy.sh`, ADR-0046) |
| `CommitOutcomeUnknownError` | `commit_outcome_unknown`: `bucket`, `prefix`, `chain_id`, `slot`, `transaction_hash`, `landed`, `cause` (*binding*: a Julia `Exception`, the failure that stopped the commit) | commit | the put of the record began and the failure does not say whether it landed: `sync!(copy)`, then the commit happened exactly when the copy's record at `slot` has `transaction_hash`; the builder is spent (ADR-0045) |
| `RecordCacheError` | `record_cache`: `chain_id`, `slot`, `path`, `expected`, `found` (transaction hashes) | verify (full) | the record cache, not the chain, lacks or has damaged a record: `repair!(copy)` fetches it again (ADR-0040, amended) |
| `AttachmentChangedError` | `attachment_changed`: `bucket`, `key` | put_attachment | the bytes sent do not hash to the attachment's key (S3's `BadDigest`): the file changed between hashing and upload; stop whatever writes it, and put it again (ADR-0046) |
| `AttachmentURLExpiredError` | `attachment_url_expired`: `key`, `gateway`, `expires`, `reason` | put_attachment | the URL the gateway minted expired, and the message says why: the upload outlasted it (put again over a faster link; a `capped` URL may come longer from another put), the process waited past its life before uploading, or S3 called it expired early (a clock off at the gateway or S3); nothing was stored (ADR-0046) |
| `AttachmentAbsentError` | `attachment_absent`: `bucket`, `prefix`, `chain_id`, `key` | touch_attachment, attachment, repair! | the chain's store holds no such attachment — never put, or deleted after its retention ended: whoever holds the file puts it again; a reader without it cannot. `repair!` raises it once after its pass, naming every confirmed hash gone, whose markers it removed (ADR-0046) |
| `AttachmentDigestError` | `attachment_digest`: `bucket`, `prefix`, `chain_id`, `key`, `found`, `size` | attachment, repair! | the store returned bytes that do not hash to the attachment's key, and nothing was cached; or, on a cache hit, the store's size differs from a cached file that hashes right, which is kept: stop, the bucket was written from outside the protocol (ADR-0046) |
| `AttachmentCacheError` | `attachment_cache`: `bucket`, `prefix`, `chain_id`, `key`, `path` | attachment, verify (full) | the attachment cache's file does not hash to its name (a file that does, beside a sidecar that disagrees, has the sidecar rewritten), or changed while it was being hashed, because something other than ChainTables writes the cache: stop that; delete the file and its `.meta`, always safe, and the next read fetches it again; from `verify`, `repair!(copy)` does that for the confirmed hashes (ADR-0046) |
| `TransportError` | `transport`: `method`, `url`, `status` | a request of any object store | `status` decides: no response, a `5xx`, a `409` or a `429` may pass, and `commit!` has retried it already, so run the call again later; any other status will not, so check the credentials, the bucket and its region (ADR-0010) |
| `CredentialsExportError` | `credentials_export`: `profile`, `role`, `account`, `reason` | a credentials callable from `sso_credentials` | `reason` says which: log in (`aws sso login`); have an Identity Center admin assign the profile's role; or update the AWS CLI, whose output this client cannot read |
| `LoginError` | `login`: `profile`, `command` | sso_login | run the command in a terminal to see what the AWS CLI says |
| `GatewaySessionEndingError` | `gateway_session_ending`: `key`, `gateway` | put_attachment, touch_attachment | the gateway's execution environment is too old to sign a URL (`503 session_ending`); not retried, since a retry now most likely meets the same environment: put again later, once Lambda has replaced it; nothing was stored (ADR-0046, #94) |

### Reason values

Every value a `reason` field takes, across implementations. A value is part of
the format's error contract: adding one is additive, removing or renaming one is
breaking. In the Julia binding a value is a `Symbol`, except `write_refused`'s,
which are `String`s.

| kind | `reason` values |
|---|---|
| `stale_head` | `builder_behind_copy` (`slot` is the builder's head, `chain_slot` the copy's); `copy_behind_chain` (`slot` is the copy's head, `chain_slot` the chain's) |
| `lost_race` | `slot_taken` (from commit); `chain_exists` (from create_chain) |
| `not_a_local_copy` | `not_a_directory`; `no_layout`; `foreign_head` (ADR-0023) |
| `local_copy_inconsistent` | `no_usable_head`; `table_file_missing`; `table_file_hash`; `table_file_not_canonical`; `row_slot_above_head` |
| `write_refused` | the gateway's code: `not_allowed`; `author_mismatch`; `s3_refused`. Set by the client: `forbidden` (a `403` with no gateway code, AWS's own before the gateway ran); `no_mint_route` (a gateway deployed before attachments); `not_allowed` (the caller is neither an IAM user nor an assumed role, so it has no name a policy could allow) (ADR-0028, ADR-0046). **Open:** any other gateway code (`[A-Za-z0-9_]*`) on a `403` is passed through as `reason` unchanged, and the message says the client does not know it; another code on any other status is a `transport` error, not this one. |
| `attachment_url_expired` | `expired_before_upload`; `outlasted`; `expired_early` (ADR-0046) |
| `credentials_export` | `login_needed`; `role_not_assigned`; `unreadable_output` |

ADR-0023 and ADR-0014 both close by saying each failure must be
*distinguishable* and that the names were issue #16's. This is that list
(`ForeignLibraryError`, once here, left with ADR-0022; `WriteRefusedError`
added by ADR-0028 for a gateway bucket's refusal, one type with a `reason`
field because the caller's branch is the same for every reason;
`GatewayMismatchError` added by ADR-0029, a type of its own because nothing was
refused and the next move is the configuration's; `RecordCacheError` added by
ADR-0040, because a damaged record cache is not a damaged chain or copy;
`AttachmentChangedError` and `AttachmentURLExpiredError` added by ADR-0046,
because the next move for each is to put the attachment again, which is
neither a refusal nor a mismatch; `AttachmentAbsentError` added with
`touch_attachment`, because an attachment gone from the store is neither the
chain's absence nor a damaged copy; `AttachmentDigestError` and
`AttachmentCacheError` added with `attachment`, the first because bad bytes in
the store are not a rewritten chain, the second because `RecordCacheError`'s
evidence, a slot and a transaction hash, does not fit an attachment;
`CommitOutcomeUnknownError` added by ADR-0045, because a failure after the put began
leaves the outcome to be read from the chain;
`GatewaySessionEndingError` added by #94, because its next move is to wait,
which a retryable `TransportError` cannot say; `TransportError`,
`CredentialsExportError` and `LoginError` added with the adoption of the julia-style
skill (v1.0), the first because it was outside this list, the other two because the
credentials of a profile were an `ErrorException`).

## Why types at all, when the message is the target

The project's standing rule is that a message which explains the problem to a
user is a better test target than an exception type. That rule decides what goes
*in* the message; it does not decide how many types there are. The types here are
not documentation — they are the axis a caller branches on, and the table's last
column is what distinguishes them. A single type carrying `kind::Symbol` was
rejected for that reason: it makes the branch a value comparison that no method
table checks, and it makes a typo in a `kind` silently match nothing.

The four `open`-time failures are kept apart rather than folded into one
`LocalCopyError`, even though their messages would already distinguish them:
`LayoutVersionError` is recovered by rebuilding, `WrongChainError` means the
wrong file was opened, and those are different actions.

**There is no `isrecoverable` predicate.** Nothing in this design retries a
builder or a lost race — ADR-0002 raises on a lost race and never re-runs a
builder; only a retryable `TransportError` is retried, inside one request
(ADR-0010) — so
the type is the whole signal, and a predicate would only invite a retry loop
around the one thing that must not have one.

## The message contract

Three parts, in order:

1. **What happened**, in the glossary's words — *state fingerprint mismatch*,
   *rewritten chain*, *divergence*.
2. **The evidence**, as both message text and fields on the exception: chain id,
   slot, expected against computed, and for a fingerprint mismatch the record's
   `client.lib` and `client.julia` against this machine's — ADR-0006's and
   ADR-0022's named forensics, which are useless if only the type carries them.
3. **The next move**, naming the function: `repair!(copy)`, `unpin!(copy)`,
   `sync!(copy)`, or the field to set.

**How the message is built** (amended 2026-11-25, with the adoption of the julia-style
skill (v1.0)). `showerror` builds the message from the exception: a summary of what
happened, fixed per type; `detail`, the text that no field holds, when there is any;
one line per evidence field that is set; and the next move. Where the next move
depends on the case, `showerror` looks it up by the type's `reason` field. No type
holds the message as a field: a caller reads the evidence fields and `detail`, and
`sprint(showerror, e)` gives the text. Every evidence field is a keyword of the
type's constructor.

```
StaleHeadError: the write builder's head is behind the chain.
  chain_id = AAAQEAYEAUDAOCAJBIFQYDIOB4
  slot = 1
  chain_slot = 2
Run `sync!(copy)`, recompute the row set and build again with `write_builder(copy)`. This builder is spent.
```

Two messages are deliberately uncertain and must stay that way.
`ChainNotFoundError` cannot tell a wrong prefix from a truncated chain — ADR-0006
left "empty chain" and "missing prefix" indistinguishable on purpose — so it
names both and claims neither. `DivergenceError` reports that this machine cannot
reproduce the chain; it does not guess which side is right.

Every error type carries a `@test_throws "…"` test against its message text, not
only against its type. A message is only a contract if something fails when it
rots.

## `verify` raises rather than returning a `Bool`

`verify(copy)` returns `nothing` on success and raises
`FingerprintMismatchError` otherwise. A `Bool` return is ignorable, and an
ignored verification is exactly the silent divergence the whole design exists to
prevent. `verify(copy; full = true)` puts the bisected first bad slot in the
exception's fields and in its message, rather than returning it, for the same
reason.

`repair!` is the one function that returns a report — `(; slot, files_rewritten, attachments_repaired)`,
since ADR-0023 made repair an in-place rewrite of mismatching table files (this
ADR first returned a rebuilt-to slot and a count of recreated local indexes,
which left with ADR-0022) — because it succeeded at something the user asked
for and the counts are what they will want to see. It raises `DivergenceError`
when the fresh replay reproduces the mismatch.

## Considered options

- **One type with a `kind::Symbol`.** Rejected above.
- **Grouping by action** — five types, one per "what you must do now". Rejected:
  the actions are not stable (a future `repair!` variant would move a condition
  between groups, changing a type), and two conditions sharing an action still
  differ in what the user must go and look at.
- **Reusing `ArgumentError` and friends** for builder rejections. Rejected: a
  builder rejection is the error a user meets most often, and it is where the
  most specific message in the package lives.

## Consequences

- **Adding a condition adds a type**, which is additive and breaks no caller. A
  condition removed is a breaking change, correctly.
- **The taxonomy is testable as a whole**: every type in the table has a test
  that provokes it, which is also the list of failures the build effort owes.
- **Messages are part of the Julia binding's public surface.** Rewording one is
  a documented change, not a cosmetic edit. A kind or a field is part of every
  implementation's: adding one is additive, and removing or renaming one is a
  breaking change to the format's error contract.
