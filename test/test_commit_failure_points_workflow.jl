# ADR-0045 over every point at which a commit through a gateway can fail: a plain error
# means that the record is not in its slot and cannot get there. Each call that a clean
# commit makes for credentials, to S3 and to the gateway fails in turn, so a call that is
# added later is covered too.
using Test
using ChainTables: ChainTables, Chain, CommitOutcomeUnknownError, CredentialsExportError,
    Ops, column!, commit!, create_chain, create_table!, insert_rows!, primary_key!, sync!,
    write_builder

include("fixtures/s3_server.jl")
include("fixtures/gateway_double.jl")

const SLOT_2 = "p/000000000002"

# What becomes of the first put, apart from the failure under test. One that lands late
# is reported as failed, and reaches its slot after the commit is over.
const FIRST_PUTS = (:answered, :reply_lost, :lands_late)

const FAILURES = [
    (party = :credentials, status = nothing),
    (party = :s3, status = 403),
    (party = :s3, status = 503),
    (party = :gateway, status = 403),
    (party = :gateway, status = 503),
]

const NO_FAILURE = (party = :none, status = nothing)

# The failure is of call `at` of its party, and of every later one when `is_lasting`.
mutable struct FailurePoint
    const first_put::Symbol
    const failure::@NamedTuple{party::Symbol, status::Union{Nothing, Int}}
    const at::Int
    const is_lasting::Bool
    is_armed::Bool
    const n_calls::Dict{Symbol, Int}
    n_puts::Int
    in_flight::Union{Nothing, Vector{UInt8}}
end

function FailurePoint(first_put, failure, at, is_lasting)
    n_calls = Dict(:credentials => 0, :s3 => 0, :gateway => 0)
    return FailurePoint(first_put, failure, at, is_lasting, false, n_calls, 0, nothing)
end

function is_failing!(point::FailurePoint, party::Symbol)
    point.is_armed || return false
    n = point.n_calls[party] += 1
    party === point.failure.party || return false
    return point.is_lasting ? n >= point.at : n == point.at
end

function credentials!(point::FailurePoint)
    is_failing!(point, :credentials) || return GWTEST_CREDS
    throw(CredentialsExportError(; reason = :login_needed, detail = "login expired"))
end

function failure_reply(point::FailurePoint)
    return (point.failure.status, [], s3test_error("Scripted", "a scripted failure"))
end

function gateway_reply!(point::FailurePoint, s3, request)
    point.is_armed || return nothing
    point.n_puts += 1
    is_failing!(point, :gateway) && return failure_reply(point)
    (point.n_puts == 1 && point.first_put !== :answered) || return nothing
    if point.first_put === :reply_lost
        s3test_store!(s3, SLOT_2, request.body)
    else
        point.in_flight = request.body
    end
    return gwtest_json(502, "s3_error", "the reply is lost")
end

# One commit to slot 2 with `point` in force: what it returned or threw, and the hash of
# the record in the slot once everything sent has arrived, `nothing` for none.
function commit_at(point::FailurePoint)
    return with_gateway() do world
        mktempdir() do dir
            store = gateway_store(world; credentials = () -> credentials!(point))
            cache_dir = joinpath(dir, "cache")
            chain = Chain("bkt", "p"; store, cache_dir, assume_first_writer_wins = true)
            create_chain(chain)
            local_copy = ChainTables.open(chain, joinpath(dir, "copy"))
            sync!(local_copy)
            create_samples!(local_copy)
            w = write_builder(local_copy)
            insert_rows!(w, :samples, [(; id = 1)])
            world.s3.respond =
                _ -> is_failing!(point, :s3) ? failure_reply(point) : nothing
            world.double.respond = request -> gateway_reply!(point, world.s3, request)
            point.is_armed = true
            outcome = result_or_error(() -> commit!(w))
            point.is_armed = false
            close(local_copy)
            return (; outcome, stored_hash = settled_hash!(world.s3, point))
        end
    end
end

function create_samples!(local_copy)
    w = write_builder(local_copy)
    create_table!(w, :samples) do t
        column!(t, :id, Int64)
        primary_key!(t, :id)
    end
    commit!(w)
    return nothing
end

function result_or_error(f)
    try
        return f()
    catch e
        e isa Exception || rethrow()
        return e
    end
end

function settled_hash!(s3, point::FailurePoint)
    _is_late = point.in_flight !== nothing && !haskey(s3.objects, SLOT_2)
    _is_late && s3test_store!(s3, SLOT_2, point.in_flight)
    haskey(s3.objects, SLOT_2) || return nothing
    return Ops.transaction_hash(s3.objects[SLOT_2])
end

function test_outcome(done, stored_hash, n_puts)
    @test done.transaction_hash == stored_hash
    return nothing
end

function test_outcome(e::CommitOutcomeUnknownError, stored_hash, n_puts)
    @test n_puts > 0
    @test stored_hash === nothing || e.transaction_hash == stored_hash
    return nothing
end

function test_outcome(e::Exception, stored_hash, n_puts)
    # The error is in the comparison, so that a failure names it.
    @test (nameof(typeof(e)), stored_hash) == (nameof(typeof(e)), nothing)
    return nothing
end

@testset "a commit whose first put is $first_put" for first_put in FIRST_PUTS
    clean = FailurePoint(first_put, NO_FAILURE, 0, false)
    settled = commit_at(clean)
    @test settled.outcome.transaction_hash == settled.stored_hash
    @testset "$(failure.party) $(repr(failure.status)) at call $at, lasting: $is_lasting" for
        failure in FAILURES, at in 1:clean.n_calls[failure.party],
            is_lasting in (false, true)

        point = FailurePoint(first_put, failure, at, is_lasting)
        (; outcome, stored_hash) = commit_at(point)
        test_outcome(outcome, stored_hash, point.n_puts)
    end
end
