# Low-level byte/bit writers for the CoreArray GDS format — the inverse of the
# readers in lowio.jl. All multi-byte integers little-endian; bit streams packed
# LSB-first. These operate on an in-memory `IOBuffer` and rely on seek-based
# back-patching for length fields.
#
# Reference: gdsfmt/src/CoreArray/dEndian.h (BIT_LE_W, Wp16/32/64b,
# WpUTF8/16/32) and dSerial.cpp (CdWriter, WritePropName, WriteClassName).

# --- fixed-width little-endian writers ---
write_u8(io::IO, v)  = write(io, UInt8(v))
write_i8(io::IO, v)  = write(io, Int8(v))
write_u16(io::IO, v) = write(io, htol(UInt16(v)))
write_i16(io::IO, v) = write(io, htol(Int16(v)))
write_u32(io::IO, v) = write(io, htol(UInt32(v)))
write_i32(io::IO, v) = write(io, htol(Int32(v)))
write_u64(io::IO, v) = write(io, htol(UInt64(v)))
write_i64(io::IO, v) = write(io, htol(Int64(v)))
write_f32(io::IO, v) = write(io, htol(reinterpret(UInt32, Float32(v))))
write_f64(io::IO, v) = write(io, htol(reinterpret(UInt64, Float64(v))))

"""Write a `TdGDSPos`: a 6-byte little-endian value (GDS_POS_SIZE = 6)."""
function write_gdspos(io::IO, v::Integer)
    u = UInt64(v) & 0x0000_FFFF_FFFF_FFFF
    @inbounds for i in 0:5
        write(io, UInt8((u >> (8 * i)) & 0xff))
    end
    return nothing
end

write_blockid(io::IO, v::Integer) = write_u32(io, v)

# --- packed (variable-length) unsigned integers (dEndian.h Wp16/32/64b) ---
function write_packed_u16(io::IO, val::Integer)
    v = UInt16(val)
    b = UInt8(v & 0x7f); v >>= 7
    if v > 0; write(io, b | 0x80) else; write(io, b); return; end
    b = UInt8(v & 0x7f); v >>= 7
    if v > 0; write(io, b | 0x80) else; write(io, b); return; end
    write(io, UInt8(v))
end

function write_packed_u32(io::IO, val::Integer)
    v = UInt32(val)
    for _ in 1:4
        b = UInt8(v & 0x7f); v >>= 7
        if v > 0; write(io, b | 0x80) else; write(io, b); return; end
    end
    write(io, UInt8(v))
end

function write_packed_u64(io::IO, val::Integer)
    v = UInt64(val)
    for _ in 1:8
        b = UInt8(v & 0x7f); v >>= 7
        if v > 0; write(io, b | 0x80) else; write(io, b); return; end
    end
    write(io, UInt8(v))
end

# --- bit writer (LSB-first, BIT_LE_W) ---
mutable struct BitWriter{T<:IO}
    io::T
    reminder::UInt8
    offset::UInt8
    BitWriter(io::T) where {T<:IO} = new{T}(io, 0x00, 0x00)
end

function write_bits!(bw::BitWriter, value::Integer, nbit::Integer)
    v = UInt32(value)
    n = Int(nbit)
    while n > 0
        I = 8 - Int(bw.offset)
        I > n && (I = n)
        mask = I >= 32 ? 0xffffffff : ~(0xffffffff << I)
        bw.reminder |= UInt8((v & mask) << bw.offset)
        v >>= I
        bw.offset += I
        if bw.offset > 7
            bw.offset = 0
            write(bw.io, bw.reminder)
            bw.reminder = 0x00
        end
        n -= I
    end
    return nothing
end

"""Flush any partially-filled byte (BIT_LE_W destructor)."""
function flush_bits!(bw::BitWriter)
    if bw.offset > 0
        write(bw.io, bw.reminder)
        bw.reminder = 0x00
        bw.offset = 0x00
    end
    return nothing
end

# --- property-name (6-bit) and class-name (7-bit) writers ---
function _prop_char_code(ch::Char)
    ch == '.' && return 0x00
    ch == '_' && return 0x01
    '0' <= ch <= '9' && return UInt8(0x02 + (ch - '0'))
    'A' <= ch <= 'Z' && return UInt8(0x02 + 10 + (ch - 'A'))
    'a' <= ch <= 'z' && return UInt8(0x02 + 36 + (ch - 'a'))
    throw(SerialError("Invalid character '$ch' in GDS property name"))
end

"""Write a property name: 6-bit length + 6-bit chars (byte-aligned)."""
function write_propname(io::IO, name::AbstractString)
    n = ncodeunits(name)
    n > 63 && throw(SerialError("Property name too long ($n > 63): $name"))
    bw = BitWriter(io)
    write_bits!(bw, n, 6)
    for ch in name
        write_bits!(bw, _prop_char_code(ch), 6)
    end
    flush_bits!(bw)
    return nothing
end

"""Write a class name: 1-byte length + 7-bit ASCII chars (byte-aligned)."""
function write_classname(io::IO, name::AbstractString)
    bytes = codeunits(name)
    length(bytes) > 255 && throw(SerialError("Class name too long: $name"))
    write_u8(io, length(bytes))
    bw = BitWriter(io)
    for b in bytes
        write_bits!(bw, b & 0x7f, 7)
    end
    flush_bits!(bw)
    return nothing
end

# --- packed strings (dEndian.h WpUTF8/16/32) ---
"""Write a UTF-8 string: packed byte length + raw bytes."""
function write_str_utf8(io::IO, s::AbstractString)
    b = codeunits(s)
    write_packed_u32(io, length(b))
    write(io, b)
    return nothing
end

"""Write a UTF-16 string: packed code-unit count, then 8 bits (+9 if >0x7F) each."""
function write_str_utf16(io::IO, s::AbstractString)
    units = string_to_utf16(s)
    write_packed_u32(io, length(units))
    bw = BitWriter(io)
    for w in units
        if w <= 0x7f
            write_bits!(bw, w & 0x7f, 8)       # high bit 0 signals 1-byte form
        else
            write_bits!(bw, (w & 0x7f) | 0x80, 8)
            write_bits!(bw, w >> 7, 9)
        end
    end
    flush_bits!(bw)
    return nothing
end

"""Write a UTF-32 string: packed count + each code point as a packed u32."""
function write_str_utf32(io::IO, s::AbstractString)
    cps = UInt32[UInt32(c) for c in s]
    write_packed_u32(io, length(cps))
    for c in cps
        write_packed_u32(io, c)
    end
    return nothing
end

"""Encode a String to a Vector{UInt16} of UTF-16 code units (surrogates for astral)."""
function string_to_utf16(s::AbstractString)
    units = UInt16[]
    for c in s
        cp = UInt32(c)
        if cp <= 0xffff
            push!(units, UInt16(cp))
        else
            cp -= 0x10000
            push!(units, UInt16(0xd800 + (cp >> 10)))
            push!(units, UInt16(0xdc00 + (cp & 0x3ff)))
        end
    end
    return units
end
