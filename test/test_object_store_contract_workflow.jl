# The contract of the object store port, over each store of the package. What one store
# does alone (signing, paging, escapes) is in that store's own file.
using Test
using ChainTables: CBOR, Credentials, S3ObjectStore, TransportError
using ChainTables.Testing: InMemoryObjectStore

include("fixtures/object_stores.jl")
include("fixtures/s3_server.jl")
include("fixtures/gateway.jl")
include("fixtures/gateway_double.jl")
include("fixtures/object_store_contract.jl")

const CREDENTIALS = Credentials("AKIATEST", "topsecret")
# Fewer than the listed keys, so that a listing takes more than one page.
const PAGE_SIZE = 2

function with_in_memory_store(f)
    store = InMemoryObjectStore()
    plant = (key, bytes) -> plant!(store, key, bytes)
    return f(StoreUnderTest(store, plant, (g, status) -> failing_store(g, store, status)))
end

function failing_store(f, store::InMemoryObjectStore, status)
    fail = (verb, key, phase) ->
    throw(TransportError(; method = string(verb), url = key, status))
    store.fault = fail
    try
        return f()
    finally
        store.fault = no_fault
    end
end

function with_s3_store(f)
    keywords = (; bucket = "bkt", credentials = CREDENTIALS, page_size = PAGE_SIZE)
    return with_s3_server(; keywords...) do server
        store = S3ObjectStore(
            server.bucket; server.region, server.credentials,
            endpoint = s3test_endpoint(server), path_style = true, timeout = 30,
        )
        plant = (key, bytes) -> s3test_store!(server, key, bytes)
        failing = (g, status) -> with_reply(g, [server], s3_failure(status))
        return f(StoreUnderTest(store, plant, failing))
    end
end

# The gateway takes puts and S3 the reads, so both fail.
function with_gateway_store(f)
    return with_gateway() do world
        world.s3.page_size = PAGE_SIZE
        plant = (key, bytes) -> s3test_store!(world.s3, key, bytes)
        failing = (g, status) ->
        with_reply(g, [world.s3, world.double], s3_failure(status))
        subject = StoreUnderTest(
            gateway_store(world), plant, failing;
            bytes = gwtest_record(ALICE), other_bytes = commented_record(ALICE),
        )
        return f(subject)
    end
end

s3_failure(status) = (status, [], s3test_error("Scripted", "a scripted failure"))

function with_reply(f, doubles, reply)
    foreach(double -> double.respond = _ -> reply, doubles)
    try
        return f()
    finally
        foreach(double -> double.respond = _ -> nothing, doubles)
    end
end

# Another record that the gateway takes from `user`.
function commented_record(user)
    record = CBOR.decode(gwtest_record(user))
    record["comment"] = "another record"
    return CBOR.encode(record)
end

@testset "the in-memory store keeps the object store contract" begin
    test_object_store_contract(with_in_memory_store)
end

@testset "the S3 store keeps the object store contract" begin
    test_object_store_contract(with_s3_store)
end

@testset "the gateway store keeps the object store contract" begin
    test_object_store_contract(with_gateway_store)
end
