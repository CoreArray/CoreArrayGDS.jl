# Decoding the data stream of each storage type into Julia arrays, whole or in
# part. Everything dispatches on the node type, see types.jl.
#
# Reference: gdsfmt/src/CoreArray dStruct.cpp, dStrGDS.h, dBitGDS.h, dRealGDS.h,
# dSparse.h, dVLIntGDS.h.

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
read_type(n::AbstractGDSArray) = throw(GDSArrayError(
    "Reading the storage '$(storage_label(n))' is not yet supported"))

"""Whether the data of a node can be read."""
is_supported(::AbstractGDSArray) = true
is_supported(::GDSRLEArray) = false

# ---------------------------------------------------------------------------
# Whole-array decoding
# ---------------------------------------------------------------------------

"""
    decode(n, raw, total) -> Vector

Decode `total` elements of the array node `n` from its (already decompressed)
data bytes `raw`.
"""
decode(n::ANY_FIXED, raw::Vector{UInt8}, total::Int) = decode_span(n, raw, total, 0)
decode(::GDSString{U}, raw::Vector{UInt8}, total::Int) where {U} = decode_indexed_str(raw, total, U)
decode(::GDSCString{U}, raw::Vector{UInt8}, total::Int) where {U} = decode_cstr(raw, total, U)
decode(::GDSSpArray{T}, raw::Vector{UInt8}, total::Int) where {T} = decode_sparse(raw, total, T)
decode(::GDSVLInt, raw::Vector{UInt8}, total::Int) = decode_vlint(raw, total, true)
decode(::GDSVLUInt, raw::Vector{UInt8}, total::Int) = decode_vlint(raw, total, false)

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

"""
    decode_indexed_str(raw, n, U) -> Vector{String}

Decode `n` indexed-variable strings: a packed code-unit count followed by that
many code units. Covers dStr8/dStr16/dStr32 (dStrGDS.h CdString).
"""
function decode_indexed_str(raw::Vector{UInt8}, n::Int, ::Type{U}) where {U}
    io = IOBuffer(raw)
    out = Vector{String}(undef, n)
    if U === UInt8                               # UTF-8 fast path: slice the byte run
        for i in 1:n
            len = Int(read_packed_u64(io))
            p = position(io)
            out[i] = String(raw[p+1 : p+len])
            skip(io, len)
        end
        return out
    end
    @inbounds for i in 1:n
        len = Int(read_packed_u64(io))
        units = Vector{U}(undef, len)
        for j in 1:len
            units[j] = _read_unit(io, U)
        end
        out[i] = _units_to_string(units)
    end
    return out
end

"""
    decode_cstr(raw, n, U) -> Vector{String}

Decode `n` NUL-terminated strings (code units until a zero unit). Covers
dVStr8/dVStr16/dVStr32 (dStrGDS.h CdCString).
"""
function decode_cstr(raw::Vector{UInt8}, n::Int, ::Type{U}) where {U}
    out = Vector{String}(undef, n)
    if U === UInt8                               # UTF-8 fast path: slice up to each NUL
        pos = 0; len = length(raw)
        @inbounds for i in 1:n
            start = pos
            while pos < len && raw[pos + 1] != 0x00
                pos += 1
            end
            out[i] = String(raw[start+1 : pos])
            pos += 1                             # skip the NUL terminator
        end
        return out
    end
    io = IOBuffer(raw)
    @inbounds for i in 1:n
        units = U[]
        while !eof(io)
            u = _read_unit(io, U)
            u == 0 && break
            push!(units, u)
        end
        out[i] = _units_to_string(units)
    end
    return out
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
        eof(io) && break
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
    decode_vlint(raw, total, signed) -> Vector

Decode `total` variable-length integers (7 bits/byte, 0x80 continuation; a 9th
continuation forces bit 63). Signed values are zig-zag encoded. (dVLIntGDS.h.)
"""
function decode_vlint(raw::Vector{UInt8}, total::Int, signed::Bool)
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
    return out
end

# ---------------------------------------------------------------------------
# Partial decoding of variable-length types, from the checkpoints in the file
# ---------------------------------------------------------------------------

# Load a varint/sparse INDEX stream as a vector of 6-byte byte-positions: entry
# k (1-based) = data-stream byte offset of element k*65536 (dVLIntGDS.h:312).
function _load_vlint_index(idxbytes::Vector{UInt8})
    nck = length(idxbytes) ÷ GDS_POS_SIZE
    pos = Vector{Int64}(undef, nck)
    io = IOBuffer(idxbytes)
    @inbounds for k in 1:nck
        pos[k] = read_gdspos(io)
    end
    return pos
end

"""
    decode_vlint_range(sliceread, idxbytes, sz, e0, m, signed) -> Vector

Decode `m` variable-length integers starting at 0-based element index `e0`, using
the 64K-checkpoint INDEX to seek near `e0` and forward-decoding the rest. Bytes
are pulled in chunks via `sliceread(off, len)` (so it stays memory-bounded);
`sz` is the data stream's total byte size.
"""
function decode_vlint_range(sliceread, idxbytes::Vector{UInt8}, sz::Int64,
                            e0::Int, m::Int, signed::Bool)
    idx = _load_vlint_index(idxbytes)
    b = e0 >> 16                                   # 64K block containing e0
    start_elem = b << 16
    start_byte = (b == 0 || b > length(idx)) ? Int64(0) : idx[b]
    skipn = e0 - start_elem                         # elements to discard before e0
    need = skipn + m
    T = signed ? Int64 : UInt64
    out = Vector{T}(undef, m)
    CHUNK = 1 << 16
    buf = sliceread(start_byte, Int(min(CHUNK, sz - start_byte)))
    nextpos = start_byte + length(buf); bi = 1
    produced = 0
    @inbounds for e in 0:need-1
        v = UInt64(0); shift = 0
        while true
            if bi > length(buf)
                nextpos >= sz && throw(GDSArrayError("varint range: stream underrun"))
                take = Int(min(CHUNK, sz - nextpos))
                buf = sliceread(nextpos, take); nextpos += take; bi = 1
            end
            bb = buf[bi]; bi += 1
            v |= UInt64(bb & 0x7f) << shift
            (bb & 0x80) == 0 && break
            shift += 7
            if shift >= 63
                v |= 0x8000000000000000
                break
            end
        end
        if e >= skipn
            produced += 1
            out[produced] = if signed
                h = reinterpret(Int64, v >> 1)
                (v & 0x01) == 0 ? h : ~h
            else
                v
            end
        end
    end
    return out
end

# Sparse INDEX: 14-byte entries (Int64 array-index reached, 6-byte byte-position),
# one per 65536 records. Returns parallel (arrayIndex, bytePos) vectors.
function _load_sparse_index(idxbytes::Vector{UInt8})
    ne = length(idxbytes) ÷ 14
    ai = Vector{Int64}(undef, ne); bp = Vector{Int64}(undef, ne)
    io = IOBuffer(idxbytes)
    @inbounds for k in 1:ne
        ai[k] = read_i64(io); bp[k] = read_gdspos(io)
    end
    return ai, bp
end

"""
    decode_sparse_range(sliceread, idxbytes, sz, e0, m, T) -> Vector{T}

Reconstruct `m` dense elements of a sparse array starting at 0-based element `e0`,
binary-searching the 64K-record INDEX for the nearest checkpoint ≤ `e0` and
forward-decoding the sparse stream (zero runs + explicit non-zeros) from there.
Bytes are pulled in chunks via `sliceread` (memory-bounded).
"""
function decode_sparse_range(sliceread, idxbytes::Vector{UInt8}, sz::Int64,
                             e0::Int, m::Int, ::Type{T}) where {T}
    ai, bp = _load_sparse_index(idxbytes)
    cur_elem = 0; cur_byte = Int64(0)                  # default: start of stream
    lo, hi, best = 1, length(ai), 0                    # largest checkpoint arrIdx ≤ e0
    while lo <= hi
        mid = (lo + hi) >>> 1
        if ai[mid] <= e0
            best = mid; lo = mid + 1
        else
            hi = mid - 1
        end
    end
    best > 0 && (cur_elem = Int(ai[best]); cur_byte = bp[best])

    out = zeros(T, m)
    target = e0 + m
    esz = sizeof(T)
    CHUNK = 1 << 16
    buf = sliceread(cur_byte, Int(min(CHUNK, sz - cur_byte)))
    nextpos = cur_byte + length(buf); bi = 1
    # ensure ≥ k bytes available from bi (stitching across chunk boundaries)
    ensure! = k -> begin
        if bi + k - 1 > length(buf)
            rem = buf[bi:end]
            take = Int(min(CHUNK, sz - nextpos))
            buf = vcat(rem, sliceread(nextpos, take)); nextpos += take; bi = 1
        end
    end
    @inbounds while cur_elem < target
        ensure!(2)
        n16 = UInt16(buf[bi]) | (UInt16(buf[bi+1]) << 8); bi += 2
        if n16 == 0x0000                               # explicit non-zero value follows
            ensure!(esz)
            v = _reinterpret_le(T, buf[bi:bi+esz-1], 1)[1]; bi += esz
            (cur_elem >= e0) && (out[cur_elem - e0 + 1] = v)
            cur_elem += 1
        elseif n16 == 0xFFFF                            # big zero run: 6-byte count
            ensure!(GDS_POS_SIZE)
            z = Int64(0)
            for s in 0:GDS_POS_SIZE-1; z |= Int64(buf[bi+s]) << (8s); end
            bi += GDS_POS_SIZE
            cur_elem += Int(z)
        else                                           # n16 zeros
            cur_elem += Int(n16)
        end
    end
    return out
end

