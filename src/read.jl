# Reading array nodes: whole, a block (start/count) or a selection per dimension.
#
# CoreArray stores arrays column-major (the first dimension varies fastest).
# Partial reads fetch only the bytes they need wherever the storage type and the
# compression allow it, which also makes them cheap over the network.

"""Throw unless the data of `n` can be read."""
check_readable(n::AbstractGDSObj) =
    throw(GDSObjError("Node '$(full_name(n))' has no array data to read"))
check_readable(n::GDSUnknown) =
    throw(GDSObjError("Node '$(full_name(n))' cannot be read: $(_problem(n))"))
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
    flat = _decode_all(n, raw, prod(n.dim))
    return length(n.dim) == 1 ? flat : reshape(flat, n.dim...)
end

_decode_all(n::AbstractGDSArray, raw::Vector{UInt8}, total::Int) = decode(n, raw, total)
function _decode_all(n::Union{ANY_VLINT,ANY_VLSTR}, raw::Vector{UInt8}, total::Int)
    _check_count(raw, total)
    out, stop = try
        decode_to(n, raw, total)
    catch e
        e isa InterruptException && rethrow()
        Vector{read_type(n)}(undef, total), -1
    end
    # If the elements do not end at the end of the data, some may be damaged and those after
    # them wrong: read again and compare the positions with the checkpoints.
    stop == length(raw) || _read_range!(out, n, stream_index(n, DataWindow(raw)), 0)
    return out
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
`_ra` compression, the block decompressed last is kept for the next read.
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
# Variable-length types: decode from a known position before the range
# ---------------------------------------------------------------------------

"""The known positions in the data of a node, at first just those stored in the file."""
function stream_index!(n::AbstractGDSArray)
    if n.index === nothing
        n.index = stream_index(n, DataWindow(raw_reader(n), raw_size(n)))
    end
    return n.index::StreamIndex
end
function stream_index(n::AbstractGDSArray, w::DataWindow)
    bytes = has_stream(n.blocks, n.index_id) ? stream_bytes(n.blocks, n.index_id) : UInt8[]
    return StreamIndex(w, load_index(n, bytes, w.size)...)
end

"""Forget the positions and the data kept for reading a node and the nodes in it."""
function drop_index!(n::AbstractGDSObj)
    foreach(drop_index!, children(n))
    n isa AbstractGDSObjPipe && drop_reader!(n.blocks, n.data_id)
    n isa AbstractGDSArray && (n.index = nothing)
    return nothing
end

"""The last known position that is not after the element `e`: `(element, byte)`."""
function position_before(x::StreamIndex, e::Integer)
    k = searchsortedlast(x.elem, e)
    return x.elem[k] < x.last_elem <= e ? (x.last_elem, x.last_pos) : (x.elem[k], x.pos[k])
end

"""Read `m` elements of a node from the 0-based element `e0`."""
function read_range(n::Union{ANY_VLINT,ANY_VLSTR,GDSSpArray}, e0::Int, m::Int)
    x = stream_index!(n)
    out = Vector{read_type(n)}(undef, m)
    forget_if_error(n) do
        x.last_elem, x.last_pos = _read_range!(out, n, x, Int64(e0))
    end
    return out
end

# If reading fails, the data are damaged. The elements before the error may be so as well,
# and then the positions found there are wrong: only those in the file are used again, so
# that the elements which are not damaged can still be read.
function forget_if_error(f, n::AbstractGDSArray)
    try
        return f()
    catch
        n.index = nothing
        rethrow()
    end
end

# When the element `e` of variable length is reached at the byte `pos`, compare it with the
# checkpoint in the file. If they differ, one of them is damaged. The elements are fine if
# the rest of them ends at the end of the data, and then the checkpoints are not used.
function check_position!(n::Union{ANY_VLINT,ANY_VLSTR}, x::StreamIndex, e::Int64, pos::Int64)
    k = searchsortedlast(x.elem, e)
    (x.elem[k] != e || x.pos[k] == pos) && return nothing
    stop = pos
    good = try
        for _ in e+1:prod(n.dim)
            stop = skip_element(n, x.window, stop)
        end
        stop == x.window.size
    catch err
        err isa InterruptException && rethrow()
        false
    end
    good || throw(GDSArrayError(
        "Damaged $(n isa ANY_VLINT ? "integers" : "strings") found before element $(e + 1)"))
    resize!(x.elem, 1)
    resize!(x.pos, 1)
    return nothing
end

skip_element(::ANY_VLINT, w::DataWindow, pos::Int64) = vlint_at(w, pos)[2]
skip_element(n::ANY_VLSTR, w::DataWindow, pos::Int64) = find_string(n, w, pos)[3]

# Each method returns the element and the byte where the next read can go on.
function _read_range!(out::Vector{T}, n::ANY_VLINT, x::StreamIndex, e0::Integer) where {T}
    w = x.window
    e, pos = position_before(x, e0)
    stop = e0 + length(out)
    while e < stop
        next = min(stop, (e ÷ INDEX_STRIDE + 1) * INDEX_STRIDE)     # up to a checkpoint
        for _ in e+1:min(e0, next)
            _, pos = vlint_at(w, pos)
        end
        for i in max(e, e0)-e0+1:next-e0
            v, pos = vlint_at(w, pos)
            # signed integers are zig-zag encoded
            out[i] = T === UInt64 ? v : reinterpret(Int64, (v >> 1) ⊻ -(v & 1))
        end
        e = next
        e % INDEX_STRIDE == 0 && check_position!(n, x, e, pos)
    end
    return e, pos
end

# The variable-length integer at `pos`, and the offset after it
@inline function vlint_at(w::DataWindow, pos::Int64)
    v = UInt64(0)
    shift = 0
    while true
        b = byte_at(w, pos)
        pos += 1
        v |= UInt64(b & 0x7f) << shift
        b & 0x80 == 0 && return v, pos
        shift += 7
        shift >= 63 && return v | 0x8000000000000000, pos   # the 9th byte is the last
    end
end

# The positions of strings passed by a read are kept as well, one for this many
# strings, as files of older versions have none.
const STR_STRIDE = 256

function _read_range!(out::Vector{String}, n::ANY_VLSTR, x::StreamIndex, e0::Integer)
    w = x.window
    e, pos = position_before(x, e0)
    stop = e0 + length(out)
    while e < stop
        start, len, pos = find_string(n, w, pos)
        e >= e0 && (out[e-e0+1] = string_at(n, w, start, len))
        e += 1
        e % INDEX_STRIDE == 0 && check_position!(n, x, e, pos)
        if e % STR_STRIDE == 0 && e > last(x.elem)
            push!(x.elem, e)
            push!(x.pos, pos)
        end
    end
    return e, pos
end

# The offset and the size in bytes of the string at `pos`, and the offset after it
function find_string(::GDSString{U}, w::DataWindow, pos::Int64) where {U}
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
    len *= sizeof(U)
    return pos, len, pos + len
end
function find_string(::GDSCString{U}, w::DataWindow, pos::Int64) where {U}
    len = Int64(0)
    while true
        o = locate!(w, pos, len + sizeof(U))                # all of the string
        all(k -> w.buf[o+len+k] == 0x00, 1:sizeof(U)) && return pos, len, pos + len + sizeof(U)
        len += sizeof(U)
    end
end

string_at(::Union{GDSString{UInt8},GDSCString{UInt8}}, w::DataWindow, pos::Int64, len::Int64) =
    utf8_at(w, pos, len)
function string_at(::Union{GDSString{U},GDSCString{U}}, w::DataWindow, pos::Int64, len::Int64) where {U}
    o = locate!(w, pos, len)
    return _units_to_string(U[ltoh(u) for u in reinterpret(U, view(w.buf, o+1:o+len))])
end

# Records: a number of zeros, or 0 and a value other than zero
function _read_range!(out::Vector{T}, ::GDSSpArray, x::StreamIndex, e0::Integer) where {T}
    w = x.window
    fill!(out, zero(T))
    e, pos = position_before(x, e0)
    record = (e, pos)
    stop = e0 + length(out)
    while e < stop
        record = (e, pos)
        w.mark = pos
        nzero = int_at(w, pos, 2)
        pos += 2
        if nzero == 0
            if e >= e0
                o = locate!(w, pos, sizeof(T))
                out[e-e0+1] = ltoh(only(reinterpret(T, view(w.buf, o+1:o+sizeof(T)))))
            end
            pos += sizeof(T)
            e += 1
        elseif nzero == 0xFFFF                              # the number is in the next 6 bytes
            e += int_at(w, pos, GDS_POS_SIZE)
            pos += GDS_POS_SIZE
        else
            e += nzero
        end
    end
    return e > stop ? record : (e, pos)                     # some zeros of it are left
end
