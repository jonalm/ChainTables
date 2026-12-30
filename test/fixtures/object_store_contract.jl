# What every object store must do (ADR-0010, ADR-0016, ADR-0040), checked over any store.
# The keys and bytes come with the store, since a gateway takes only slots and records.
using Test
using ChainTables: ObjectMeta, PutOutcome, TransportError, cache_namespace, fetch_object,
    list_objects, put_object_if_absent, stat_object

# The keys that a listing is asked of, planted behind the store: `_` sorts after the
# digits, and `é` is two bytes.
const LISTED_UNDER_P =
    ["p/000000000001", "p/000000000002", "p/000000000003", "p/_reserved"]
const LISTED_UNDER_E_ACUTE = ["é/000000000001"]
const LISTED_ELSEWHERE = ["q/000000000001"]

const LISTINGS = [
    (name = "a prefix", prefix = "p/", start_after = nothing, keys = LISTED_UNDER_P),
    (name = "a prefix that no key has", prefix = "z", start_after = nothing, keys = []),
    (
        name = "half of a code point", prefix = String([0xc3]), start_after = nothing,
        keys = LISTED_UNDER_E_ACUTE,
    ),
    (
        name = "the plain letter of an accented one", prefix = "e", start_after = nothing,
        keys = [],
    ),
    (
        name = "after a key that is there", prefix = "p/", start_after = "p/000000000002",
        keys = LISTED_UNDER_P[3:4],
    ),
    (
        name = "after a key that is not there", prefix = "p/",
        start_after = "p/0000000000025", keys = LISTED_UNDER_P[3:4],
    ),
    (
        name = "after the last key", prefix = "p/", start_after = "p/_reserved", keys = [],
    ),
    (
        name = "after a key before the prefix", prefix = "p/", start_after = "a",
        keys = LISTED_UNDER_P,
    ),
]

# A `409` is a failure like any other, not a `created = false`.
const FAILED_STATUSES = (409, 503)

"""
    StoreUnderTest(store, plant!, failing; key, bytes, other_bytes)

A fresh, empty store, and what the contract needs to test it.

- `plant!(key, bytes)`: places an object behind the store.
- `failing(f, status)`: runs `f()` while every request is answered with `status`.
  `nothing` skips the test of failures.
- `key`, `bytes`, `other_bytes`: a key that the store takes, and two bodies.
"""
struct StoreUnderTest{S, P, F, B}
    store::S
    plant!::P
    failing::F
    key::String
    bytes::B
    other_bytes::B
end

function StoreUnderTest(
        store, plant!, failing; key = "p/000000000001", bytes = Vector{UInt8}("one"),
        other_bytes = Vector{UInt8}("another"),
    )
    return StoreUnderTest(store, plant!, failing, key, bytes, other_bytes)
end

"""
    test_object_store_contract(with_store)

Run the contract over the stores that `with_store(f)` makes: each call of it runs
`f(subject)` on the `StoreUnderTest` of a store that shares no object with another.
"""
function test_object_store_contract(with_store)
    @testset "an absent key is nothing, and an empty listing is an empty vector" begin
        with_store(test_absent)
    end
    @testset "a put creates a key that every read then finds" begin
        with_store(test_created)
    end
    @testset "a put to a key that is there answers 412 and changes nothing" begin
        with_store(test_not_replaced)
    end
    @testset "the bytes put and the bytes fetched are the caller's own" begin
        with_store(test_bytes_are_copied)
    end
    @testset "a listing of $(case.name)" for case in LISTINGS
        with_store(subject -> test_listing(subject, case))
    end
    @testset "a request answered $status throws TransportError" for status in
        FAILED_STATUSES
        with_store(subject -> test_failure(subject, subject.failing, status))
    end
    @testset "the cache namespace is a short portable name of one store" begin
        with_store(one -> with_store(other -> test_namespaces(one.store, other.store)))
    end
    return nothing
end

function test_absent((; store, key)::StoreUnderTest)
    @test fetch_object(store, key) === nothing
    @test stat_object(store, key) === nothing
    @test list_objects(store, "p/") == ObjectMeta[]
    return nothing
end

function test_created((; store, key, bytes)::StoreUnderTest)
    before = floor(Int64, time())
    @test put_object_if_absent(store, key, bytes).created
    after = floor(Int64, time())
    @test fetch_object(store, key) == bytes
    meta = stat_object(store, key)
    @test meta isa ObjectMeta
    @test (meta.key, meta.size) == (key, length(bytes))
    @test before <= meta.modified <= after
    @test list_objects(store, "p/") == [meta]
    return nothing
end

function test_not_replaced((; store, key, bytes, other_bytes)::StoreUnderTest)
    put_object_if_absent(store, key, bytes)
    @test put_object_if_absent(store, key, other_bytes) == PutOutcome(false, 412)
    @test fetch_object(store, key) == bytes
    @test stat_object(store, key).size == length(bytes)
    return nothing
end

function test_bytes_are_copied((; store, key, bytes)::StoreUnderTest)
    input = copy(bytes)
    put_object_if_absent(store, key, input)
    input[1] ⊻= 0xff
    fetched = fetch_object(store, key)
    @test fetched == bytes
    fetched[1] ⊻= 0xff
    @test fetch_object(store, key) == bytes
    return nothing
end

function test_listing((; store, plant!, bytes)::StoreUnderTest, case)
    foreach(
        key -> plant!(key, bytes),
        [LISTED_UNDER_P; LISTED_UNDER_E_ACUTE; LISTED_ELSEWHERE],
    )
    listed = list_objects(store, case.prefix; case.start_after)
    @test sort([meta.key for meta in listed]) == case.keys
    @test listed == [stat_object(store, meta.key) for meta in listed]
    return nothing
end

function test_failure(subject::StoreUnderTest, failing, status)
    (; store, key, bytes, other_bytes) = subject
    # A read that fails on a key that is there, and on one that is not, is no answer.
    calls = [
        (name = "fetch_object", call = () -> fetch_object(store, key)),
        (name = "stat_object", call = () -> stat_object(store, key)),
        (name = "list_objects", call = () -> list_objects(store, "p/")),
        (name = "put_object_if_absent", call = () -> put_object_if_absent(store, key, bytes)),
    ]
    @testset "$(case.name)" for case in calls
        failing(status) do
            err = @test_throws TransportError "status = $status" case.call()
            @test err.value.status == status
        end
    end
    @test fetch_object(store, key) === nothing
    @test put_object_if_absent(store, key, other_bytes).created
    return nothing
end

function test_failure(subject::StoreUnderTest, ::Nothing, status)
    @info "$(nameof(typeof(subject.store))) has no way to fail: not tested" status
    @test_skip "a request answered $status throws TransportError"
    return nothing
end

function test_namespaces(one, other)
    namespace = cache_namespace(one)
    @test occursin(r"^[a-z0-9._-]{1,12}$", namespace)
    @test namespace != "attachments"
    @test cache_namespace(one) == namespace
    @test cache_namespace(other) != namespace
    return nothing
end
