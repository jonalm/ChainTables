# A gateway bucket end to end, the one test only AWS can answer for ADR-0028, and the live
# coverage of `Bucket` and `Chain(bucket, prefix)` (ADR-0029): every commit's post-200
# read-back passing means the bucket and the gateway really are paired. Each testset writes a
# chain of its own under `<prefix>/<run id>/`, and its objects stay: the bucket's
# operator expires `<prefix>/` objects, or keeps them.
#
# It reads the store's internal fields and calls internals (`slot_key`,
# `request_headers`, `current_credentials`, `is_aws`), and puts by the writer's own
# credentials past the gateway: what AWS refuses there no API name can reach.
using Test
using ChainTables: ChainTables, AbstractObjectStore, Chain, LostRaceError, Ops, PutOutcome,
    TransportError, WriteBuilderError, WriteRefusedError, column!, commit!, create_chain,
    create_table!, fetch_object, head, insert_rows!, list_objects, open,
    put_object_if_absent, primary_key!, record_author, stat_object, sync!, table, verify,
    write_builder

include("../fixtures/live.jl")
include("../fixtures/gateway.jl")

const CONFIG = live_config(:gateway)
const OVER_THE_CAP = "x"^(4 * 1024 * 1024 + 100)
# the message names the store it was asked about: the hooked one
const CAP_REFUSAL = "the cap on a HookedGateway is 4194304 bytes (4 MiB)"
const POLICY_REFUSAL = "add the caller's name to the gateway policy"

# A gateway store that runs a hook ahead of each put, so a competing commit can land
# between a commit's preflight and its put.
struct HookedGateway{F} <: AbstractObjectStore
    inner::ChainTables.GatewayObjectStore
    before_put::F    # key -> nothing
end

ChainTables.is_aws(store::HookedGateway) = ChainTables.is_aws(store.inner)
ChainTables.record_cap(store::HookedGateway) = ChainTables.record_cap(store.inner)
ChainTables.record_author(store::HookedGateway) = record_author(store.inner)

function ChainTables.cache_namespace(store::HookedGateway)
    return ChainTables.cache_namespace(store.inner)
end

function ChainTables.fetch_object(store::HookedGateway, key::AbstractString)
    return fetch_object(store.inner, key)
end

function ChainTables.stat_object(store::HookedGateway, key::AbstractString)
    return stat_object(store.inner, key)
end

function ChainTables.list_objects(
        store::HookedGateway, prefix::AbstractString; start_after = nothing,
    )
    return list_objects(store.inner, prefix; start_after)
end

function ChainTables.put_object_if_absent(store::HookedGateway, key::AbstractString, bytes)
    store.before_put(key)
    return put_object_if_absent(store.inner, key, bytes)
end

# Commit `w` ahead of the first put the hook sees, and keep its outcome in `won`.
function land_once!(won, w)
    won[] === nothing && (won[] = commit!(w))
    return nothing
end

function create_samples!(local_copy)
    w = write_builder(local_copy)
    create_table!(w, :samples) do t
        column!(t, :id, Int64)
        column!(t, :note, String)
        primary_key!(t, :id)
    end
    insert_rows!(w, :samples, [(id = 1, note = "live"), (id = 2, note = "gateway")])
    return commit!(w; comment = "the live gateway test")
end

function notes_builder(local_copy, id, note)
    w = write_builder(local_copy)
    insert_rows!(w, :samples, [(; id, note)])
    return w
end

notes(local_copy) = [row.note for row in table(local_copy, :samples)]

author_of(store, key, slot) = Ops.decode_record(fetch_object(store, key); slot).client.user

# A copy of the live chain whose store runs `before_put` ahead of each put.
function hooked_copy(live, before_put, name)
    (; bucket, chain, dir) = live
    store = HookedGateway(chain.store, before_put)
    hooked = Chain(bucket, chain.prefix; store, cache_dir = joinpath(dir, "cache"))
    return open(hooked, joinpath(dir, name))
end

# A Lambda Invoke event that names `forged` as the IAM caller, bypassing the function URL.
function forged_invoke_event(forged, key)
    request = """"requestContext":{"http":{"method":"PUT","path":"/"},""" *
        """"authorizer":{"iam":{"userArn":"$forged"}}}"""
    return """{$request,"rawQueryString":"key=$key","body":"","isBase64Encoded":false}"""
end

# The AWS CLI's stderr from a direct Invoke of the gateway function with `event`.
function invoke_gateway(event, dir)
    invoke = `aws lambda invoke --profile $(CONFIG.profile) --region $(CONFIG.region)
              --function-name $(CONFIG.function) --cli-binary-format raw-in-base64-out
              --payload $event $(joinpath(dir, "invoke.json"))`
    err = IOBuffer()
    process = run(pipeline(ignorestatus(invoke); stdout = devnull, stderr = err))
    return (; succeeded = success(process), stderr = String(take!(err)))
end

@testset "Chain over a gateway bucket builds an AWS gateway store" begin
    with_live_chain(CONFIG) do live
        @test live.chain isa Chain{ChainTables.GatewayObjectStore}
        @test ChainTables.is_aws(live.chain.store)
    end
end

@testset "record_author names the profile's caller under its session's key" begin
    with_live_chain(CONFIG) do live
        store = live.chain.store
        author = record_author(store)
        @test author isa String
        @test !isempty(author)
        credentials = ChainTables.current_credentials(store.s3)
        @test store.author_memo.access_key_id == credentials.access_key_id
    end
end

@testset "request_headers signs a session's token, and only a session's" begin
    with_live_chain(CONFIG) do live
        s3 = live.chain.store.s3
        session = ChainTables.current_credentials(s3).session_token !== nothing
        key = ChainTables.slot_key(live.chain, 0)
        headers = Dict(ChainTables.request_headers(s3, "GET", key).headers)
        @test haskey(headers, "x-amz-security-token") == session
        @test occursin("x-amz-security-token", headers["authorization"]) == session
    end
end

@testset "create_chain writes a genesis that names its author through the gateway" begin
    with_live_chain(CONFIG) do live
        (; chain) = live
        store = chain.store
        key = ChainTables.slot_key(chain, 0)
        @test fetch_object(store, key) === nothing
        @test stat_object(store, key) === nothing
        @test isempty(list_objects(store, chain.prefix * "/"))
        @test create_chain(chain).slot == 0
        genesis = fetch_object(store, key)
        @test author_of(store, key, 0) == record_author(store)
        meta = stat_object(store, key)
        @test meta.key == key
        @test meta.size == length(genesis)
        @test abs(meta.modified - time()) < 300
        @test [m.key for m in list_objects(store, chain.prefix * "/")] == [key]
    end
end

@testset "put_object_if_absent by the writer itself is denied by the bucket" begin
    with_live_chain(CONFIG) do live
        store = live.chain.store
        key = ChainTables.slot_key(live.chain, 0)
        record = gwtest_record(record_author(store))
        direct_put = () -> put_object_if_absent(store.s3, key, record)
        err = (@test_throws TransportError "AccessDenied" direct_put()).value
        @test err.status == 403
        @test stat_object(store, key) === nothing
    end
end

@testset "put_object_if_absent through the gateway refuses a taken slot" begin
    with_live_chain(CONFIG) do live
        (; chain) = live
        store = chain.store
        create_chain(chain)
        key = ChainTables.slot_key(chain, 0)
        genesis = fetch_object(store, key)
        record = gwtest_record(record_author(store))
        @test put_object_if_absent(store, key, record) == PutOutcome(false, 412)
        @test fetch_object(store, key) == genesis
    end
end

@testset "put_object_if_absent through the gateway refuses another author" begin
    with_live_chain(CONFIG) do live
        (; chain) = live
        store = chain.store
        author = record_author(store)
        create_chain(chain)
        key = ChainTables.slot_key(chain, 1)
        record = gwtest_record(author * ".impostor")
        gateway_put = () -> put_object_if_absent(store, key, record)
        err = (@test_throws WriteRefusedError "author_mismatch" gateway_put()).value
        @test (err.reason, err.key, err.caller) == ("author_mismatch", key, author)
        @test startswith(
            err.detail,
            "the record names '$author.impostor' as client.user but the caller is '$author'",
        )
        @test stat_object(store, key) === nothing
    end
end

@testset "commit! lands a record naming its author that another copy syncs" begin
    with_live_chain(CONFIG) do live
        (; chain, dir) = live
        create_chain(chain)
        writer = open(chain, joinpath(dir, "writer"))
        @test sync!(writer).slot == 0
        done = create_samples!(writer)
        @test done.slot == 1
        key = ChainTables.slot_key(chain, 1)
        @test author_of(chain.store, key, 1) == record_author(chain.store)
        reader = open(chain, joinpath(dir, "reader"))
        @test sync!(reader) == (; applied = 2, slot = 1, done.transaction_hash)
        @test notes(reader) == ["live", "gateway"]
        @test verify(reader; full = true) === nothing
        close(reader)
        close(writer)
    end
end

@testset "commit! loses to a record that lands while its put is in flight" begin
    with_live_chain(CONFIG) do live
        (; chain, dir) = live
        created = create_chain(chain)
        winner = open(chain, joinpath(dir, "winner"))
        sync!(winner)
        create_samples!(winner)
        winning = notes_builder(winner, 3, "from the winner")
        won = Ref{Any}(nothing)
        loser = hooked_copy(live, key -> land_once!(won, winning), "loser")
        @test sync!(loser).slot == 1
        losing = notes_builder(loser, 4, "from the loser")
        err = (@test_throws LostRaceError "This builder is spent." commit!(losing)).value
        @test won[].slot == 2
        @test (err.chain_id, err.slot) == (created.chain_id, 2)
        @test err.transaction_hash == won[].transaction_hash
        @test head(loser).slot == 1
        @test notes(loser) == ["live", "gateway"]
        @test sync!(loser).slot == 2
        @test notes(loser) == ["live", "gateway", "from the winner"]
        @test_throws WriteBuilderError "this builder is spent" commit!(losing)
        close(winner)
        close(loser)
    end
end

@testset "aws lambda invoke of the gateway function is denied for a forged caller" begin
    with_live_chain(CONFIG) do live
        store = live.chain.store
        author = record_author(store)
        key = ChainTables.slot_key(live.chain, 0)
        forged = "arn:aws:sts::111122223333:assumed-role/forged/$author.impostor"
        reply = invoke_gateway(forged_invoke_event(forged, key), live.dir)
        @test !reply.succeeded
        @test occursin("AccessDeniedException", reply.stderr)
        @test stat_object(store, key) === nothing
    end
end

@testset "create_chain under a prefix the policy does not list is refused" begin
    with_live_chain(CONFIG; prefix = CONFIG.unlisted_prefix) do live
        (; chain) = live
        store = chain.store
        err = (@test_throws WriteRefusedError POLICY_REFUSAL create_chain(chain)).value
        @test (err.reason, err.slot, err.caller) == ("not_allowed", 0, record_author(store))
        @test err.key == ChainTables.slot_key(chain, 0)
        @test err.gateway == store.function_url
        @test err.chain_id isa String
        @test stat_object(store, err.key) === nothing
    end
end

@testset "commit! refuses a record over the gateway's cap before any put" begin
    with_live_chain(CONFIG) do live
        (; chain, dir) = live
        create_chain(chain)
        writer = open(chain, joinpath(dir, "writer"))
        sync!(writer)
        create_samples!(writer)
        close(writer)
        puts = Ref(0)
        local_copy = hooked_copy(live, key -> (puts[] += 1; nothing), "copy")
        sync!(local_copy)
        w = notes_builder(local_copy, 3, OVER_THE_CAP)
        @test_throws WriteBuilderError CAP_REFUSAL commit!(w)
        @test puts[] == 0
        @test head(local_copy).slot == 1
        @test stat_object(chain.store, ChainTables.slot_key(chain, 2)) === nothing
        close(local_copy)
    end
end
