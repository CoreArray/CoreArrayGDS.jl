# Run-length encoded arrays.
#
# The data are a sequence of records, each standing for the next L elements. The
# lowest bits of the first byte b of a record tell its kind:
#
#   b & 0x01 == 0      literal: L = (b >> 1) + 1 values follow, at most 128
#   b & 0x03 == 0x01   repeat: one value v follows, standing for L copies
#   b & 0x03 == 0x03   step: v and a step d follow, standing for v, v+d, v+2d, ...
#
# For the last two, L - 1 is a variable-length integer of at most 63 bits: the bits
# 2..6 of b are the lowest, bit 7 says that a byte with 7 more bits follows. Strings
# have no step records, and use the bits 1..6 of b. Numbers are little-endian; a
# string is its length as a variable-length integer and its UTF-8 bytes.
#
# The index stream holds checkpoints, 14 bytes each: the first element of a record
# (Int64) and its offset in the data stream (6 bytes).
#
# The encoder makes the same decisions as the one of gdsfmt, so that both write the
# same bytes for the same data.
#
# Reference: gdsfmt/src/CoreArray dRleGDS.h (CdRLEArray) and dRleGDS.cpp (CdRLEBase,
# RLE_StepValue, RLE_StepCand).

const RLE_LITERAL = 0x00
const RLE_REPEAT  = 0x01
const RLE_STEP    = 0x03
const RLE_MAX_LITERAL = 128

# There is a checkpoint for the record holding each multiple of the stride.
_rle_stride(::Type) = 65536
_rle_stride(::Type{String}) = 4096

# Bits of L - 1 in the first byte of a repeat or step record
_rle_head_bits(::Type) = 5
_rle_head_bits(::Type{String}) = 6

_rle_corrupt() = throw(GDSArrayError("Invalid run-length encoded data"))

# The i-th value (from 0) of a step record. Integers wrap around. The product and the
# sum are rounded one after the other; a fused multiply-add could give another value.
rle_step(v::T, d::T, i::Int64) where {T<:Integer} = v + (i % T) * d
rle_step(v::Float64, d::Float64, i::Int64) = v + Float64(i) * d
rle_step(v::Float32, d::Float32, i::Int64) = Float32(Float64(v) + Float64(i) * Float64(d))

# ---------------------------------------------------------------------------
# Decoding
# ---------------------------------------------------------------------------

"""
The position in a run-length encoded array of `total` elements: the record visited
last. [`rle_read!`](@ref) moves it, using the checkpoints to skip records.
"""
mutable struct RLECursor{T}
    data::DataWindow
    total::Int64
    ck_elem::Vector{Int64}           # checkpoints: first element ...
    ck_pos::Vector{Int64}            # ... and byte offset of a record
    # the current record
    first::Int64                     # its first element, from 0
    len::Int64                       # number of elements, 0 if there is no record
    kind::UInt8
    next::Int64                      # byte offset of the next record
    pos::Int64                       # literal numbers: byte offset of the first one
    strs::Vector{UnitRange{Int64}}   # literal strings: byte offsets of each one
    value::T
    step::T
end

function RLECursor{T}(data::DataWindow, total::Integer, index::Vector{UInt8}=UInt8[]) where {T}
    ck_elem, ck_pos = _load_elem_index(index)
    blank = T === String ? "" : zero(T)
    return RLECursor{T}(data, total, ck_elem, ck_pos, 0, 0, RLE_LITERAL, 0, 0,
                        UnitRange{Int64}[], blank, blank)
end

# The value at `pos`, and the offset after it
function _rle_value(::Type{T}, w::DataWindow, pos::Int64) where {T}
    o = locate!(w, pos, sizeof(T))
    return ltoh(only(reinterpret(T, view(w.buf, o+1:o+sizeof(T))))), pos + sizeof(T)
end
function _rle_value(::Type{String}, w::DataWindow, pos::Int64)
    r = _rle_string_at(w, pos)
    return _rle_string(w, r), last(r) + 1
end

# The byte offsets (from 0) of the string at `pos`, after its length
function _rle_string_at(w::DataWindow, pos::Int64)
    n = Int64(0)
    shift = 0
    while true
        b = byte_at(w, pos)
        pos += 1
        shift >= 63 && _rle_corrupt()
        n |= Int64(b & 0x7f) << shift
        b & 0x80 == 0 && break
        shift += 7
    end
    n <= w.size - pos || _rle_corrupt()
    return pos:pos+n-1
end

function _rle_string(w::DataWindow, r::UnitRange{Int64})
    isempty(r) && return ""
    o = locate!(w, first(r), length(r))
    return String(w.buf[o+1:o+length(r)])
end

# Visit the record that starts at the element `elem` and the byte offset `pos`.
function _rle_load!(c::RLECursor{T}, elem::Int64, pos::Int64) where {T}
    w = c.data
    c.len = 0                                  # no record if there is an error
    (elem < c.total && pos < w.size) || _rle_corrupt()
    b = byte_at(w, pos)
    pos += 1
    if b & 0x01 == 0
        kind = RLE_LITERAL
        len = Int64(b >> 1) + 1
    else
        kind = T === String ? RLE_REPEAT : b & 0x03
        shift = _rle_head_bits(T)
        v = UInt64((b & 0x7f) >> (7 - shift))
        while b & 0x80 != 0
            shift >= 63 && _rle_corrupt()
            b = byte_at(w, pos)
            pos += 1
            part = UInt64(b & 0x7f)
            shift > 56 && part >> (63 - shift) != 0 && _rle_corrupt()
            v |= part << shift
            shift += 7
        end
        v < typemax(Int64) || _rle_corrupt()
        len = Int64(v) + 1
    end
    len <= c.total - elem || _rle_corrupt()
    if kind != RLE_LITERAL
        c.value, pos = _rle_value(T, w, pos)
        kind == RLE_STEP && ((c.step, pos) = _rle_value(T, w, pos))
    elseif T === String
        empty!(c.strs)
        for _ in 1:len
            r = _rle_string_at(w, pos)
            push!(c.strs, r)
            pos = last(r) + 1
        end
    else
        c.pos = pos
        pos += len * sizeof(T)
    end
    pos <= w.size || _rle_corrupt()
    c.first, c.len, c.kind, c.next = elem, len, kind, pos
    return nothing
end

# Visit the record that holds the element `e` (from 0).
function _rle_seek!(c::RLECursor{T}, e::Int64) where {T}
    after = c.first + c.len
    if c.len == 0 || e < c.first
        k = searchsortedlast(c.ck_elem, e)
        k == 0 ? _rle_load!(c, Int64(0), Int64(0)) : _rle_load!(c, c.ck_elem[k], c.ck_pos[k])
    elseif e - after >= _rle_stride(T)         # a checkpoint may be closer
        k = searchsortedlast(c.ck_elem, e)
        k > 0 && c.ck_elem[k] > c.first && _rle_load!(c, c.ck_elem[k], c.ck_pos[k])
    end
    while e >= c.first + c.len
        _rle_load!(c, c.first + c.len, c.next)
    end
    return nothing
end

# Store `m` values of the current record, from its value `off` (from 0), to
# out[i+1:i+m].
function _rle_copy!(out::Vector{T}, i::Int, c::RLECursor{T}, off::Int64, m::Int) where {T}
    if c.kind == RLE_REPEAT
        fill!(view(out, i+1:i+m), c.value)
    elseif T === String
        for j in 1:m
            out[i+j] = _rle_string(c.data, c.strs[off+j])
        end
    elseif c.kind == RLE_STEP
        v, d = c.value, c.step
        @inbounds for j in 1:m
            out[i+j] = rle_step(v, d, off + j - 1)
        end
    else
        o = locate!(c.data, c.pos + off * sizeof(T), m * sizeof(T))
        src = reinterpret(T, view(c.data.buf, o+1:o+m*sizeof(T)))
        @inbounds for j in 1:m
            out[i+j] = ltoh(src[j])
        end
    end
    return nothing
end

"""
    rle_read!(out, cursor, e0) -> out

Fill the vector `out` with the elements from the 0-based element `e0`.
"""
function rle_read!(out::Vector{T}, c::RLECursor{T}, e0::Integer) where {T}
    i = 0
    while i < length(out)
        e = Int64(e0) + i
        _rle_seek!(c, e)
        off = e - c.first
        m = Int(min(c.len - off, length(out) - i))
        _rle_copy!(out, i, c, off, m)
        i += m
    end
    return out
end

decode(::GDSRLEArray{T}, raw::Vector{UInt8}, total::Int) where {T} =
    rle_read!(Vector{T}(undef, total), RLECursor{T}(DataWindow(raw), total), 0)

function span_reader(n::GDSRLEArray{T}) where {T}
    index = n.index_id == 0 ? UInt8[] : stream_bytes(n.blocks, n.index_id)
    window = DataWindow(raw_reader(n), raw_size(n); chunk = 1 << 16)
    c = RLECursor{T}(window, prod(n.dim), index)
    return (e0, m) -> rle_read!(Vector{T}(undef, m), c, e0)
end

# ---------------------------------------------------------------------------
# Encoding
# ---------------------------------------------------------------------------

# The values given to the encoder are held back until their record is settled: those
# waiting for a literal record, and the current run. `steps` are the steps that all
# values of the run agree with, as rounding leaves several possible.
mutable struct RLEWriter{T}
    io::IOBuffer
    index::IOBuffer
    count::Int64                     # elements written to `io`
    lit::Vector{T}
    value::T                         # first value of the run
    steps::Vector{T}
    len::Int64                       # length of the run
    kind::UInt8                      # RLE_REPEAT or RLE_STEP, if len >= 2
end
RLEWriter{T}() where {T} = RLEWriter{T}(IOBuffer(), IOBuffer(), 0, T[],
    T === String ? "" : zero(T), T[], 0, RLE_REPEAT)

function encode!(::GDSRLEArray{T}, A::AbstractArray) where {T}
    w = RLEWriter{T}()
    for v in A
        rle_push!(w, convert(T, v))
    end
    _rle_flush!(w)
    return take!(w.io), take!(w.index)
end

# Values are compared by `===`, for which NaN is equal to itself and -0.0 is not 0.0.
@inline function rle_push!(w::RLEWriter{T}, x::T) where {T}
    if w.len >= 2 && (w.kind == RLE_REPEAT ? x === w.value :
                      T <: Integer && x === rle_step(w.value, w.steps[1], w.len))
        w.len += 1                             # the usual case of a long run
        return nothing
    end
    return _rle_push!(w, x)
end

function _rle_push!(w::RLEWriter{T}, x::T) where {T}
    if w.len == 0
        _rle_start!(w, x)
        return nothing
    elseif w.len == 1
        if x === w.value
            w.kind = RLE_REPEAT
            w.len = 2
        elseif _rle_steps!(w.steps, w.value, x)
            w.kind = RLE_STEP
            w.len = 2
        else
            _rle_literal!(w, w.value)
            _rle_start!(w, x)
        end
        return nothing
    elseif w.kind == RLE_REPEAT
        x === w.value && (w.len += 1; return nothing)
    elseif any(d -> x === rle_step(w.value, d, w.len), w.steps)
        filter!(d -> x === rle_step(w.value, d, w.len), w.steps)
        w.len += 1
        return nothing
    end
    # `x` ends the run
    if _rle_worth(w)
        _rle_write_literals!(w)
        _rle_write_run!(w)
        _rle_start!(w, x)
    else
        # Too short for a record: its first value becomes a literal, and the others
        # are added again, as they may begin a run with `x`.
        v, len = w.value, w.len
        d = w.kind == RLE_STEP ? w.steps[1] : v
        repeated = w.kind == RLE_REPEAT
        _rle_literal!(w, v)
        w.len = 0
        for j in 1:len-1
            _rle_push!(w, repeated ? v : rle_step(v, d, j))
        end
        _rle_push!(w, x)
    end
    return nothing
end

_rle_start!(w::RLEWriter{T}, x::T) where {T} = (w.value = x; w.len = 1)

# The value `j` (from 0) of the current run
_rle_run_value(w::RLEWriter, j::Int64) =
    w.len >= 2 && w.kind == RLE_STEP ? rle_step(w.value, w.steps[1], j) : w.value

# Bytes of a variable-length integer, of a value, and of the header of a run
_varint_size(v::Integer) = v < 0x80 ? 1 : 1 + _varint_size(v >> 7)
_rle_sizeof(v) = sizeof(v)
_rle_sizeof(s::String) = _varint_size(sizeof(s)) + sizeof(s)
function _rle_header_size(::Type{T}, len::Int64) where {T}
    v = (len - 1) >> _rle_head_bits(T)
    return v == 0 ? 1 : 1 + _varint_size(v)
end

# Whether the current run takes fewer bytes as a record of its own than as literals
function _rle_worth(w::RLEWriter{T}) where {T}
    w.len < 2 && return false
    w.len >= 64 && return true
    size = _rle_sizeof(w.value)
    run = _rle_header_size(T, w.len) + (w.kind == RLE_STEP ? 2 * size : size) + 1
    return run <= w.len * size
end

function _rle_literal!(w::RLEWriter{T}, v::T) where {T}
    push!(w.lit, v)
    length(w.lit) >= RLE_MAX_LITERAL && _rle_write_literals!(w)
    return nothing
end

_rle_write(io::IO, v) = write(io, htol(v))
_rle_write(io::IO, s::String) = (write_packed_u64(io, sizeof(s)); write(io, s))

# Before a record of `len` elements is written: store a checkpoint if it holds a
# multiple of the stride. None is needed for the first record.
function _rle_checkpoint!(w::RLEWriter{T}, len::Integer) where {T}
    stride = _rle_stride(T)
    if w.count > 0 && w.count + len > cld(w.count, stride) * stride
        write_i64(w.index, w.count)
        write_gdspos(w.index, position(w.io))
    end
    w.count += len
    return nothing
end

function _rle_write_literals!(w::RLEWriter)
    n = length(w.lit)
    n == 0 && return nothing
    _rle_checkpoint!(w, n)
    write_u8(w.io, (n - 1) << 1)
    foreach(v -> _rle_write(w.io, v), w.lit)
    empty!(w.lit)
    return nothing
end

function _rle_write_run!(w::RLEWriter{T}) where {T}
    _rle_checkpoint!(w, w.len)
    nbit = _rle_head_bits(T)
    v = w.len - 1
    b = (UInt8(v & ((1 << nbit) - 1)) << (7 - nbit)) | w.kind
    v >>= nbit
    while v > 0
        write_u8(w.io, b | 0x80)
        b = UInt8(v & 0x7f)
        v >>= 7
    end
    write_u8(w.io, b)
    _rle_write(w.io, w.value)
    w.kind == RLE_STEP && _rle_write(w.io, w.steps[1])
    w.len = 0
    return nothing
end

# Write all values held back.
function _rle_flush!(w::RLEWriter)
    if _rle_worth(w)
        _rle_write_literals!(w)
        _rle_write_run!(w)
    else
        for j in 0:w.len-1
            _rle_literal!(w, _rle_run_value(w, j))
        end
        w.len = 0
    end
    _rle_write_literals!(w)
    return nothing
end

# Set `steps` to the steps that make x0, x1 the first two values of a step record, and
# return whether there are any.
_rle_steps!(::Vector{String}, ::String, ::String) = false

function _rle_steps!(steps::Vector{T}, x0::T, x1::T) where {T<:Integer}
    empty!(steps)
    push!(steps, x1 - x0)
    return true
end

# The difference x1 - x0 is not always the step that made a sequence, e.g. 1.1 - 1 is
# 0.10000000000000009. A step with few decimal digits is usually found by rounding the
# difference, so some roundings are tried as well.
_rle_digits(::Type{Float64}) = (15, 12, 10, 8, 6)
_rle_digits(::Type{Float32}) = (7, 6, 5, 4, 3)

function _rle_steps!(steps::Vector{T}, x0::T, x1::T) where {T<:AbstractFloat}
    empty!(steps)
    (isfinite(x0) && isfinite(x1)) || return false
    d = Float64(x1) - Float64(x0)
    _rle_add_step!(steps, T(d), x0, x1)
    for k in _rle_digits(T)
        _rle_add_step!(steps, T(_rle_signif(d, k)), x0, x1)
    end
    return !isempty(steps)
end

function _rle_add_step!(steps::Vector{T}, d::T, x0::T, x1::T) where {T}
    isfinite(d) && d != 0 && !(d in steps) &&
        rle_step(x0, d, Int64(0)) === x0 && rle_step(x0, d, Int64(1)) === x1 && push!(steps, d)
    return nothing
end

const POW10 = ntuple(i -> parse(Float64, "1e$(i-1)"), 23)      # 1e0 to 1e22, all exact

# `x` rounded to `k` significant decimal digits
function _rle_signif(x::Float64, k::Int)
    (x == 0 || !isfinite(x)) && return x
    p = k - 1 - floor(Int, log10(abs(x)))
    if 0 <= p <= 22
        m = POW10[p+1]
        return round(x * m, RoundNearestTiesAway) / m
    elseif -22 <= p < 0
        m = POW10[-p+1]
        return round(x / m, RoundNearestTiesAway) * m
    end
    return x
end
