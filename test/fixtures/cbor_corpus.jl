# The frozen conformance corpus of the encoder (ADR-0006). The hex literals, in
# test/data/cbor_conformance/frozen_hex.txt, were produced once, on 2026-09-13, by a
# three-way differential run that agreed byte for byte: this encoder, cbor2 6.1.4 with
# canonical=True, and fxamacker/cbor v2.9.3 with CoreDetEncOptions(). See
# test/data/cbor_conformance/README.md. They are frozen: a change here is a chain break
# and needs an ADR.

const CBOR_CORPUS = [
    "int_0" => 0,
    "int_1" => 1,
    "int_10" => 10,
    "int_23" => 23,
    "int_24" => 24,
    "int_25" => 25,
    "int_100" => 100,
    "int_255" => 255,
    "int_256" => 256,
    "int_1000" => 1000,
    "int_65535" => 65535,
    "int_65536" => 65536,
    "int_1000000" => 1000000,
    "int_4294967295" => 4294967295,
    "int_4294967296" => 4294967296,
    "int_1000000000000" => 1000000000000,
    "int_2p53" => 2^53,
    "int_2p53_plus_1" => 2^53 + 1,
    "int_max" => typemax(Int64),
    "int_m1" => -1,
    "int_m10" => -10,
    "int_m24" => -24,
    "int_m25" => -25,
    "int_m100" => -100,
    "int_m256" => -256,
    "int_m257" => -257,
    "int_m1000" => -1000,
    "int_m65537" => -65537,
    "int_m4294967297" => -4294967297,
    "int_min" => typemin(Int64),
    "float_0" => 0.0,
    "float_m0" => -0.0,
    "float_1" => 1.0,
    "float_1_5" => 1.5,
    "float_m1_5" => -1.5,
    "float_2" => 2.0,
    "float_m4" => -4.0,
    "float_m4_1" => -4.1,
    "float_65504" => 65504.0,
    "float_65505" => 65505.0,
    "float_100000" => 100000.0,
    "float_f32_max" => 3.4028234663852886e38,
    "float_1e300" => 1.0e300,
    "float_0_1" => 0.1,
    "float_1_1" => 1.1,
    "float_f16_min_subnormal" => 5.960464477539063e-8,
    "float_f16_min_normal" => 6.103515625e-5,
    "float_f16_below_min_subnormal" => 2.9802322387695312e-8,
    "float_f32_min_subnormal" => 1.401298464324817e-45,
    "float_2p53" => 9.007199254740992e15,
    "float_2p53_plus_2" => 9.007199254740994e15,
    "float_m1e300" => -1.0e300,
    "float_pi" => 3.141592653589793,
    "float_inf" => Inf,
    "float_m_inf" => -Inf,
    "float_nan" => NaN,
    "float_nan_signbit" => reinterpret(Float64, 0xfff8000000000000),
    "float_nan_payload" => reinterpret(Float64, 0x7ff8000000000001),
    "text_empty" => "",
    "text_a" => "a",
    "text_ietf" => "IETF",
    "text_quote_backslash" => "\"\\",
    "text_u_umlaut" => "ü",
    "text_water" => "水",
    "text_astral" => "𐅑",
    "text_nfc_e_acute" => "é",
    "text_nfd_e_acute" => "é",
    "text_23" => "a"^23,
    "text_24" => "a"^24,
    "text_255" => "b"^255,
    "text_256" => "c"^256,
    "text_65536" => "d"^65536,
    "bytes_empty" => UInt8[],
    "bytes_01020304" => UInt8[1, 2, 3, 4],
    "bytes_23" => UInt8.(0:22),
    "bytes_24" => UInt8.(0:23),
    "bytes_255" => UInt8.(0:254),
    "bytes_256" => UInt8.(0:255),
    "true" => true,
    "false" => false,
    "null" => missing,
    "array_empty" => Any[],
    "array_123" => Any[1, 2, 3],
    "array_nested" => Any[1, Any[2, 3], Any[4, 5]],
    "array_25" => Any[1:25...],
    "array_mixed" =>
        Any[1, -1, 1.5, "a", UInt8[0xff], true, false, missing, Any[], Dict{String, Any}()],
    "array_of_floats" => Any[0.0, -0.0, Inf, -Inf, NaN, 1.0e300],
    "map_empty" => Dict{String, Any}(),
    "map_a1_b23" => Dict{String, Any}("a" => 1, "b" => Any[2, 3]),
    "map_abcde" =>
        Dict{String, Any}("a" => "A", "b" => "B", "c" => "C", "d" => "D", "e" => "E"),
    "map_key_order" =>
        Dict{String, Any}("z" => 1, "aa" => 2, "a" => 3, "b" => 4, "ab" => 5, "ba" => 6),
    "map_key_lengths_23_24_25" =>
        Dict{String, Any}("k"^25 => 25, "k"^23 => 23, "k"^24 => 24),
    "map_key_nonascii" =>
        Dict{String, Any}("é" => 1, "z" => 2, "zz" => 3, "水" => 4, "ab" => 5),
    "map_nested" =>
        Dict{String, Any}(
        "outer" => Dict{String, Any}("inner" => Any[Dict{String, Any}("k" => missing)]),
    ),
    "record_shaped" =>
        Dict{String, Any}(
        "format_version" => 1,
        "chain_id" => UInt8.(0:15),
        "slot" => 7,
        "prev_hash" => UInt8.(32:63),
        "state_fingerprint" => UInt8.(0:31),
        "client" =>
            Dict{String, Any}(
            "host" => "box",
            "user" => "jon",
            "lib" => "ChainTables 0.1.0",
            "julia" => "1.12.7",
            "time_ms" => 1757779200000,
        ),
        "comment" => "first commit",
        "ops" =>
            Any[
            Dict{String, Any}(
                "op" => "create_table",
                "table" => "t",
                "shape" =>
                    Dict{String, Any}(
                    "columns" =>
                        Any[
                        Any["id", "int64", false],
                        Any["x", "float64", true],
                        Any["name", "text", false],
                        Any["blob", "bytes", true],
                    ],
                    "key" => Any["id"],
                ),
            ),
            Dict{String, Any}(
                "op" => "insert",
                "table" => "t",
                "rows" =>
                    Any[Any[1, -0.0, "å", UInt8[0]], Any[2, missing, "z", missing]],
            ),
            Dict{String, Any}(
                "op" => "add_column",
                "table" => "t",
                "column" => Any["y", "float64", false],
                "fill" => NaN,
            ),
            Dict{String, Any}(
                "op" => "update",
                "table" => "t",
                "columns" => Any["x"],
                "rows" => Any[Any[1, Inf]],
            ),
            Dict{String, Any}(
                "op" => "delete",
                "table" => "t",
                "keys" => Any[Any[2]],
            ),
            Dict{String, Any}(
                "op" => "drop_column",
                "table" => "t",
                "column" => "blob",
            ),
            Dict{String, Any}("op" => "drop_table", "table" => "t"),
        ],
    ),
    "table_file_shaped" =>
        Any[
        Dict{String, Any}(
            "columns" => Any[Any["id", "int64", false], Any["x", "float64", true]],
            "key" => Any["id"],
        ),
        Any[Any[typemin(Int64), -0.0], Any[0, 0.0], Any[typemax(Int64), missing]],
    ],
]

# The file pytest reads too: one `name hex` line per case.
const CBOR_FROZEN_HEX = Dict(
    name => hex for (name, hex) in
        split.(eachline(joinpath(@__DIR__, "../data/cbor_conformance/frozen_hex.txt")))
)
