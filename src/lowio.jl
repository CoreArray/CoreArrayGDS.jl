# Low-level byte/bit readers for the CoreArray GDS format.
#
# All multi-byte integers in a GDS file are little-endian; bit streams are
# packed least-significant-bit first. These primitives operate on any `IO`
# (typically an `IOBuffer` wrapping a materialized block-stream).
#
# Reference: gdsfmt/src/CoreArray/dEndian.h (BIT_LE_R, Rp16b/Rp32b/Rp64b,
# RpUTF8/RpUTF16/RpUTF32) and dStream.cpp.

# ---------------------------------------------------------------------------
# Fixed-width little-endian readers
# ---------------------------------------------------------------------------

read_u8(io::IO)  = read(io, UInt8)
read_i8(io::IO)  = read(io, Int8)
read_u16(io::IO) = ltoh(read(io, UInt16))
read_i16(io::IO) = ltoh(read(io, Int16))
read_u32(io::IO) = ltoh(read(io, UInt32))
read_i32(io::IO) = ltoh(read(io, Int32))
read_u64(io::IO) = ltoh(read(io, UInt64))
read_i64(io::IO) = ltoh(read(io, Int64))
read_f32(io::IO) = reinterpret(Float32, ltoh(read(io, UInt32)))
read_f64(io::IO) = reinterpret(Float64, ltoh(read(io, UInt64)))

"""
    read_gdspos(io) -> Int64

Read a `TdGDSPos`: a 6-byte little-endian unsigned value (GDS_POS_SIZE = 6).
Used for file positions, block sizes, and serialized-struct lengths.
"""
function read_gdspos(io::IO)
    b = read!(io, Vector{UInt8}(undef, 6))
    v = UInt64(0)
    @inbounds for i in 1:6
        v |= UInt64(b[i]) << (8 * (i - 1))
    end
    return Int64(v)
end

"""
    read_blockid(io) -> UInt32

Read a `TdGDSBlockID`: a 4-byte little-endian unsigned identifier
(GDS_BLOCK_ID_SIZE = 4).
"""
read_blockid(io::IO) = read_u32(io)

# ---------------------------------------------------------------------------
# Packed (variable-length) unsigned integers
# ---------------------------------------------------------------------------
# Each byte carries 7 data bits in its low bits; bit 0x80 signals continuation.
# Matches dEndian.h Rp16b/Rp32b/Rp64b exactly (the 9th byte of a 64-bit value
# uses all 8 bits).

function read_packed_u16(io::IO)
    b = read(io, UInt8); rv = UInt16(b & 0x7f)                    # 1
    (b & 0x80) == 0 && return rv
    b = read(io, UInt8); rv |= UInt16(b & 0x7f) << 7             # 2
    (b & 0x80) == 0 && return rv
    b = read(io, UInt8); rv |= UInt16(b & 0x7f) << 14           # 3
    return rv
end

function read_packed_u32(io::IO)
    b = read(io, UInt8); rv = UInt32(b & 0x7f)                    # 1
    (b & 0x80) == 0 && return rv
    b = read(io, UInt8); rv |= UInt32(b & 0x7f) << 7            # 2
    (b & 0x80) == 0 && return rv
    b = read(io, UInt8); rv |= UInt32(b & 0x7f) << 14           # 3
    (b & 0x80) == 0 && return rv
    b = read(io, UInt8); rv |= UInt32(b & 0x7f) << 21           # 4
    (b & 0x80) == 0 && return rv
    b = read(io, UInt8); rv |= UInt32(b & 0x7f) << 28           # 5
    return rv
end

function read_packed_u64(io::IO)
    b = read(io, UInt8); rv = UInt64(b & 0x7f)                    # 1
    (b & 0x80) == 0 && return rv
    shift = 7
    while shift < 56                                              # 2..8
        b = read(io, UInt8)
        rv |= UInt64(b & 0x7f) << shift
        (b & 0x80) == 0 && return rv
        shift += 7
    end
    b = read(io, UInt8); rv |= UInt64(b) << 56                   # 9: full 8 bits
    return rv
end

# ---------------------------------------------------------------------------
# Bit reader (little-endian, LSB-first) — BIT_LE_R in dEndian.h
# ---------------------------------------------------------------------------

mutable struct BitReader{T<:IO}
    io::T
    reminder::UInt8
    offset::UInt8
    BitReader(io::T) where {T<:IO} = new{T}(io, 0x00, 0x00)
end

"""
    read_bits(br, nbit) -> UInt32

Read `nbit` bits (LSB-first), pulling whole bytes from the underlying IO as
needed. Mirrors `BIT_LE_R::ReadBit`.
"""
function read_bits(br::BitReader, nbit::Integer)
    shl = 0
    rv = UInt32(0)
    n = Int(nbit)
    while n > 0
        if br.offset == 0
            br.reminder = read(br.io, UInt8)
        end
        I = 8 - Int(br.offset)
        I > n && (I = n)
        mask = I >= 32 ? 0xffffffff : ~(0xffffffff << I)
        rv |= (UInt32(br.reminder >> br.offset) & mask) << shl
        shl += I
        br.offset += I
        br.offset > 7 && (br.offset = 0)
        n -= I
    end
    return rv
end

# ---------------------------------------------------------------------------
# Property-name (6-bit) and class-name (7-bit) decoders
# ---------------------------------------------------------------------------
# Property names use a 6-bit alphabet (dSerial.cpp WritePropName/ReadPropName):
#   0 -> '.', 1 -> '_', 2..11 -> '0'..'9', 12..37 -> 'A'..'Z', 38..63 -> 'a'..'z'

const PROP_NAME_MAP = let v = Vector{Char}(undef, 64)
    v[1] = '.'
    v[2] = '_'
    for i in 0:9;  v[3 + i]      = Char('0' + i); end
    for i in 0:25; v[13 + i]     = Char('A' + i); end
    for i in 0:25; v[39 + i]     = Char('a' + i); end
    v
end

"""
    read_propname(io) -> String

Decode a serialized property name: a fresh bit reader, a 6-bit length, then
that many 6-bit characters. The bit reader consumes whole bytes, so the field
is byte-aligned at both ends.
"""
function read_propname(io::IO)
    br = BitReader(io)
    n = Int(read_bits(br, 6))
    chars = Vector{Char}(undef, n)
    @inbounds for i in 1:n
        chars[i] = PROP_NAME_MAP[Int(read_bits(br, 6)) + 1]
    end
    return String(chars)
end

"""
    read_classname(io) -> String

Decode a serialized class name: a 1-byte length then that many 7-bit ASCII
characters (dSerial.cpp ReadClassName).
"""
function read_classname(io::IO)
    n = Int(read(io, UInt8))
    br = BitReader(io)
    bytes = Vector{UInt8}(undef, n)
    @inbounds for i in 1:n
        bytes[i] = UInt8(read_bits(br, 7) & 0x7f)
    end
    return String(bytes)
end

# ---------------------------------------------------------------------------
# Packed strings (dEndian.h RpUTF8/RpUTF16/RpUTF32)
# ---------------------------------------------------------------------------

"""Read a UTF-8 string: packed u32 byte length + raw bytes."""
function read_str_utf8(io::IO)
    L = Int(read_packed_u32(io))
    bytes = read!(io, Vector{UInt8}(undef, L))
    return String(bytes)
end

"""
    read_str_utf16(io) -> String

Read a UTF-16 string: packed u32 length (code units), then each code unit as
8 bits, extended by 9 more bits when the first byte is > 0x7F. Decoded to a
native `String`.
"""
function read_str_utf16(io::IO)
    L = Int(read_packed_u32(io))
    br = BitReader(io)
    units = Vector{UInt16}(undef, L)
    @inbounds for i in 1:L
        w = UInt16(read_bits(br, 8))
        if w > 0x7f
            w = (w & 0x7f) | (UInt16(read_bits(br, 9)) << 7)
        end
        units[i] = w
    end
    return utf16_to_string(units)
end

"""Read a UTF-32 string: packed u32 length, then each char as a packed u32."""
function read_str_utf32(io::IO)
    L = Int(read_packed_u32(io))
    cps = Vector{UInt32}(undef, L)
    @inbounds for i in 1:L
        cps[i] = read_packed_u32(io)
    end
    return String(Char.(cps))
end

"""Convert a UTF-16 code-unit vector (handling surrogate pairs) to a String."""
function utf16_to_string(units::Vector{UInt16})
    io = IOBuffer()
    i = 1
    n = length(units)
    while i <= n
        u = units[i]
        if 0xd800 <= u <= 0xdbff && i < n && 0xdc00 <= units[i+1] <= 0xdfff
            cp = 0x10000 + ((UInt32(u - 0xd800) << 10) | UInt32(units[i+1] - 0xdc00))
            print(io, Char(cp))
            i += 2
        else
            print(io, Char(u))
            i += 1
        end
    end
    return String(take!(io))
end
