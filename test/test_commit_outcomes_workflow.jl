using Test
using ChainTables: ChainTables, CommitOutcomeUnknownError, Ops, RewrittenChainError,
    TransactionHash, TransportError, WriteBuilderError, WriteRefusedError, commit!, commit_log, delete_rows!, head,
    insert_rows!, sync!, write_builder

include("fixtures/chain_copies.jl")
include("fixtures/object_stores.jl")
include("fixtures/forged_records.jl")

const RETRIED_STATUSES = [nothing, 500, 502, 503, 504, 409, 429]
const REFUSED_STATUSES = [400, 403, 404, 412, 413]
const UNAVAILABLE = TransportError(;
    method = "PUT", url = "p/000000000002", status = 503,
    detail = "ServiceUnavailable: Service Unavailable",
)
const NO_RESPONSE =
    TransportError(; method = "PUT", url = "p/000000000002", status = nothing)
const FORBIDDEN_READ =
    TransportError(; method = "GET", url = "p/000000000002", status = 403)
# Each says that its own put was not written, and nothing of an earlier one.
const REFUSALS = [
    TransportError(; method = "PUT", url = "p/000000000002", status = 403),
    WriteRefusedError(; key = "p/000000000002", reason = "forbidden", detail = "403"),
]
const THREE_SAMPLES = [(1, "a", 1.5), (2, "b", missing), (3, "3", 3.0)]

head_files(local_copy) = sort(readdir(joinpath(local_copy.path, "heads")))
table_files(local_copy) = sort(readdir(joinpath(local_copy.path, "tables")))
on_disk(local_copy) = (head_files(local_copy), table_files(local_copy), head(local_copy))
n_puts(store, slot) = n_requests(store, :put_object_if_absent, slot_key(slot))

# The sweep takes files, and a directory that is not empty cannot be deleted as one.
function plant_unsweepable!(path)
    mkpath(path)
    write(joinpath(path, "kept"), "")
    return nothing
end

const CASES_OF_A_FAILED_SWEEP = [
    (
        name = "the put is answered", after_put = () -> nothing, landed = true,
        message = "the record is in the chain",
    ),
    (
        name = "the answer is lost", after_put = () -> throw(ErrorException("dropped")),
        landed = nothing, message = "cause = dropped",
    ),
]

function sample_builder(local_copy, id)
    w = write_builder(local_copy)
    insert_rows!(w, :samples, [(; id, label = string(id), mass = Float64(id))])
    return w
end

@testset "a put that fails with a status that may be retried is issued again" begin
    @testset "status $(repr(status))" for status in RETRIED_STATUSES
        with_samples_copy() do local_copy
            store = local_copy.chain.store
            failure = TransportError(; method = "PUT", url = slot_key(2), status)
            store.fault = LostPuts(1, failure)
            @test commit_sample!(local_copy, 3).slot == 2
            @test n_puts(store, 2) == 2
        end
    end
end

@testset "a put that the store refuses is not issued again" begin
    @testset "status $status" for status in REFUSED_STATUSES
        with_samples_copy() do local_copy
            store = local_copy.chain.store
            failure = TransportError(; method = "PUT", url = slot_key(2), status)
            store.fault = LostPuts(4, failure)
            before = on_disk(local_copy)
            w = sample_builder(local_copy, 3)
            @test_throws TransportError "status = $status" commit!(w)
            @test n_puts(store, 2) == 1
            @test !haskey(store.objects, slot_key(2))
            @test on_disk(local_copy) == before
            @test isequal(sample_rows(local_copy), THREE_SAMPLES[1:2])
        end
    end
end

@testset "a put that fails twice and then lands is one commit" begin
    with_samples_copy() do local_copy
        store = local_copy.chain.store
        store.fault = LostPuts(2, UNAVAILABLE)
        @test commit_sample!(local_copy, 3).slot == 2
        @test n_puts(store, 2) == 3
        @test isequal(sample_rows(local_copy), THREE_SAMPLES)
    end
end

@testset "a put that fails at every attempt leaves the outcome unknown" begin
    with_samples_copy() do local_copy
        store = local_copy.chain.store
        store.fault = LostPuts(4, UNAVAILABLE)
        before = on_disk(local_copy)
        w = sample_builder(local_copy, 3)
        cause = "Service Unavailable"
        err = @test_throws CommitOutcomeUnknownError cause commit!(w)
        @test err.value.cause isa TransportError
        @test err.value.landed === nothing
        @test n_puts(store, 2) == 4
        @test on_disk(local_copy) == before
    end
end

@testset "a 412 for the commit's own record, landed late, is a commit" begin
    with_samples_copy() do local_copy
        store = local_copy.chain.store
        store.fault = LatePut(store, nothing)
        committed = commit_sample!(local_copy, 3)
        @test committed.slot == 2
        @test committed.transaction_hash == stored_hash(store, 2)
        @test head(local_copy).slot == 2
        @test isequal(sample_rows(local_copy), THREE_SAMPLES)
    end
end

@testset "a commit refused by 412 while its slot stays empty is a rewritten chain" begin
    with_samples_copy() do local_copy
        store = local_copy.chain.store
        dir = dirname(local_copy.path)
        phantom = chain_in(dir; store = Phantom412Store(store))
        with_copy_beside(local_copy, "two"; chain = phantom) do second
            sync!(second)
            before = on_disk(second)
            w = sample_builder(second, 3)
            refused = "the put to p/000000000002 was refused as existing (412)"
            e = (@test_throws RewrittenChainError refused commit!(w)).value
            @test (e.bucket, e.prefix, e.slot) == ("bkt", "p", 2)
            @test e.chain_id == bound_chain_id(local_copy)
            @test !haskey(store.objects, slot_key(2))
            @test on_disk(second) == before
        end
    end
end

@testset "a commit whose response is lost is settled by the commit log" begin
    with_samples_copy() do local_copy
        store = local_copy.chain.store
        # The record lands, and the response is lost with a failure that is not retried.
        dropped = ErrorException("response dropped")
        store.fault = FaultAt(:put_object_if_absent, nothing, :after, () -> throw(dropped))
        before = on_disk(local_copy)
        w = sample_builder(local_copy, 3)
        err = @test_throws CommitOutcomeUnknownError "cause = response dropped" commit!(w)
        store.fault = no_fault
        e = err.value
        @test (e.bucket, e.prefix, e.chain_id) == ("bkt", "p", bound_chain_id(local_copy))
        @test (e.slot, e.landed) == (2, nothing)
        @test e.cause isa ErrorException
        @test e.transaction_hash isa TransactionHash
        @test on_disk(local_copy) == before
        @test_throws WriteBuilderError "this builder is spent" commit!(w)
        sync!(local_copy)
        newest = only(commit_log(local_copy; last = 1))
        @test (newest.slot, newest.transaction_hash) == (2, e.transaction_hash)
    end
end

@testset "a commit that fails before its put lands leaves the slot empty" begin
    with_samples_copy() do local_copy
        store = local_copy.chain.store
        store.fault = LostPuts(1, ErrorException("interrupted"))
        w = sample_builder(local_copy, 3)
        err = @test_throws CommitOutcomeUnknownError "cause = interrupted" commit!(w)
        store.fault = no_fault
        @test (err.value.slot, err.value.landed) == (2, nothing)
        @test sync!(local_copy).slot == 1
        @test !haskey(store.objects, slot_key(2))
    end
end

@testset "a commit whose put landed and whose read-back is refused is unknown" begin
    with_samples_copy() do local_copy
        store = local_copy.chain.store
        store.fault = function (verb, key, phase)
            key == slot_key(2) || return nothing
            (verb, phase) === (:put_object_if_absent, :after) && throw(NO_RESPONSE)
            (verb, phase) === (:fetch_object, :before) && throw(FORBIDDEN_READ)
            return nothing
        end
        w = sample_builder(local_copy, 3)
        e = (@test_throws CommitOutcomeUnknownError "status = 403" commit!(w)).value
        @test (e.slot, e.landed) == (2, nothing)
        @test e.transaction_hash == stored_hash(store, 2)
    end
end

@testset "a commit over a store whose own read after the write is refused is unknown" begin
    with_samples_copy() do local_copy
        store = local_copy.chain.store
        refuse = () -> throw(FORBIDDEN_READ)
        store.fault = FaultAt(:put_object_if_absent, nothing, :after, refuse)
        w = sample_builder(local_copy, 3)
        e = (@test_throws CommitOutcomeUnknownError "status = 403" commit!(w)).value
        @test (e.slot, e.landed) == (2, nothing)
        @test e.transaction_hash == stored_hash(store, 2)
    end
end

@testset "a commit refused after a put that may still land is unknown" begin
    @testset "$(nameof(typeof(refusal)))" for refusal in REFUSALS
        with_samples_copy() do local_copy
            store = local_copy.chain.store
            n_puts = Ref(0)
            store.fault = function (verb, key, phase)
                (verb, phase) === (:put_object_if_absent, :before) || return nothing
                n_puts[] += 1
                throw(n_puts[] == 1 ? NO_RESPONSE : refusal)
            end
            before = on_disk(local_copy)
            w = sample_builder(local_copy, 3)
            e = (@test_throws CommitOutcomeUnknownError "403" commit!(w)).value
            @test (e.slot, e.landed) == (2, nothing)
            @test e.transaction_hash isa TransactionHash
            @test on_disk(local_copy) == before
        end
    end
end

@testset "a commit over a store that answers false without a 412 is unknown" begin
    with_samples_copy() do local_copy
        # The put of the genesis record and of the table went to the inner store.
        broken = Phantom412Store(local_copy.chain.store, 409)
        chain = chain_in(dirname(local_copy.path); store = broken)
        with_copy_beside(local_copy, "two"; chain) do second
            sync!(second)
            w = sample_builder(second, 3)
            message = "returned created = false with status 409"
            e = (@test_throws CommitOutcomeUnknownError message commit!(w)).value
            @test e.cause isa ArgumentError
            @test (e.slot, e.landed) == (2, nothing)
        end
    end
end

@testset "a head that cannot be written after the put leaves the copy at its old head" begin
    with_samples_copy() do local_copy
        store = local_copy.chain.store
        w = sample_builder(local_copy, 3)
        heads = joinpath(local_copy.path, "heads")
        chmod(heads, 0o555)
        not_written = "the write of the local copy's head failed"
        err = try
            @test_throws CommitOutcomeUnknownError not_written commit!(w)
        finally
            chmod(heads, 0o755)
        end
        @test err.value.landed === true
        @test err.value.cause isa SystemError
        @test haskey(store.objects, slot_key(2))
        @test head(local_copy).slot == 1
        # The next sync applies the copy's own record onto the old head.
        @test sync!(local_copy).slot == 2
        @test isequal(sample_rows(local_copy), THREE_SAMPLES)
    end
end

@testset "a sweep that fails after the put does not hide how the commit ended" begin
    @testset "$(case.name)" for case in CASES_OF_A_FAILED_SWEEP
        with_samples_copy() do local_copy
            store = local_copy.chain.store
            orphan = joinpath(local_copy.path, "tables", "f"^64)
            store.fault = FaultAt(
                :put_object_if_absent, nothing, :after,
                () -> (plant_unsweepable!(orphan); case.after_put()),
            )
            w = sample_builder(local_copy, 3)
            e = (@test_throws CommitOutcomeUnknownError case.message commit!(w)).value
            @test (e.slot, e.landed) == (2, case.landed)
            @test e.transaction_hash == stored_hash(store, 2)
            store.fault = no_fault
            rm(orphan; recursive = true)
            @test sync!(local_copy).slot == 2
            @test isequal(sample_rows(local_copy), THREE_SAMPLES)
        end
    end
end

@testset "a crash after the put and before the head is mended by the next sync" begin
    with_samples_copy() do local_copy
        chain = local_copy.chain
        heads = joinpath(local_copy.path, "heads")
        old_head = read(joinpath(heads, "000000000001"))
        tables = joinpath(local_copy.path, "tables")
        old_tables = [name => read(joinpath(tables, name)) for name in readdir(tables)]
        committed = commit_sample!(local_copy, 3)
        # Undo the local commit point and its sweep: the record is in the chain, and
        # the copy is at slot 1 with the table file of slot 2 as an orphan.
        rm(joinpath(heads, "000000000002"))
        write(joinpath(heads, "000000000001"), old_head)
        foreach(file -> write(joinpath(tables, first(file)), last(file)), old_tables)
        close(local_copy)
        with_copy(chain, local_copy.path) do reopened
            @test head(reopened).slot == 1
            synced = sync!(reopened)
            @test (synced.applied, synced.slot) == (1, 2)
            @test head(reopened) == committed
            @test isequal(sample_rows(reopened), THREE_SAMPLES)
        end
    end
end
