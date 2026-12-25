# Encoding Julia arrays into the data stream of each storage type: the inverse of
# the decoders in storage.jl / bitpack.jl.
#
# Reference: gdsfmt/src/CoreArray dStrGDS.h, dBitGDS.h, dRealGDS.h, dSparse.h,
# dVLIntGDS.h (the Write paths). Run-length encoded arrays are in rle.jl.

"""
    encode!(n, A) -> (data, index)

Encode `A` for the storage type of the array node `n`, setting the fields of `n`
that depend on the data. `index` holds the checkpoints of variable-length types,
`nothing` for the other types.
"""
function encode! end

# --- fixed-width numbers ---
encode!(::GDSArray{T}, A::AbstractArray) where {T} =
    Vector{UInt8}(reinterpret(UInt8, htol.(convert(Vector{T}, vec(A))))), nothing

encode!(::Union{GDSArray{Int24},GDSArray{UInt24}}, A::AbstractArray) =
    encode_bitpack(A, 24), nothing

# --- bit-packed integers ---
encode!(::Union{GDSUnsignedBit{N},GDSSignedBit{N}}, A::AbstractArray) where {N} =
    encode_bitpack(A, N), nothing

# --- quantized reals ---
function encode!(n::GDSPackedReal{T}, A::AbstractArray) where {T}
    missing_val = packed_missing(T)
    lo, hi = T <: Signed ? (missing_val + 1, -missing_val - 1) : (Int64(0), missing_val - 1)
    nbit, signed = 8 * sizeof(T), T <: Signed
    io = IOBuffer()
    inv = 1.0 / n.scale
    for v in A
        # ties are rounded away from zero, as by round() in C
        x = round((Float64(v) - n.offset) * inv, RoundNearestTiesAway)
        # a value that cannot be stored becomes NaN: out of range, infinite or NaN
        _write_int_n(io, lo <= x <= hi ? Int64(x) : missing_val, nbit, signed)
    end
    return take!(io), nothing
end

function _write_int_n(io::IO, v::Int64, nbit::Int, signed::Bool)
    if nbit == 8
        signed ? write_i8(io, v) : write_u8(io, v & 0xff)
    elseif nbit == 16
        signed ? write_i16(io, v) : write_u16(io, v & 0xffff)
    elseif nbit == 24
        u = UInt32(reinterpret(UInt64, v) & 0xffffff)
        write_u8(io, u & 0xff); write_u8(io, (u >> 8) & 0xff); write_u8(io, (u >> 16) & 0xff)
    else
        signed ? write_i32(io, v) : write_u32(io, v & 0xffffffff)
    end
end

# --- variable-length integers (dVL_Int zigzag / dVL_UInt plain) ---
# The index holds the 6-byte data-stream position of each INDEX_STRIDE-th element
# (dVLIntGDS.h: fPersistIndex).
_to_vlint(::GDSVLUInt, v) = UInt64(v)
function _to_vlint(::GDSVLInt, v)
    x = Int64(v)
    return reinterpret(UInt64, (x << 1) ⊻ (x >> 63))         # zig-zag
end

function encode!(n::ANY_VLINT, A::AbstractArray)
    io = IOBuffer()
    idx = IOBuffer()
    count = 0
    for v in A
        _write_vlint_u(io, _to_vlint(n, v))
        count += 1
        count % INDEX_STRIDE == 0 && write_gdspos(idx, position(io))
    end
    return take!(io), take!(idx)
end

# 7 bits/byte; the 9th byte carries bits 56-62 with bit 63 as its continuation
# flag (mirrors dVLIntGDS.h read).
function _write_vlint_u(io::IO, u::UInt64)
    shift = 0
    while true
        if shift == 56
            b = UInt8((u >> 56) & 0x7f)
            ((u >> 63) & 0x1) == 0x1 && (b |= 0x80)
            write_u8(io, b)
            return
        end
        b = UInt8((u >> shift) & 0x7f)
        if (u >> (shift + 7)) == 0
            write_u8(io, b)
            return
        else
            write_u8(io, b | 0x80)
            shift += 7
        end
    end
end

# --- sparse (RLE zeros + explicit nonzeros), matches dSparse.h Write/SpWriteZero ---
_is_zero(v::AbstractFloat) = reinterpret(Unsigned, v) == 0
_is_zero(v) = v == 0

# The index holds one 14-byte entry — Int64 array-index + 6-byte byte-position —
# per 65536 *records* (each zero-run chunk or explicit non-zero is a record),
# enabling coarse random access (dSparse.h:722).
function encode!(::GDSSpArray{T}, A::AbstractArray) where {T}
    io = IOBuffer()
    idx = IOBuffer()
    flat = vec(A)
    nzero = 0
    rec = Ref(0)
    # checkpoint after each record: store (array index reached, byte position)
    checkpoint! = arrIdx -> begin
        rec[] += 1
        (rec[] & 0xFFFF) == 0 && (write_i64(idx, Int64(arrIdx)); write_gdspos(idx, position(io)))
    end
    # flush `nzero` zeros ending just before 0-based element `boundary`
    flush_zeros! = boundary -> begin
        nzero <= 0 && return
        up = 0xFFFF - 1
        if nzero <= up * 3
            while nzero > 0
                L = min(nzero, up)
                write_u16(io, L)
                checkpoint!(boundary - nzero + L)        # gdsfmt: I.Ptr-1 - fNumZero + L
                nzero -= L
            end
        else
            write_u16(io, 0xFFFF); write_gdspos(io, nzero)
            checkpoint!(boundary)                         # gdsfmt: I.Ptr-1
            nzero = 0
        end
    end
    @inbounds for j0 in 1:length(flat)                    # j0 == gdsfmt I.Ptr (1-based)
        v = flat[j0]
        if _is_zero(v)
            nzero += 1
        else
            flush_zeros!(j0 - 1)
            write_u16(io, 0); write(io, htol(T(v)))
            checkpoint!(j0)                               # gdsfmt: I.Ptr
        end
    end
    flush_zeros!(length(flat))                            # trailing zeros
    return take!(io), take!(idx)
end

# --- strings ---
# The code units of `s` in UTF-8, UTF-16 or UTF-32
_code_units(::Type{UInt8}, s::AbstractString) = codeunits(String(s))
_code_units(::Type{UInt16}, s::AbstractString) = string_to_utf16(s)
_code_units(::Type{UInt32}, s::AbstractString) = UInt32[UInt32(c) for c in s]

_write_units(io::IO, units::AbstractVector{UInt8}) = write(io, units)
_write_units(io::IO, units) = write(io, htol.(units))

# indexed-variable (dStr*): packed code-unit count + units
function _write_string(io::IO, ::GDSString{U}, s::AbstractString) where {U}
    units = _code_units(U, s)
    write_packed_u64(io, length(units))
    _write_units(io, units)
end

# NUL-terminated (dVStr*): units + zero unit
function _write_string(io::IO, ::GDSCString{U}, s::AbstractString) where {U}
    _write_units(io, _code_units(U, s))
    write(io, zero(U))
end

# The index is the same as that of variable-length integers.
function encode!(n::ANY_VLSTR, A::AbstractArray)
    io = IOBuffer()
    idx = IOBuffer()
    for (count, s) in enumerate(A)
        _write_string(io, n, s)
        count % INDEX_STRIDE == 0 && write_gdspos(idx, position(io))
    end
    return take!(io), take!(idx)
end

# fixed (dFStr*): NUL-padded to the longest string, whose byte length is ESIZE
function encode!(n::GDSFixedStr{U}, A::AbstractArray) where {U}
    units = [_code_units(U, s) for s in vec(A)]
    maxlen = maximum(length, units; init=0)
    n.esize = maxlen * sizeof(U)
    io = IOBuffer()
    for u in units
        _write_units(io, u)
        _write_units(io, zeros(U, maxlen - length(u)))
    end
    return take!(io), nothing
end
