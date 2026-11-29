# Attachments on a locked gateway bucket: what only S3 and a real gateway can answer
# (ADR-0046). Each testset writes under a chain of its own, `<prefix>/<run id>/`.
#
# The gateway policy lists the caller under `<prefix>/*` and under "" (the bucket root),
# and not under `<prefix>` itself: then a mint of `<prefix>/_attachments/<h>` tells
# checking the policy against the attachment's chain (`<prefix>`, refused) from checking
# it against the key up to its last '/' (`<prefix>/_attachments`, which `<prefix>/*`
# would admit), and a mint of the root `_attachments/<h>` tells it the other way round.
# A mint of an absent key stores nothing: the gateway only mints.
#
# Not here: a minted PUT to a slot (DenyPresignedSlotPuts) needs a URL signed by the
# gateway role, which the gateway never mints for a slot; the `slot` case of
# gateway/probe/attachment_probe.py proves it. A body shorter than the signed
# Content-Length: libcurl sends the signed length and S3 waits for the missing bytes, so
# it ends in a stall, not an answer; the altered content-length below is the signature
# half of it.
#
# Every stored attachment is retained for the bucket's N days plus about a day. A locked
# bucket refuses lifecycle rules (ADR-0042), so they stay at least that long.
#
# The mint, the minted PUT and S3's answers to an edited one are internals
# (`mint`, `upload_minted`, `s3_request`, `http_stream`): no API name reaches them.
using Test
using ChainTables: ChainTables, AttachmentAbsentError, AttachmentChangedError,
    TransportError, WriteRefusedError, attachment, create_chain, open, put_attachment,
    record_author, stat_object, sync!, touch_attachment, verify
using SHA: sha256

include("../fixtures/live.jl")

const CONFIG = live_config(:attachments)
const SMALL_BYTES = 4096
const UPLOAD_FILE = "upload.bin"
# over the function URL's 6 MB: the bytes cannot have gone through the gateway
const LARGE_BYTES = 7 * 1024 * 1024
const ABSENT_FRAGMENT = "the chain's object store does not hold the attachment"
const SIGNED_HEADERS = Set(
    [
        "content-type", "content-length", "if-none-match", "x-amz-checksum-sha256",
        "x-amz-tagging", "x-amz-server-side-encryption",
        "x-amz-server-side-encryption-aws-kms-key-id",
        "x-amz-server-side-encryption-bucket-key-enabled", "x-amz-object-lock-mode",
        "x-amz-object-lock-retain-until-date",
    ]
)
const RETAIN_UNTIL = "x-amz-object-lock-retain-until-date"
const CHECKSUM = "x-amz-checksum-sha256"

without(headers, name) = filter(kv -> first(kv) != name, headers)
replacing(headers, name, value) = [first(kv) == name ? name => value : kv for kv in headers]
signed(headers, name) = last(headers[findfirst(kv -> first(kv) == name, headers)])
fresh_hash(rng) = bytes2hex(rand(rng, UInt8, 32))

# The body one byte short, under a content-length that says so.
function one_byte_less(headers, body)
    n = length(body) - 1
    return (replacing(headers, "content-length", string(n)), body[1:n])
end

# Edits of a minted PUT that break its signature: (headers, body) -> (headers, body).
const SIGNATURE_BREAKS = [
    (name = "without if-none-match", edit = (h, b) -> (without(h, "if-none-match"), b)),
    (name = "without the checksum", edit = (h, b) -> (without(h, CHECKSUM), b)),
    (name = "without the tagging", edit = (h, b) -> (without(h, "x-amz-tagging"), b)),
    (name = "without retain-until date", edit = (h, b) -> (without(h, RETAIN_UNTIL), b)),
    (
        name = "without the KMS key id",
        edit = (h, b) -> (without(h, "x-amz-server-side-encryption-aws-kms-key-id"), b),
    ),
    (
        name = "later retain-until date",
        edit = (h, b) -> (replacing(h, RETAIN_UNTIL, "2099-01-01T00:00:00Z"), b),
    ),
    (
        name = "one byte less",
        edit = (h, b) -> one_byte_less(h, b),
    ),
]

# The headers of a HEAD of `key` in the chain's bucket, by the caller's own credentials.
function live_head(store, key)
    headers = ["x-amz-checksum-mode" => "ENABLED"]
    r = ChainTables.s3_request(store.s3, "HEAD", key; headers)
    r.status == 200 || error("HEAD $key: HTTP $(r.status)")
    return Dict(lowercase(k) => v for (k, v) in r.headers)
end

# An ISO 8601 UTC date to the second, whatever S3 or botocore appended: comparable as text.
function iso_second(s)
    occursin(r"\A\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d", s) || error("not an ISO 8601 date: $s")
    return s[1:19]
end

retain_until(store, key) = iso_second(live_head(store, key)[RETAIN_UNTIL])

# A streamed PUT of `body` to a minted URL with `headers`: S3's status and its error text.
function raw_put(url, headers, body)
    output = IOBuffer()
    input = IOBuffer(body)
    r = ChainTables.http_stream("PUT", url; headers, input, output, stall = 60)
    return (; r.status, text = String(take!(output)))
end

# Fresh bytes for the live chain, their attachment key and a URL minted for them.
function minted_bytes(live, n)
    bytes = rand(live.rng, UInt8, n)
    key = ChainTables.attachment_key(live.chain, bytes2hex(sha256(bytes)))
    reply = ChainTables.mint(live.chain.store, key, Int64(n))
    return (; bytes, key, reply)
end

function upload_bytes(store, key, bytes, reply)
    upload = ChainTables.AttachmentUpload(key, IOBuffer(bytes))
    return ChainTables.upload_minted(store, upload, reply)
end

function stored_bytes(live, n)
    minted = minted_bytes(live, n)
    upload_bytes(live.chain.store, minted.key, minted.bytes, minted.reply)
    return minted
end

function put_file(live, bytes)
    file = joinpath(live.dir, UPLOAD_FILE)
    write(file, bytes)
    return put_attachment(live.chain, file)
end

# A chain with an attachment of `n` fresh bytes, and a copy of it.
function copy_with_attachment(live, n)
    create_chain(live.chain)
    bytes = rand(live.rng, UInt8, n)
    h = put_file(live, bytes)
    local_copy = open(live.chain, joinpath(live.dir, "copy"))
    sync!(local_copy)
    return (; local_copy, bytes, h)
end

@testset "mint refuses an attachment of a chain the policy does not list" begin
    with_live_chain(CONFIG) do live
        base = CONFIG.prefix
        key = "$base/_attachments/$(fresh_hash(live.rng))"
        refusal = "may not write under prefix '$base'"
        store = live.chain.store
        # a refusal names the caller only once the store has looked it up
        author = record_author(store)
        err = (@test_throws WriteRefusedError refusal ChainTables.mint(store, key, 1)).value
        @test (err.reason, err.key, err.caller) == ("not_allowed", key, author)
    end
end

@testset "mint mints a URL for an attachment of a listed chain" begin
    with_live_chain(CONFIG) do live
        cases = [
            (name = "root chain", key = "_attachments/$(fresh_hash(live.rng))"),
            (
                name = "this run's chain",
                key = ChainTables.attachment_key(live.chain, fresh_hash(live.rng)),
            ),
        ]
        @testset "$(case.name)" for case in cases
            reply = ChainTables.mint(live.chain.store, case.key, Int64(1))
            @test reply isa ChainTables.MintedURL
        end
    end
end

@testset "mint refuses a slot key" begin
    with_live_chain(CONFIG) do live
        key = ChainTables.slot_key(live.chain, 0)
        mint_slot = () -> ChainTables.mint(live.chain.store, key, Int64(1))
        err = (@test_throws TransportError "not_a_slot" mint_slot()).value
        @test err.status == 400
    end
end

@testset "mint signs the attachment's key, size, hash and lifetime" begin
    with_live_chain(CONFIG) do live
        (; bytes, key, reply) = minted_bytes(live, SMALL_BYTES)
        @test reply isa ChainTables.MintedURL
        host = "https://$(CONFIG.bucket).s3.$(CONFIG.region).amazonaws.com"
        @test startswith(reply.url, "$host/$key?")
        # the deployed gateway's lifetime: 15 min plus the size at 256 KiB/s (an upload
        # must end before its URL expires, ADR-0046)
        lifetime = 900 + cld(SMALL_BYTES, 256 * 1024)
        @test reply.lifetime == (seconds = lifetime, capped = false)
        @test occursin("X-Amz-Expires=$lifetime&", reply.url * "&")
        @test Set(first.(reply.headers)) == SIGNED_HEADERS
        h = bytes2hex(sha256(bytes))
        @test signed(reply.headers, CHECKSUM) == ChainTables.checksum_sha256(h)
        @test signed(reply.headers, "content-length") == string(SMALL_BYTES)
        @test signed(reply.headers, "x-amz-tagging") == "chaintables=attachment"
    end
end

@testset "upload_minted refuses bytes that do not hash to the key" begin
    with_live_chain(CONFIG) do live
        (; bytes, key, reply) = minted_bytes(live, SMALL_BYTES)
        wrong = copy(bytes)
        wrong[1] ⊻= 0x01
        store = live.chain.store
        @test_throws AttachmentChangedError key upload_bytes(store, key, wrong, reply)
        r = raw_put(reply.url, reply.headers, wrong)
        @test r.status == 400
        @test occursin("<Code>BadDigest</Code>", r.text)
        @test stat_object(store, key) === nothing
    end
end

@testset "S3 refuses a minted URL whose signed part is edited" begin
    with_live_chain(CONFIG) do live
        (; bytes, key, reply) = minted_bytes(live, SMALL_BYTES)
        @testset "$(case.name)" for case in SIGNATURE_BREAKS
            headers, body = case.edit(reply.headers, bytes)
            r = raw_put(reply.url, headers, body)
            @test r.status == 403
            @test occursin("<Code>SignatureDoesNotMatch</Code>", r.text)
        end
        @test stat_object(live.chain.store, key) === nothing
    end
end

@testset "S3 refuses a minted URL with an unsigned x-amz header" begin
    with_live_chain(CONFIG) do live
        (; bytes, key, reply) = minted_bytes(live, SMALL_BYTES)
        r = raw_put(reply.url, [reply.headers; "x-amz-meta-note" => "unsigned"], bytes)
        @test r.status == 403
        @test occursin("<Code>AccessDenied</Code>", r.text)
        @test stat_object(live.chain.store, key) === nothing
    end
end

@testset "upload_minted stores the attachment locked, encrypted, checksummed, tagged" begin
    with_live_chain(CONFIG) do live
        (; bytes, key, reply) = minted_bytes(live, SMALL_BYTES)
        store = live.chain.store
        @test upload_bytes(store, key, bytes, reply) === true
        head = live_head(store, key)
        @test parse(Int, head["content-length"]) == SMALL_BYTES
        @test head["x-amz-object-lock-mode"] == "COMPLIANCE"
        retained = iso_second(signed(reply.headers, RETAIN_UNTIL))
        @test iso_second(head[RETAIN_UNTIL]) == retained
        @test head["x-amz-server-side-encryption"] == "aws:kms"
        kms_key = "x-amz-server-side-encryption-aws-kms-key-id"
        @test head[kms_key] == signed(reply.headers, kms_key)
        @test head["x-amz-server-side-encryption-bucket-key-enabled"] == "true"
        @test head[CHECKSUM] == signed(reply.headers, CHECKSUM)
        tagging = ChainTables.s3_request(store.s3, "GET", key; query = ["tagging" => ""])
        @test tagging.status == 200
        tag = r"<Tag><Key>chaintables</Key><Value>attachment</Value></Tag>"
        @test occursin(tag, String(tagging.body))
    end
end

@testset "upload_minted of a stored attachment is refused by If-None-Match" begin
    with_live_chain(CONFIG) do live
        (; bytes, key, reply) = stored_bytes(live, SMALL_BYTES)
        store = live.chain.store
        @test upload_bytes(store, key, bytes, reply) === false
        @test raw_put(reply.url, reply.headers, bytes).status == 412
        query = ["prefix" => key, "versions" => ""]
        versions = ChainTables.s3_request(store.s3, "GET", ""; query)
        @test versions.status == 200
        @test length(collect(eachmatch(r"<Version>", String(versions.body)))) == 1
    end
end

@testset "mint of a stored attachment mints no URL and extends its retention" begin
    with_live_chain(CONFIG) do live
        (; key) = stored_bytes(live, SMALL_BYTES)
        store = live.chain.store
        before = retain_until(store, key)
        sleep(2)    # retain-until dates are whole seconds: wait for the next one
        @test ChainTables.mint(store, key, Int64(SMALL_BYTES)) isa ChainTables.MintPresent
        @test retain_until(store, key) > before
        @test live_head(store, key)["x-amz-object-lock-mode"] == "COMPLIANCE"
    end
end

@testset "put_attachment stores bytes past the gateway's limit once" begin
    with_live_chain(CONFIG) do live
        create_chain(live.chain)
        bytes = rand(live.rng, UInt8, LARGE_BYTES)
        h = put_file(live, bytes)
        @test h == bytes2hex(sha256(bytes))
        store = live.chain.store
        key = ChainTables.attachment_key(live.chain, h)
        @test stat_object(store, key).size == LARGE_BYTES
        @test live_head(store, key)["x-amz-object-lock-mode"] == "COMPLIANCE"
        again = Base.open(joinpath(live.dir, UPLOAD_FILE)) do io
            put_attachment(live.chain, io)
        end
        @test again == h
    end
end

@testset "touch_attachment extends a stored attachment's retention" begin
    with_live_chain(CONFIG) do live
        create_chain(live.chain)
        h = put_file(live, rand(live.rng, UInt8, SMALL_BYTES))
        key = ChainTables.attachment_key(live.chain, h)
        before = retain_until(live.chain.store, key)
        sleep(2)    # retain-until dates are whole seconds: wait for the next one
        @test touch_attachment(live.chain, h) === nothing
        @test retain_until(live.chain.store, key) > before
    end
end

@testset "touch_attachment refuses an absent attachment" begin
    with_live_chain(CONFIG) do live
        create_chain(live.chain)
        absent = fresh_hash(live.rng)
        touch_absent = () -> touch_attachment(live.chain, absent)
        @test_throws AttachmentAbsentError ABSENT_FRAGMENT touch_absent()
    end
end

@testset "attachment fetches a miss into a read-only file" begin
    with_live_chain(CONFIG) do live
        (; local_copy, bytes, h) = copy_with_attachment(live, SMALL_BYTES)
        path = attachment(local_copy, h)
        @test read(path) == bytes
        @test filemode(path) & 0o222 == 0
        @test attachment(local_copy, h) == path
        @test isfile(joinpath(local_copy.path, "confirmed", h))
        @test verify(local_copy; full = true) === nothing
        close(local_copy)
    end
end

@testset "attachment refuses an absent attachment" begin
    with_live_chain(CONFIG) do live
        (; local_copy) = copy_with_attachment(live, SMALL_BYTES)
        absent = fresh_hash(live.rng)
        @test_throws AttachmentAbsentError ABSENT_FRAGMENT attachment(local_copy, absent)
        close(local_copy)
    end
end

@testset "attachment in a second copy is a cache hit confirmed in the store" begin
    with_live_chain(CONFIG) do live
        (; local_copy, h) = copy_with_attachment(live, SMALL_BYTES)
        path = attachment(local_copy, h)
        second = open(live.chain, joinpath(live.dir, "second"))
        sync!(second)
        confirmed = joinpath(second.path, "confirmed", h)
        @test !isfile(confirmed)
        @test attachment(second, h) == path
        @test isfile(confirmed)
        close(second)
        close(local_copy)
    end
end
