"""
    AbstractObjectStore

The interface of an object store: fetch one object, put one object only if its key is
absent, stat one key, list a prefix.

A store of your own implements `fetch_object`, `put_object_if_absent`, `stat_object`,
`list_objects` and `cache_namespace`. No verb has a fallback, so a store that leaves one
out fails with a `MethodError` at the first call. There is no delete. A failed request
throws `TransportError`.
"""
abstract type AbstractObjectStore end

"""
    PutOutcome(created, status)

What `put_object_if_absent` reports. `created` is `true` when the key did not exist and
now holds the bytes, and `false` only for a `412 Precondition Failed`.

`status` is the HTTP status that the transport saw. `created = false` must carry
`status = 412`. Any other is an `ArgumentError` from `create_chain`, and the `cause` of a
`CommitOutcomeUnknownError` from `commit!`.
After a `412` the bytes in the slot decide the outcome of a commit, not the status.

Examples: test/test_object_store_examples.jl
"""
struct PutOutcome
    created::Bool
    status::Int
end

"""
    ObjectMeta(key, size, modified)

What `stat_object` and `list_objects` report about one object: its key, its size in
bytes, and when it was last modified.

Examples: test/test_object_store_examples.jl
"""
struct ObjectMeta
    key::String
    size::Int64
    # Whole seconds since the Unix epoch, which is all that S3 promises. Two objects
    # written in one second tie, and nothing in the protocol orders by it.
    modified::Int64
end

"""
    fetch_object(store, key)

Return the bytes of the object at `key`, or `nothing` when no such key exists.

The bytes are the caller's own to change. One request, with no retry inside.

A failed request throws `TransportError`, with the response's `status`, or `nothing`
when no response came. It never returns `nothing`.

Examples: test/test_object_store_examples.jl
"""
function fetch_object end

"""
    put_object_if_absent(store, key, bytes)

Create `key` with `bytes` if and only if no such key exists, and return a `PutOutcome`.

The outcome has `created = false` only for a `412`, and then `status = 412`. The store
never replaces an existing key. This is the only verb that writes.

Every other failed request throws `TransportError`, with the response's `status`, or
`nothing` when no response came. `commit!` and `create_chain` put again after no
response, a `409`, a `429` or a `5xx`. They retry no other exception.

Any other `4xx` with `method = "PUT"`, or any other `ChainTablesError`, tells `commit!`
that this put wrote nothing. A store that may have written, and fails before it can say
so, throws `TransportError` with `status = nothing`.

Examples: test/test_object_store_examples.jl
"""
function put_object_if_absent end

"""
    stat_object(store, key)

Return the `ObjectMeta` of `key`, or `nothing` when no such key exists.

One request, with no retry inside.

A failed request throws `TransportError`, with the response's `status`, or `nothing`
when no response came. It never returns `nothing`.

Examples: test/test_object_store_examples.jl
"""
function stat_object end

"""
    list_objects(store, prefix; start_after = nothing)

Return the `ObjectMeta` of every object whose key starts with `prefix`, compared by
bytes.

The order is not promised. An empty listing is an empty vector.

A failed request throws `TransportError`, with the response's `status`, or `nothing`
when no response came.

- `start_after`: only keys that sort after it, in byte order.

Examples: test/test_object_store_examples.jl
"""
function list_objects end

# A store that returns another store's namespace would write over that store's cached
# files on every read, so there is no shared default (ADR-0040).
"""
    cache_namespace(store)

Return the directory of the record cache that holds what is read through `store`.

Two stores that may hold different objects under one bucket name and key return
different namespaces. A namespace is at most 12 characters of `a-z`, `0-9`, `.`, `_`
and `-`, and is not `attachments`. A store of your own must define a method: a `Chain`
over a store without one is refused with `ArgumentError`.

Examples: test/test_object_store_examples.jl
"""
function cache_namespace(store::AbstractObjectStore)
    T = nameof(typeof(store))
    throw(
        ArgumentError(
            "$T does not define ChainTables.cache_namespace, the record cache's " *
                "directory for objects read through it. Define " *
                "ChainTables.cache_namespace(::$T) to return a portable name of at " *
                "most $MAX_NAMESPACE_LENGTH characters that no other store holding " *
                "different objects under the same bucket and key returns"
        )
    )
end

"""
    record_author(store)

Return the name that a record committed through `store` carries as its author, or
`nothing` when there is none.

For a plain bucket it is `USER`, else `USERNAME`, from the environment. A gateway
store returns the caller's name from AWS and ignores the environment.

Examples: test/test_object_store_examples.jl
"""
function record_author(::AbstractObjectStore)
    user = get(ENV, "USER", get(ENV, "USERNAME", ""))
    return isempty(user) ? nothing : user
end

# The largest record that `commit!` and `create_chain` put through `store`, in bytes
# (ADR-0006). A gateway store has a lower cap (ADR-0028).
record_cap(::AbstractObjectStore) = Ops.MAX_RECORD_BYTES

# `list_objects` compares by bytes (ADR-0010): half of a multi-byte code point is a
# legal prefix, which `startswith` refuses.
function startswith_bytes(key::AbstractString, prefix::AbstractString)
    key_bytes, prefix_bytes = codeunits(key), codeunits(prefix)
    length(prefix_bytes) <= length(key_bytes) || return false
    return view(key_bytes, eachindex(prefix_bytes)) == prefix_bytes
end
