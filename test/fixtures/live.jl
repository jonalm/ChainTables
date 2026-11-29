# The live suite's configuration and the chain each live testset writes to (ADR-0030).
# Every variable of a selected test is required; nothing is defaulted and nothing skips.
using ChainTables: ChainTables, Bucket, Chain
using Random: RandomDevice
using StableRNGs: StableRNG

const LIVE_EXAMPLE = "test/live/live.env.example"

# test => the variables it requires, each read from CHAINTABLES_LIVE_<TEST>_<NAME>
const LIVE_VARIABLES = (
    gateway = (:bucket, :url, :function, :region, :profile, :prefix, :unlisted_prefix),
    attachments = (:bucket, :url, :region, :profile, :prefix),
)

live_variable(test, name) = "CHAINTABLES_LIVE_" * uppercase("$(test)_$(name)")

"""
    live_selection(args) -> Vector{Symbol}

The live tests named by `args`, all of them when there are none; an unknown name is an
error.
"""
function live_selection(args)
    known = collect(keys(LIVE_VARIABLES))
    isempty(args) && return known
    selection = unique(Symbol.(args))
    unknown = setdiff(selection, known)
    isempty(unknown) || error(
        "live tests: there is no live test '$(first(unknown))'; choose from " *
            "$(join(known, ", ")), or none for all"
    )
    return selection
end

"""
    live_config(test) -> NamedTuple

Every variable of `test`, from ENV. Absent or empty is an error naming the variable: not
selecting a test is how it is not run.
"""
function live_config(test)
    names = LIVE_VARIABLES[test]
    return NamedTuple{names}(map(name -> live_value(test, name), names))
end

function live_value(test, name)
    variable = live_variable(test, name)
    value = get(ENV, variable, "")
    isempty(value) && error(
        "live $test test: $variable is not set. Set it in env/live.env (or the file " *
            "CHAINTABLES_LIVE_ENV names) and run test/live/run.sh; $LIVE_EXAMPLE " *
            "lists every variable"
    )
    return value
end

"""
    print_live_sessions(args)

Check the configuration of every test `args` selects, then print one `profile<TAB>region`
line per test to `stdout`, for `run.sh`'s session check, and where it writes to `stderr`.
"""
function print_live_sessions(args)
    configs = map(live_config, live_selection(args))
    foreach(print_live_session, configs)
    return nothing
end

function print_live_session(config)
    println(config.profile, '\t', config.region)
    println(
        stderr, "live test: writes permanent objects under ",
        "s3://$(config.bucket)/$(config.prefix)/<run>/ ($(config.region), ",
        "profile $(config.profile))"
    )
    return nothing
end

# A run's objects stay in the bucket for good, so each chain needs an id no run drew
# before: not the task RNG, which `@testset` restores when it ends, so two testsets drew
# the same id from it and the second's `create_chain` lost slot 0 to the first's chain.
"""
    live_run_id() -> String

A fresh run id, 16 lowercase hex digits from the system's entropy source.
"""
live_run_id() = bytes2hex(rand(RandomDevice(), UInt8, 8))

"""
    with_live_chain(f, config; prefix = config.prefix)

Call `f(live)` with a chain under `<prefix>/<run id>/` of the configured gateway bucket,
its cache in a temporary directory. `live` holds `chain`, `bucket`, `dir`, `run_id`, and
`rng`, a `StableRNG` seeded by the run id: the bytes a testset writes are fresh in each
run, and the run id repeats them.
"""
function with_live_chain(f, config; prefix = config.prefix)
    run_id = live_run_id()
    bucket = Bucket(config.bucket; config.region, gateway = config.url, config.profile)
    rng = StableRNG(parse(UInt64, run_id; base = 16))
    return mktempdir() do dir
        chain = Chain(bucket, "$prefix/$run_id"; cache_dir = joinpath(dir, "cache"))
        f((; chain, bucket, dir, run_id, rng))
    end
end
