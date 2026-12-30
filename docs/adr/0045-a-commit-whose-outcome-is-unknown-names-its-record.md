---
status: accepted
---

# A commit whose outcome is unknown names its record

`commit!` puts its record conditionally and reads the slot back (ADR-0010), so a
lost acknowledgement is settled inside the call. Some failures are not: the retries
are spent, the read-back itself fails, the call is interrupted, or the record lands
and the local copy's head is not written. The caller then sees an error and cannot
tell whether the commit happened. A client that retries its edits after such an
error writes them twice when the first record had landed, and its rebase sees its
own record as another client's. The record carries the
time it was built, so the caller cannot recompute its hash; only `commit!` holds it.

## Decision

Every failure once the put began, other than one that says the record was not
written, is raised as **`CommitOutcomeUnknownError`** with the chain id, the slot,
our record's transaction hash, `landed` and the failure as `cause`. After
`sync!(copy)`, the commit happened exactly when `commit_log(copy)` shows that hash
at that slot: the chain has no gaps and a slot holds one record (ADR-0002), so the
answer is exact, not a guess from author and time.

A failure that says the record was not written passes through unchanged: a
`ChainTablesError` (the gateway's refusal, a rewritten chain) and a client-error
`TransportError` that is not retried (403, 400). A 5xx, a 409 or a timeout proves
nothing, so retries spent on them are unknown, though the last read-back found the
slot empty. (*Amended by #110*: a refusal says so only of its own put, below.)

A failed head write is the same type with `landed = true`: the record is in the
chain, the next `sync!` applies it.

*Amended by #110*: **how a commit ends**, once its put began. After a put that did not
create the key, for whatever reason, unless the failure says that the record was not
written, the slot is read back, and what it holds decides:

| The read-back finds | The commit |
| --- | --- |
| our `transaction_hash` | committed |
| another `transaction_hash` | lost the race: `LostRaceError` |
| nothing | not landed so far: put again, bounded |
| no answer: the read-back failed, with any status | outcome unknown, `landed = nothing` |

- **A `412` whose read-back finds a record is terminal.** The put is not issued again,
  whichever record it is. A `412` alone is not a verdict: a put reported as timed out
  can land late, and the next attempt then gets a `412` for our own record.
- **An empty slot means "try again", never "not committed".** Once the attempts are
  spent the caller gets one of two answers. If any attempt ended in a 5xx, a 409, a 429
  or no response, the outcome is unknown, since that put may still land. If every
  attempt was a `412` with nothing in the slot, the store contradicts itself, and that
  is `RewrittenChainError`.
- **A refusal speaks only for its own put.** It says that the record was not written
  when the put itself was refused (a gateway's refusal, or a client error that is not
  retried) and no earlier attempt was left open. A `403` to the read-back, or to a
  gateway store's own check of a `200`, says nothing of a put that went before it. Nor
  does a refusal after an attempt that ended in a 5xx, a 409, a 429 or no response.
  Both are unknown, with the refusal as `cause`.
- **Anything else after the put began that is not proven unwritten is unknown**, and
  carries the chain id, the slot, our transaction hash and `landed`: `true` when the
  record is in the chain and only the head was not written, else `nothing`. It is
  never `false`: a record known not to be written has an error of its own.

How many attempts, and how long between them, is not part of the rule.

## Considered options

- **Return the hash on success only, raise the raw failure.** The hash is then lost
  exactly when it is needed. Rejected.
- **Let the caller match its record by author, host and time in the commit log.**
  The time is set inside `commit!`; two commits by one user from one host can only
  be told apart by guessing. Rejected.
- **Retry until the outcome is known.** An interrupt must stop the call, and a store
  that is down stays down; the caller decides when to look again. Rejected.

## Consequences

- The `TransportError` a caller saw after spent retries is now the `cause` of a
  `CommitOutcomeUnknownError`; its text is still in the message.
- `create_chain` is unchanged: its caller can see whether the chain exists.
