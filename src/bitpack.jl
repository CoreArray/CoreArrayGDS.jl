# Sub-byte bit-packed integer decoding (dBit1..dBit32, dSBit2..dSBit32).
#
# Elements are packed LSB-first, contiguously: element `i` occupies bits
# [i*nbit, (i+1)*nbit). Signed types sign-extend from the top (nbit-1) bit.
# dBit1, dBit2 and dBit4 (the genotype-style hot paths) have specialized unpackers.
#
# Reference: gdsfmt/src/CoreArray/dBitGDS.h (ALLOC_FUNC::Read, BitSet_IfSigned)
# and dBit.h (BIT_INTEGER widths / signedness).

"""
    bit_elem_type(nbit, signed) -> DataType

The natural in-memory integer type CoreArray uses for a packed width
(dBit.h: widths 1..8 -> 8-bit, 9..16 -> 16-bit, 17..32 -> 32-bit).
"""
function bit_elem_type(nbit::Int, signed::Bool)
    if nbit <= 8
        return signed ? Int8 : UInt8
    elseif nbit <= 16
        return signed ? Int16 : UInt16
    else
        return signed ? Int32 : UInt32
    end
end

"""
    decode_bitpack(raw, total, nbit, signed; bit_offset=0) -> Vector

Unpack `total` integers of `nbit` bits each from `raw` (LSB-first), sign-extending
when `signed`. Returns a vector of the natural element type for `nbit`. Decoding
starts at `bit_offset` bits into `raw` (so a ranged read may pass the byte range
covering an element span that does not begin on a byte boundary).
"""
function decode_bitpack(raw::Vector{UInt8}, total::Int, nbit::Int, signed::Bool;
                        bit_offset::Int = 0)
    T = bit_elem_type(nbit, signed)
    out = Vector{T}(undef, total)
    total == 0 && return out
    # Dedicated byte-batched unpackers for the common genotype-style widths
    # (mirror CoreArray's per-width dBitGDS_Bit*.h::Decode): the aligned bulk is
    # processed a whole byte at a time with no inner bit loop.
    if !signed
        nbit == 1 && return _unpack_bit1!(out, raw, total, bit_offset)
        nbit == 2 && return _unpack_bit2!(out, raw, total, bit_offset)
        nbit == 4 && return _unpack_bit4!(out, raw, total, bit_offset)
    else
        nbit == 2 && return _unpack_sbit2!(out, raw, total, bit_offset)
        nbit == 4 && return _unpack_sbit4!(out, raw, total, bit_offset)
    end
    need = (bit_offset + total * nbit + 7) >> 3
    length(raw) < need && throw(GDSArrayError("dBit$nbit: data too short ($(length(raw)) < $need)"))
    sign_bit = UInt32(1) << (nbit - 1)
    ext = ~((UInt32(1) << nbit) - UInt32(1))      # high-bit fill for sign extension
    bitpos = bit_offset
    @inbounds for i in 1:total
        byte_idx = bitpos >> 3
        bit_off = bitpos & 7
        v = UInt32(0)
        got = 0
        while got < nbit
            b = raw[byte_idx + 1]
            take = min(8 - bit_off, nbit - got)
            mask = (UInt32(1) << take) - UInt32(1)
            v |= (UInt32(b >> bit_off) & mask) << got
            got += take
            bit_off += take
            if bit_off == 8
                bit_off = 0
                byte_idx += 1
            end
        end
        if signed && (v & sign_bit) != 0
            v |= ext
        end
        out[i] = signed ? (v % T) : (v % T)
        bitpos += nbit
    end
    return out
end

# Branchless sign extension of a sub-byte value to Int8 (signed dSBit*).
@inline _sext2(v::UInt8) = (((v & 0x03) ⊻ 0x02) - 0x02) % Int8   # 2-bit: 0,1,-2,-1
@inline _sext4(v::UInt8) = (((v & 0x0f) ⊻ 0x08) - 0x08) % Int8   # 4-bit: 0..7,-8..-1

# The five hot widths below all share one shape: decode the (possibly partial)
# leading byte element-by-element until byte-aligned, then the aligned bulk a
# whole byte at a time (unrolled, no inner bit loop), then a partial trailing
# byte. `off` is the starting bit within `raw` (always a multiple of `nbit`).

# dBit1: 8 values/byte, bit j = value j (LSB first).
function _unpack_bit1!(out::Vector{UInt8}, raw::Vector{UInt8}, total::Int, off::Int = 0)
    total == 0 && return out
    need = (off + total + 7) >> 3
    length(raw) < need && throw(GDSArrayError("dBit1: data too short"))
    i = 1; bp = off >> 3; skip = off & 7
    @inbounds begin
        if skip != 0                              # leading partial byte
            b = raw[bp + 1]
            for k in skip:7
                i > total && return out
                out[i] = (b >> k) & 0x01; i += 1
            end
            bp += 1
        end
        while i + 7 <= total                      # aligned bulk: 8/byte
            b = raw[bp + 1]
            out[i]   =  b       & 0x01; out[i+1] = (b>>1) & 0x01
            out[i+2] = (b >> 2) & 0x01; out[i+3] = (b>>3) & 0x01
            out[i+4] = (b >> 4) & 0x01; out[i+5] = (b>>5) & 0x01
            out[i+6] = (b >> 6) & 0x01; out[i+7] =  b>>7
            i += 8; bp += 1
        end
        if i <= total                             # trailing partial byte
            b = raw[bp + 1]; k = 0
            while i <= total
                out[i] = (b >> k) & 0x01; i += 1; k += 1
            end
        end
    end
    return out
end

# dBit2: 4 values/byte, 2 bits each (LSB first). Genotype hot path.
function _unpack_bit2!(out::Vector{UInt8}, raw::Vector{UInt8}, total::Int, off::Int = 0)
    total == 0 && return out
    need = (off + 2 * total + 7) >> 3
    length(raw) < need && throw(GDSArrayError("dBit2: data too short"))
    i = 1; bp = off >> 3; skip = (off & 7) >> 1
    @inbounds begin
        if skip != 0
            b = raw[bp + 1]
            for k in skip:3
                i > total && return out
                out[i] = (b >> (k << 1)) & 0x03; i += 1
            end
            bp += 1
        end
        while i + 3 <= total                      # aligned bulk: 4/byte
            b = raw[bp + 1]
            out[i]   =  b       & 0x03; out[i+1] = (b >> 2) & 0x03
            out[i+2] = (b >> 4) & 0x03; out[i+3] =  b >> 6
            i += 4; bp += 1
        end
        if i <= total
            b = raw[bp + 1]; k = 0
            while i <= total
                out[i] = (b >> (k << 1)) & 0x03; i += 1; k += 1
            end
        end
    end
    return out
end

# dBit4: 2 values/byte (low nibble, high nibble).
function _unpack_bit4!(out::Vector{UInt8}, raw::Vector{UInt8}, total::Int, off::Int = 0)
    total == 0 && return out
    need = (off + 4 * total + 7) >> 3
    length(raw) < need && throw(GDSArrayError("dBit4: data too short"))
    i = 1; bp = off >> 3
    @inbounds begin
        if (off & 7) >> 2 != 0                    # skip==1: only the high nibble remains
            out[i] = raw[bp + 1] >> 4; i += 1; bp += 1
            i > total && return out
        end
        while i + 1 <= total                      # aligned bulk: 2/byte
            b = raw[bp + 1]
            out[i] = b & 0x0f; out[i+1] = b >> 4
            i += 2; bp += 1
        end
        if i <= total
            out[i] = raw[bp + 1] & 0x0f
        end
    end
    return out
end

# dSBit2: signed 2-bit (values -2..1), 4 values/byte.
function _unpack_sbit2!(out::Vector{Int8}, raw::Vector{UInt8}, total::Int, off::Int = 0)
    total == 0 && return out
    need = (off + 2 * total + 7) >> 3
    length(raw) < need && throw(GDSArrayError("dSBit2: data too short"))
    i = 1; bp = off >> 3; skip = (off & 7) >> 1
    @inbounds begin
        if skip != 0
            b = raw[bp + 1]
            for k in skip:3
                i > total && return out
                out[i] = _sext2(b >> (k << 1)); i += 1
            end
            bp += 1
        end
        while i + 3 <= total                      # aligned bulk: 4/byte
            b = raw[bp + 1]
            out[i]   = _sext2(b);      out[i+1] = _sext2(b >> 2)
            out[i+2] = _sext2(b >> 4); out[i+3] = _sext2(b >> 6)
            i += 4; bp += 1
        end
        if i <= total
            b = raw[bp + 1]; k = 0
            while i <= total
                out[i] = _sext2(b >> (k << 1)); i += 1; k += 1
            end
        end
    end
    return out
end

# dSBit4: signed 4-bit (values -8..7), 2 values/byte.
function _unpack_sbit4!(out::Vector{Int8}, raw::Vector{UInt8}, total::Int, off::Int = 0)
    total == 0 && return out
    need = (off + 4 * total + 7) >> 3
    length(raw) < need && throw(GDSArrayError("dSBit4: data too short"))
    i = 1; bp = off >> 3
    @inbounds begin
        if (off & 7) >> 2 != 0                    # skip==1: only the high nibble remains
            out[i] = _sext4(raw[bp + 1] >> 4); i += 1; bp += 1
            i > total && return out
        end
        while i + 1 <= total                      # aligned bulk: 2/byte
            b = raw[bp + 1]
            out[i] = _sext4(b); out[i+1] = _sext4(b >> 4)
            i += 2; bp += 1
        end
        if i <= total
            out[i] = _sext4(raw[bp + 1])
        end
    end
    return out
end

"""
    encode_bitpack(A, nbit) -> Vector{UInt8}

Pack the low `nbit` (at most 32) bits of each integer in `A`, LSB first: the
inverse of [`decode_bitpack`](@ref).
"""
function encode_bitpack(A::AbstractArray, nbit::Int)
    out = zeros(UInt8, (length(A) * nbit + 7) >> 3)
    mask = (UInt64(1) << nbit) - UInt64(1)
    bitpos = 0
    @inbounds for v in A
        u = (Int64(v) % UInt64) & mask
        got = 0
        while got < nbit
            bit_off = bitpos & 7
            take = min(8 - bit_off, nbit - got)
            out[(bitpos >> 3) + 1] |= ((u >> got) << bit_off) % UInt8
            got += take
            bitpos += take
        end
    end
    return out
end
