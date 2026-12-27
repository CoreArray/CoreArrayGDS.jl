# Decoding the data stream of each storage type into Julia arrays, whole or in
# part. Everything dispatches on the node type, see types.jl.
#
# Reference: gdsfmt/src/CoreArray dStruct.cpp, dStrGDS.h, dBitGDS.h, dRealGDS.h,
# dSparse.h, dVLIntGDS.h. Run-length encoded arrays are in rle.jl.

# ---------------------------------------------------------------------------
# Properties of the storage types
# ---------------------------------------------------------------------------

# Arrays with a fixed number of bits per element: any element can be located
const ANY_FIXED = Union{GDSArray,GDSUnsignedBit,GDSSignedBit,GDSPackedReal,GDSFixedStr}

"""Number of bits of an element on disk."""
bits_of(::GDSArray{T}) where {T} = 8 * sizeof(T)
bits_of(::Union{GDSUnsignedBit{N},GDSSignedBit{N}}) where {N} = N
bits_of(::GDSPackedReal{T}) where {T} = 8 * sizeof(T)
bits_of(n::GDSFixedStr) = 8 * n.esize

"""The Julia type that elements are read as."""
read_type(::GDSArray{T}) where {T} = T
read_type(::GDSArray{Int24}) = Int32
read_type(::GDSArray{UInt24}) = UInt32
read_type(::GDSUnsignedBit{N}) where {N} = bit_elem_type(N, false)
read_type(::GDSSignedBit{N}) where {N} = bit_elem_type(N, true)
read_type(::GDSPackedReal) = Float64
read_type(::GDSSpArray{T}) where {T} = T
read_type(::GDSVLInt) = Int64
read_type(::GDSVLUInt) = UInt64
read_type(::ANY_STRING) = String
read_type(::GDSRLEArray{T}) where {T} = T

# ---------------------------------------------------------------------------
# Whole-array decoding
# ---------------------------------------------------------------------------

"""
    decode(n, raw, total) -> Vector

Decode `total` elements of the array node `n` from its (already decompressed)
data bytes `raw`.
"""
decode(n::ANY_FIXED, raw::Vector{UInt8}, total::Int) = decode_span(n, raw, total, 0)
decode(n::Union{ANY_VLINT,ANY_VLSTR}, raw::Vector{UInt8}, total::Int) = decode_to(n, raw, total)[1]
decode(::GDSSpArray{T}, raw::Vector{UInt8}, total::Int) where {T} = decode_sparse(raw, total, T)

"""
    decode_to(n, raw, total) -> (elements, offset)

As [`decode`](@ref), for types of variable length: the offset is that of the first byte
after the last element.
"""
decode_to(::GDSString{U}, raw::Vector{UInt8}, total::Int) where {U} = decode_indexed_str(raw, total, U)
decode_to(::GDSCString{U}, raw::Vector{UInt8}, total::Int) where {U} = decode_cstr(raw, total, U)
decode_to(::GDSVLInt, raw::Vector{UInt8}, total::Int) = decode_vlint(raw, total, true)
decode_to(::GDSVLUInt, raw::Vector{UInt8}, total::Int) = decode_vlint(raw, total, false)

"""
    decode_span(n, bytes, m, bit_off) -> Vector

Decode `m` consecutive elements of a fixed-width node from `bytes`, starting at
bit `bit_off` (0 unless the elements are bit-packed).
"""
decode_span(::GDSArray{T}, bytes::Vector{UInt8}, m::Int, ::Int) where {T} = _reinterpret_le(T, bytes, m)
decode_span(::GDSArray{Int24}, bytes::Vector{UInt8}, m::Int, ::Int) = decode_bitpack(bytes, m, 24, true)
decode_span(::GDSArray{UInt24}, bytes::Vector{UInt8}, m::Int, ::Int) = decode_bitpack(bytes, m, 24, false)
decode_span(::GDSUnsignedBit{N}, bytes::Vector{UInt8}, m::Int, bit_off::Int) where {N} =
    decode_bitpack(bytes, m, N, false; bit_offset = bit_off)
decode_span(::GDSSignedBit{N}, bytes::Vector{UInt8}, m::Int, bit_off::Int) where {N} =
    decode_bitpack(bytes, m, N, true; bit_offset = bit_off)
decode_span(n::GDSPackedReal{T}, bytes::Vector{UInt8}, m::Int, ::Int) where {T} =
    _dequantize(_packed_ints(T, bytes, m), packed_missing(T), n.offset, n.scale)
function decode_span(n::GDSFixedStr{U}, bytes::Vector{UInt8}, m::Int, ::Int) where {U}
    return decode_fixed_str(bytes, m, n.esize, U)
end

# --- fixed-width numbers ---

"""Reinterpret `n` little-endian elements of type `T` from a byte vector."""
function _reinterpret_le(::Type{T}, raw::Vector{UInt8}, n::Int) where {T}
    length(raw) < n * sizeof(T) &&
        throw(GDSArrayError("Data too short: $(length(raw)) < $(n * sizeof(T)) bytes"))
    v = Vector{T}(undef, n)
    if n > 0
        copyto!(reinterpret(UInt8, v), 1, raw, 1, n * sizeof(T))
        if ENDIAN_BOM == 0x01020304   # big-endian host: swap
            @inbounds for i in 1:n
                v[i] = bswap(v[i])
            end
        end
    end
    return v
end

# --- quantized reals ---

"""Default scale of packed reals (`InitialScale()` in dRealGDS.h)."""
default_scale(::Type{T}) where {T} =
    sizeof(T) == 1 ? 0.01 : sizeof(T) == 2 ? 0.0001 : sizeof(T) == 3 ? 0.00001 : 0.000001

"""The integer that stands for `NaN` in packed reals."""
packed_missing(::Type{T}) where {T} =
    T <: Signed ? -(Int64(1) << (8 * sizeof(T) - 1)) : (Int64(1) << (8 * sizeof(T))) - 1

_packed_ints(::Type{T}, bytes, m) where {T} = _reinterpret_le(T, bytes, m)
_packed_ints(::Type{Int24}, bytes, m) = decode_bitpack(bytes, m, 24, true)
_packed_ints(::Type{UInt24}, bytes, m) = decode_bitpack(bytes, m, 24, false)

function _dequantize(ints::Vector{T}, missing_val::Int64, offset::Float64, scale::Float64) where {T}
    miss = missing_val % T
    return Float64[v == miss ? NaN : Float64(v) * scale + offset for v in ints]
end

# --- strings ---

# An element of variable length takes at least one byte. This is checked first, as damaged
# dimensions could need a huge amount of memory.
_check_count(raw::Vector{UInt8}, n::Int) = n <= length(raw) ||
    throw(GDSArrayError("Data too short: $(length(raw)) bytes for $n elements"))

# Read one code unit, little-endian.
_read_unit(io::IO, ::Type{U}) where {U} = ltoh(read(io, U))

_units_to_string(units::Vector{UInt8}) = String(units)
_units_to_string(units::Vector{UInt16}) = utf16_to_string(units)
_units_to_string(units::Vector{UInt32}) = String(Char.(units))

"""
    decode_fixed_str(raw, n, esize, U) -> Vector{String}

Decode `n` fixed-length strings of `esize` bytes each (code units `U`),
truncated at the first NUL code unit. Covers dFStr8/dFStr16/dFStr32.
"""
function decode_fixed_str(raw::Vector{UInt8}, n::Int, esize::Int, ::Type{U}) where {U}
    length(raw) < n * esize &&
        throw(GDSArrayError("Data too short: $(length(raw)) < $(n * esize) bytes"))
    out = Vector{String}(undef, n)
    if U === UInt8                               # UTF-8 fast path: slice up to first NUL
        @inbounds for i in 1:n
            base = (i - 1) * esize
            e = base; stop = base + esize
            while e < stop && raw[e + 1] != 0x00
                e += 1
            end
            out[i] = String(raw[base+1 : e])
        end
        return out
    end
    ncu = esize ÷ sizeof(U)
    io = IOBuffer(raw)
    @inbounds for i in 1:n
        seek(io, (i - 1) * esize)
        units = U[]
        for _ in 1:ncu
            u = _read_unit(io, U)
            u == 0 && break
            push!(units, u)
        end
        out[i] = _units_to_string(units)
    end
    return out
end

# The number of code units of the string that follows, which should be in the data
function _read_strlen(io::IOBuffer, ::Type{U}) where {U}
    len = read_packed_u64(io)
    len <= bytesavailable(io) ÷ sizeof(U) || throw(GDSArrayError("Invalid string length"))
    return Int(len)
end

"""
    decode_indexed_str(raw, n, U) -> (Vector{String}, offset)

Decode `n` indexed-variable strings: a packed code-unit count followed by that
many code units. Covers dStr8/dStr16/dStr32 (dStrGDS.h CdString).
"""
function decode_indexed_str(raw::Vector{UInt8}, n::Int, ::Type{U}) where {U}
    _check_count(raw, n)
    io = IOBuffer(raw)
    out = Vector{String}(undef, n)
    if U === UInt8                               # UTF-8 fast path: slice the byte run
        for i in 1:n
            len = _read_strlen(io, U)
            p = position(io)
            out[i] = String(raw[p+1 : p+len])
            skip(io, len)
        end
        return out, position(io)
    end
    @inbounds for i in 1:n
        len = _read_strlen(io, U)
        units = Vector{U}(undef, len)
        for j in 1:len
            units[j] = _read_unit(io, U)
        end
        out[i] = _units_to_string(units)
    end
    return out, position(io)
end

"""
    decode_cstr(raw, n, U) -> (Vector{String}, offset)

Decode `n` NUL-terminated strings (code units until a zero unit). Covers
dVStr8/dVStr16/dVStr32 (dStrGDS.h CdCString).
"""
function decode_cstr(raw::Vector{UInt8}, n::Int, ::Type{U}) where {U}
    _check_count(raw, n)
    out = Vector{String}(undef, n)
    if U === UInt8                               # UTF-8 fast path: slice up to each NUL
        pos = 0; len = length(raw)
        @inbounds for i in 1:n
            start = pos
            while pos < len && raw[pos + 1] != 0x00
                pos += 1
            end
            pos < len || throw(GDSArrayError("Unexpected end of the data"))
            out[i] = String(raw[start+1 : pos])
            pos += 1                             # skip the NUL terminator
        end
        return out, pos
    end
    io = IOBuffer(raw)
    @inbounds for i in 1:n
        units = U[]
        while true
            u = _read_unit(io, U)
            u == 0 && break
            push!(units, u)
        end
        out[i] = _units_to_string(units)
    end
    return out, position(io)
end

# --- sparse arrays ---

"""
    decode_sparse(raw, total, T) -> Vector{T}

Reconstruct a dense vector from the sparse stream: alternating zero-run counts
(`read_nzero`) and explicit non-zero values. A count of 0 means one explicit
value follows; a positive count means that many zeros. (dSparse.h read_sp.)
"""
function decode_sparse(raw::Vector{UInt8}, total::Int, ::Type{T}) where {T}
    out = zeros(T, total)
    io = IOBuffer(raw)
    produced = 0
    while produced < total
        nzero = _read_nzero(io)
        if nzero == 0
            produced += 1
            out[produced] = ltoh(read(io, T))
        else
            produced += Int(nzero)   # already zero-initialized
        end
    end
    return out
end

# u16 count, or (when 0xFFFF) a following 6-byte TdGDSPos (dSparse.h read_nzero)
function _read_nzero(io::IO)
    v = read_u16(io)
    v < 0xFFFF && return Int64(v)
    return read_gdspos(io)
end

# --- variable-length integers ---

"""
    decode_vlint(raw, total, signed) -> (Vector, offset)

Decode `total` variable-length integers (7 bits/byte, 0x80 continuation; a 9th
continuation forces bit 63). Signed values are zig-zag encoded. (dVLIntGDS.h.)
"""
function decode_vlint(raw::Vector{UInt8}, total::Int, signed::Bool)
    _check_count(raw, total)
    out = Vector{signed ? Int64 : UInt64}(undef, total)
    len = length(raw)
    pos = 1                                  # 1-based index into `raw` (bounds-checked)
    @inbounds for i in 1:total
        v = UInt64(0); shift = 0
        while true
            pos <= len || throw(GDSArrayError("dVL: truncated varint stream"))
            b = raw[pos]; pos += 1
            v |= UInt64(b & 0x7f) << shift
            (b & 0x80) == 0 && break
            shift += 7
            if shift >= 63
                v |= 0x8000000000000000
                break
            end
        end
        if signed
            h = reinterpret(Int64, v >> 1)
            out[i] = (v & 0x01) == 0 ? h : ~h
        else
            out[i] = v
        end
    end
    return out, pos - 1
end

# ---------------------------------------------------------------------------
# Checkpoints in the file, for reading a part of variable-length types
# ---------------------------------------------------------------------------

const INDEX_STRIDE = 65536

"""
    load_index(n, bytes, size) -> (elements, positions)

Decode the INDEX stream of a node with `size` bytes of data: the elements (from 0) with
a checkpoint, and the offset of each one in the data.
"""
function load_index end

# strings and variable-length integers: the offset of each INDEX_STRIDE-th element
# (CdVarLenIndex in dStruct.cpp)
function load_index(::Union{ANY_VLINT,ANY_VLSTR}, bytes::Vector{UInt8}, ::Integer)
    io = IOBuffer(bytes)
    pos = Int64[read_gdspos(io) for _ in 1:length(bytes) ÷ GDS_POS_SIZE]
    elem = Int64.(eachindex(pos)) .* INDEX_STRIDE
    # An element takes at least one byte: a smaller offset is a gap, which gdsfmt before
    # 1.50.2 left when appending to a node that had no index.
    known = pos .>= elem
    return elem[known], pos[known]
end

# sparse and run-length encoded arrays: 14-byte entries, the element and its offset
function load_index(n::Union{GDSSpArray,GDSRLEArray}, bytes::Vector{UInt8}, size::Integer)
    elem, pos = Int64[], Int64[]
    total = prod(n.dim)
    io = IOBuffer(bytes)
    last_e = last_p = Int64(0)
    for _ in 1:length(bytes) ÷ 14
        e, p = read_i64(io), read_gdspos(io)
        # both are in increasing order; if not, the table is damaged from here on
        last_e < e <= total && last_p < p <= size || break
        push!(elem, e)
        push!(pos, p)
        last_e, last_p = e, p
    end
    return elem, pos
end
