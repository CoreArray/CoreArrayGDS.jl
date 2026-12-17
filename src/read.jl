# Reading array nodes: whole, a block (start/count) or a selection per dimension.
#
# CoreArray stores arrays column-major (the first dimension varies fastest).
# Partial reads fetch only the bytes they need wherever the storage type and the
# compression allow it, which also makes them cheap over the network.

"""Throw unless the data of `n` can be read."""
check_readable(n::AbstractGDSObj) =
    throw(GDSObjError("Node '$(full_name(n))' has no array data to read"))
function check_readable(n::AbstractGDSArray)
    n.writer === nothing || throw(GDSObjError("Node '$(full_name(n))' is in " *
        "append/write mode; call readmode_gdsn first"))
    return nothing
end

# ---------------------------------------------------------------------------
# Public API
# ---------------------------------------------------------------------------

"""
    read_gdsn(obj, start=Int[], count=Int[]) -> Array

Read the data array of a node (decompressing if needed). Optional `start` and
`count` (1-based, one value per dimension; a `count` of -1 means "to the end")
select a block.
"""
function read_gdsn(obj::AbstractGDSObj, start::Vector{<:Integer}=Int[],
                   count::Vector{<:Integer}=Int[], cvt::AbstractString="")
    check_readable(obj)
    (obj.data_id == 0 || isempty(obj.dim)) && return read_type(obj)[]
    isempty(start) && isempty(count) && return read_all(obj)
    return read_block(obj, block_ranges(obj.dim, start, count))
end

"""
    readex_gdsn(obj, sel) -> Array

Read a per-dimension *selection* of a node — the equivalent of R's
`readex.gdsn`. `sel` gives one selector per dimension; each selector is a
`Bool` mask (length = that dimension), a vector of 1-based indices, or
`nothing`/`Colon()` for "all". The result is `A[sel...]` (a Cartesian
selection), reading only the selected parts of the array where possible.

For a 1-D node, `sel` may be a bare mask/index vector.

```julia
readex_gdsn(m, ([true,false,true], [false,true,true,false]))  # rows 1,3 × cols 2,3
readex_gdsn(v, v_mask)                                        # 1-D Bool selection
```
"""
function readex_gdsn(obj::AbstractGDSObj, sel)
    check_readable(obj)
    isempty(obj.dim) && return read_gdsn(obj)
    idx = normalize_sel(sel, obj.dim)
    any(isempty, idx) && return Array{read_type(obj)}(undef, length.(idx)...)
    all(_is_range, idx) && return read_block(obj, [first(i):last(i) for i in idx])
    _can_range_read(obj) && return read_selected(obj, idx, span_reader(obj))
    # otherwise read the bounding box and select within it
    box = UnitRange{Int}[minimum(i):maximum(i) for i in idx]
    return read_block(obj, box)[(i .- (first(b) - 1) for (i, b) in zip(idx, box))...]
end

# ---------------------------------------------------------------------------
# Selections
# ---------------------------------------------------------------------------

"""Check `start`/`count` and turn them into one range per dimension."""
function block_ranges(dim::Vector{Int}, start, count)
    length(start) == length(count) == length(dim) ||
        throw(GDSArrayError("start/count must have length $(length(dim))"))
    return map(eachindex(dim)) do i
        s = Int(start[i])
        c = count[i] < 0 ? dim[i] - s + 1 : Int(count[i])
        (s >= 1 && c >= 0 && s + c - 1 <= dim[i]) ||
            throw(GDSArrayError("start/count out of range on dim $i"))
        s:s+c-1
    end
end

"""One vector of 1-based indices per dimension from the argument of `readex_gdsn`."""
function normalize_sel(sel, dim::Vector{Int})
    bare = length(dim) == 1 && sel isa AbstractVector && !(eltype(sel) <: AbstractVector)
    sels = bare ? (sel,) : sel
    length(sels) == length(dim) || throw(GDSArrayError(
        "readex_gdsn: `sel` must have one selector per dimension ($(length(dim)))"))
    return Vector{Int}[_sel_indices(s, d) for (s, d) in zip(sels, dim)]
end

# Whether the indices are a range without gaps
_is_range(i::Vector{Int}) = all(k -> i[k] == i[1] + k - 1, eachindex(i))

_sel_indices(::Union{Nothing,Colon}, d::Int) = collect(1:d)
function _sel_indices(s::AbstractVector{Bool}, d::Int)
    length(s) == d || throw(GDSArrayError(
        "readex_gdsn: Bool selector length $(length(s)) ≠ dimension $d"))
    return findall(s)
end
function _sel_indices(s::AbstractVector{<:Integer}, d::Int)
    all(i -> 1 <= i <= d, s) ||
        throw(GDSArrayError("readex_gdsn: an index is out of the range 1:$d"))
    return collect(Int, s)
end

# ---------------------------------------------------------------------------
# Reading
# ---------------------------------------------------------------------------

function read_all(n::AbstractGDSArray)
    raw = decompress(n.pipe, stream_bytes(n.blocks, n.data_id))
    flat = decode(n, raw, prod(n.dim))
    return length(n.dim) == 1 ? flat : reshape(flat, n.dim...)
end

"""Read the block given by one range per dimension."""
function read_block(n::AbstractGDSArray, rng::Vector{UnitRange{Int}})
    any(isempty, rng) && return Array{read_type(n)}(undef, length.(rng)...)
    total = prod(length, rng)
    # compressed as a whole, or all data are needed and decoding them at once is faster
    if !_can_seek(n) || (total == prod(n.dim) && !_can_range_read(n))
        return read_all(n)[rng...]
    end
    stride = cumprod([1; n.dim[1:end-1]])
    lo = sum((first.(rng) .- 1) .* stride)
    hi = sum((last.(rng) .- 1) .* stride)
    if hi - lo + 1 == total                     # contiguous on disk: a single span
        flat = _can_range_read(n) ? span_reader(n)(lo, total) : read_range(n, lo, total)
        return length(rng) == 1 ? flat : reshape(flat, length.(rng)...)
    elseif _can_range_read(n)
        # e.g. a few rows of a wide matrix: skip the data between the columns
        return read_selected(n, collect.(rng), span_reader(n))
    end
    # only from front to back: read whole slices of the last dimension
    slices = read_range(n, (first(rng[end]) - 1) * stride[end], length(rng[end]) * stride[end])
    return reshape(slices, n.dim[1:end-1]..., :)[rng[1:end-1]..., :]
end

# Whether the data can be read in part: not compressed, or compressed in blocks
_can_seek(n::AbstractGDSArray) = n.pipe isa Union{Nothing,PIPE_RA}

# Whether any range of elements can be read by itself: elements of fixed width or
# run-length encoded. The other types are read from a position before the range.
_can_range_read(n::AbstractGDSArray) = n isa Union{ANY_FIXED,GDSRLEArray} && _can_seek(n)

"""Number of bytes of the data of a node, before compression."""
raw_size(n::AbstractGDSArray) =
    n.pipe === nothing ? stream_size(n.blocks, n.data_id) :
    n.pipe isa PIPE_RA ? last(ra_reader(n.blocks, n.data_id, typeof(n.pipe)).rawstart) :
    n.pipe.raw_size

"""
A function `(off, len) -> bytes` that reads the decompressed data of a node; for
`_ra` compression, the blocks used last are kept in the cache of the file.
"""
function raw_reader(n::AbstractGDSArray)
    n.pipe === nothing &&
        return (off, len) -> stream_bytes_range(n.blocks, n.data_id, off, len)
    r = ra_reader(n.blocks, n.data_id, typeof(n.pipe))
    return (off, len) -> ra_read_range!(r, Int64(off), Int64(len))
end

"""
A function `(e0, m) -> Vector` that decodes `m` consecutive elements of a node from
the 0-based element `e0`, reading only the bytes it needs. Bit-packed elements need
not begin on a byte boundary.
"""
function span_reader(n::ANY_FIXED)
    raw = raw_reader(n)
    nbit = bits_of(n)
    return function (e0, m)
        bit_lo = Int64(e0) * nbit
        byte_lo = bit_lo >> 3
        byte_hi = (bit_lo + Int64(m) * nbit + 7) >> 3       # exclusive
        return decode_span(n, raw(byte_lo, byte_hi - byte_lo), Int(m),
                           Int(bit_lo - (byte_lo << 3)))
    end
end

# A separate read takes about as long as decoding this many elements: what is
# between two selected parts is read as well if it is not more.
const READ_GAP = 1024
# Parts are read together up to this many elements, to limit the memory
const READ_SPAN = 1 << 18

# Read a Cartesian selection. Selected elements that are close to each other are read
# at once, but large parts that are not selected are never read (gdsfmt: IterRDataEx).
function read_selected(n::AbstractGDSArray, idx::Vector{Vector{Int}}, span)
    stride = cumprod([1; n.dim[1:end-1]])
    # the selection in the first k dimensions is read at once, from `len` elements
    k, len = 0, 1
    while k < length(idx) - 1
        lo, hi = extrema(idx[k+1])
        next = len + (hi - lo) * stride[k+1]
        next <= length(idx[k+1]) * (len + READ_GAP) || break
        k, len = k + 1, next
    end
    pos = _offsets(idx[1:k], stride[1:k])
    lo = minimum(pos)
    inner = _offsets(idx[k+1:end-1], stride[k+1:end-1]) .+ lo
    out = Array{read_type(n)}(undef, length.(idx)...)
    _read_selected!(vec(out), span, pos .- (lo - 1), len, inner, idx[end], stride[end])
    return out
end

# Offsets (from 0) of the selected elements, the first dimension varying fastest
function _offsets(idx::Vector{Vector{Int}}, stride::Vector{Int})
    out = [0]
    for (sel, s) in zip(idx, stride)
        out = [o + (i - 1) * s for i in sel for o in out]
    end
    return out
end

# Read a part for each of `inner` and `outer`, which starts at the element
# `inner[.] + (outer[.] - 1) * step`: it has `len` elements, and those at the positions
# `pos` in it are wanted.
function _read_selected!(out::Vector{T}, span, pos::Vector{Int}, len::Int,
                         inner::Vector{Int}, outer::Vector{Int}, step::Int) where {T}
    function part(number)
        n_outer, n_inner = divrem(number - 1, length(inner))
        return inner[n_inner+1] + (outer[n_outer+1] - 1) * step
    end
    total = length(inner) * length(outer)
    i = 1
    while i <= total
        lo = hi = part(i)                       # the first and last start, in any order
        j = i                                   # the parts i to j are read at once
        while j < total
            next = part(j + 1)
            lo - len - READ_GAP <= next <= hi + len + READ_GAP || break
            max(hi, next) - min(lo, next) + len <= READ_SPAN || break
            lo, hi = min(lo, next), max(hi, next)
            j += 1
        end
        data = span(lo, hi - lo + len)::Vector{T}
        for l in i:j
            off, o = part(l) - lo, (l - 1) * length(pos)
            for p in eachindex(pos)
                out[o+p] = data[off+pos[p]]
            end
        end
        i = j + 1
    end
    return out
end

# ---------------------------------------------------------------------------
# Variable-length types: decode from the nearest known position before the range
# ---------------------------------------------------------------------------

"""Read `m` elements of a node from the 0-based element `e0`."""
read_range(n::ANY_VLINT, e0::Int, m::Int) =
    decode_vlint_range(raw_reader(n), checkpoints(n), raw_size(n), e0, m, n isa GDSVLInt)
read_range(n::GDSSpArray{T}, e0::Int, m::Int) where {T} =
    decode_sparse_range(DataWindow(raw_reader(n), raw_size(n)), checkpoints(n), e0, m, T)

function read_range(n::ANY_VLSTR, e0::Int, m::Int)
    raw = raw_reader(n)
    w = DataWindow(raw, raw_size(n))
    lo = string_offset!(n, w, e0)
    hi = string_offset!(n, w, e0 + m)
    return decode(n, raw(lo, hi - lo), m)
end

# The checkpoints stored in the file, empty if there are none
checkpoints(n::AbstractGDSArray) =
    n.index_id == 0 ? UInt8[] : stream_bytes(n.blocks, n.index_id)

# Strings have no checkpoints in the file. The offset of every `STR_STRIDE`-th one
# is kept in the node once a read has passed it.
const STR_STRIDE = 256

"""Byte offset of the string `e` (from 0) in the data of the node."""
function string_offset!(n::ANY_VLSTR, w, e::Int)
    n.index === nothing && (n.index = StreamIndex(Int64[0]))
    known = n.index.pos
    k = min(e ÷ STR_STRIDE, length(known) - 1)
    pos = known[k+1]
    for i in k*STR_STRIDE+1:e
        pos = skip_string(n, w, pos)
        i == length(known) * STR_STRIDE && push!(known, pos)
    end
    return pos
end

# A sliding window on the data of a node, to scan them in bounded memory
mutable struct DataWindow
    read::Function                     # (off, len) -> bytes
    size::Int64
    chunk::Int64                       # bytes read at a time
    start::Int64                       # offset of buf[1] in the data
    buf::Vector{UInt8}
end
DataWindow(read, size::Integer; chunk::Integer = 1 << 16) = DataWindow(read, size, chunk, 0, UInt8[])
DataWindow(raw::Vector{UInt8}) = DataWindow(identity, length(raw), 0, 0, raw)    # all data

# Make sure that the `len` bytes from the offset `pos` are in the buffer, and return
# the number of bytes before them in it.
@inline function locate!(w::DataWindow, pos::Integer, len::Integer)
    i = pos - w.start
    return 0 <= i && len <= length(w.buf) - i ? Int(i) : _move_window!(w, Int64(pos), Int64(len))
end
@noinline function _move_window!(w::DataWindow, pos::Int64, len::Int64)
    0 <= pos && len <= w.size - pos || throw(GDSArrayError("Unexpected end of the data"))
    w.buf = w.read(pos, min(max(len, w.chunk), w.size - pos))
    w.start = pos
    return 0
end

@inline function byte_at(w::DataWindow, pos::Int64)
    i = locate!(w, pos, 1)                                  # may replace the buffer
    return w.buf[i+1]
end

# Offset of the string after the one at `pos`
function skip_string(::GDSString{U}, w::DataWindow, pos::Int64) where {U}
    len = Int64(0)
    shift = 0
    while true                                              # packed number of code units
        b = byte_at(w, pos)
        pos += 1
        len |= Int64(b & 0x7f) << shift
        b & 0x80 == 0 && break
        shift += 7
        shift < 56 || throw(GDSArrayError("Invalid string length"))
    end
    return pos + len * sizeof(U)
end
function skip_string(::GDSCString{U}, w::DataWindow, pos::Int64) where {U}
    while !all(k -> byte_at(w, pos + k) == 0x00, 0:sizeof(U)-1)
        pos += sizeof(U)
    end
    return pos + sizeof(U)
end
