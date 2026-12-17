# GDS physical block container: reading, and an incremental block allocator.
#
# A .gds file begins with an 18-byte header, followed by a sequence of physical
# blocks. Each block is prefixed by [size:6][next:6] (little-endian 6-byte
# values). A logical "stream" (identified by a 4-byte block ID) is a linked list
# of physical blocks chained via the `next` pointer; the first (head) block also
# carries [blockID:4][logicalSize:6] right after the 12-byte prefix.
#
# Everything here works through seeks — no data are loaded into RAM — so it
# scales to files far larger than memory (>100 GB). New blocks reuse freed space
# (best-fit) or are appended at EOF; streams grow by extending the EOF block in
# place or chaining a new block.
#
# Reference: gdsfmt/src/CoreArray/dStream.cpp (CdBlockCollection::LoadStream,
# CdBlockStream::TBlockInfo, _NeedBlock, _IncStreamSize, DeleteBlockStream) and
# dFile.cpp (CdGDSFile::LoadStream).

const GDS_FILE_PREFIX = b"COREARRAYx0A"   # 12 bytes; dFile.cpp:40
const GDS_FILE_VERSION = UInt16(0x0100)   # COREARRAY_FILE_VERSION, also the class version
const GDS_POS_SIZE     = 6
const GDS_BLOCK_ID_SIZE = 4
const GDS_HEAD_SIZE    = GDS_BLOCK_ID_SIZE + GDS_POS_SIZE        # 10
const GDS_CODE_START   = length(GDS_FILE_PREFIX) + 2 + GDS_BLOCK_ID_SIZE  # 18

const POS_MASK      = Int64(0x7FFFFFFFFFFF)   # low 47 bits = size
const POS_HEAD_BIT  = Int64(0x800000000000)   # bit 47 = head flag

const PREFIX_HEAD    = 2 * GDS_POS_SIZE + GDS_HEAD_SIZE   # 22 bytes
const PREFIX_NONHEAD = 2 * GDS_POS_SIZE                   # 12 bytes

"""
One physical block (C++ `CdBlockStream::TBlockInfo`). `total_span` is the on-disk
size field (low 47 bits) = distance to the next block = data capacity + prefix.
"""
mutable struct BlockInfo
    abs_start::Int64     # file offset of the [size:6][next:6] header
    total_span::Int64
    head::Bool
    next_abs::Int64      # abs_start of the next chained block (0 = end)
end

_prefix(b::BlockInfo) = b.head ? PREFIX_HEAD : PREFIX_NONHEAD
_data_start(b::BlockInfo) = b.abs_start + _prefix(b)
_capacity(b::BlockInfo) = b.total_span - _prefix(b)

"""A logical stream: an ordered chain of blocks, the first is the head (C++ `CdBlockStream`)."""
mutable struct BlockStream
    id::UInt32
    logical_size::Int64
    blocks::Vector{BlockInfo}
end

_capacity(s::BlockStream) = sum(_capacity(b) for b in s.blocks; init=Int64(0))

# Bytes of decompressed data kept for a file
const CACHE_LIMIT = Int64(32) << 20

mutable struct CachedBlock
    bytes::Vector{UInt8}
    used::Int64                         # when it was used last, by the clock of the cache
end

"""
The decompressed blocks of the random-access streams of a file that were used
last, at most `limit` bytes, by stream id and block number.
"""
mutable struct BlockCache
    limit::Int64
    size::Int64
    clock::Int64
    blocks::Dict{Tuple{UInt32,Int},CachedBlock}
end
BlockCache(limit::Integer = CACHE_LIMIT) =
    BlockCache(limit, 0, 0, Dict{Tuple{UInt32,Int},CachedBlock}())

"""The block `k` of stream `id` from the cache, or from `decode(k)` if it is not there."""
function cached_block!(decode, c::BlockCache, id::UInt32, k::Int)
    b = get(c.blocks, (id, k), nothing)
    if b === nothing
        b = CachedBlock(decode(k), 0)
        c.blocks[(id, k)] = b
        c.size += length(b.bytes)
    end
    b.used = (c.clock += 1)
    while c.size > c.limit && length(c.blocks) > 1      # `b` is the last to go
        _drop_block!(c, argmin(key -> c.blocks[key].used, keys(c.blocks)))
    end
    return b.bytes
end

function _drop_block!(c::BlockCache, key)
    c.size -= length(c.blocks[key].bytes)
    delete!(c.blocks, key)
    return nothing
end

"""
The block streams of one GDS file, local or remote (C++ `CdBlockCollection`).

`deferred` tells when changed metadata is written: at once (`false`, editing an
existing file) or when the file is synchronized or closed (`true`, a new file).
`readers` has the reader of each random-access stream read so far, and `cache` the
blocks they decompressed; see `drop_reader!`.
"""
mutable struct BlockCollection
    io::IO
    path::String
    readonly::Bool
    version::UInt16
    entry_id::UInt32                    # id of the root folder's stream
    streamsize::Int64
    streams::Dict{UInt32,BlockStream}
    unused::Vector{BlockInfo}
    next_id::UInt32
    deferred::Bool
    readers::Dict{UInt32,Any}           # RA_Read by stream id, see pipe.jl
    cache::BlockCache
end

# --- open / create / close ---

# Paths of the currently open GDS files (for `showfile_gds`). Guarded by a lock
# because parallel apply (clusterapply_gdsn) opens/closes handles on threads.
const _OPEN_FILES = String[]
const _OPEN_FILES_LOCK = ReentrantLock()

function _register!(bc::BlockCollection)
    finalizer(close_blocks, bc)         # release the fd if the handle is dropped
    @lock _OPEN_FILES_LOCK push!(_OPEN_FILES, bc.path)
    return bc
end

"""Open the block container of an existing local file."""
function open_blocks(path::AbstractString; readonly::Bool=false)
    io = open(path, readonly ? "r" : "r+")
    try
        return load_blocks(io, path, Int64(filesize(path)); readonly)
    catch
        close(io)
        rethrow()
    end
end

"""Create a file that holds only the 18-byte header; an existing file is overwritten."""
function create_blocks(path::AbstractString)
    io = open(path, "w+")
    _write_file_header(io, GDS_FILE_VERSION, UInt32(1))
    return _register!(BlockCollection(io, String(path), false, GDS_FILE_VERSION,
        UInt32(1), Int64(GDS_CODE_START), Dict{UInt32,BlockStream}(), BlockInfo[],
        UInt32(2), true, Dict{UInt32,Any}(), BlockCache()))
end

function _write_file_header(io::IO, version::UInt16, entry_id::UInt32)
    write(io, GDS_FILE_PREFIX)
    write_u16(io, version)
    write_blockid(io, entry_id)
end

# Scan a block container over any seekable `IO` (local file or remote stream).
# Only the block headers are read.
function load_blocks(io::IO, path::AbstractString, sz::Int64; readonly::Bool=true)
    sz < GDS_CODE_START && throw(GDSFileError("'$path' is not a GDS file: too short"))
    seek(io, 0)
    read(io, length(GDS_FILE_PREFIX)) == GDS_FILE_PREFIX ||
        throw(GDSFileError("'$path' is not a GDS file: invalid magic prefix"))
    version = read_u16(io)
    entry_id = read_blockid(io)

    all = BlockInfo[]
    pos = Int64(GDS_CODE_START)
    while pos <= sz - 2 * GDS_POS_SIZE
        seek(io, pos)
        sizefield = read_gdspos(io)
        nextfield = read_gdspos(io)
        span = sizefield & POS_MASK
        head = (sizefield & POS_HEAD_BIT) != 0
        span < (head ? PREFIX_HEAD : PREFIX_NONHEAD) &&
            throw(StreamError("Invalid block size ($span) at position $pos"))
        push!(all, BlockInfo(pos, span, head, nextfield >= sz ? Int64(0) : nextfield))
        pos += span
    end

    by_abs = Dict{Int64,BlockInfo}(b.abs_start => b for b in all)
    streams = Dict{UInt32,BlockStream}()
    used = Set{Int64}()
    maxid = UInt32(0)
    for hb in all
        hb.head || continue
        seek(io, _data_start(hb) - GDS_HEAD_SIZE)
        id = read_blockid(io)
        logsize = read_gdspos(io)
        chain = BlockInfo[hb]; push!(used, hb.abs_start)
        cur = hb
        while cur.next_abs != 0
            nb = get(by_abs, cur.next_abs, nothing)
            nb === nothing && break
            push!(chain, nb); push!(used, nb.abs_start)
            cur = nb
        end
        streams[id] = BlockStream(id, logsize, chain)
        id > maxid && (maxid = id)
    end
    unused = BlockInfo[b for b in all if !(b.abs_start in used)]
    return _register!(BlockCollection(io, String(path), readonly, version, entry_id,
        sz, streams, unused, maxid + UInt32(1), false, Dict{UInt32,Any}(), BlockCache()))
end

function close_blocks(bc::BlockCollection)
    foreach(id -> drop_reader!(bc, id), collect(keys(bc.readers)))
    if isopen(bc.io)
        close(bc.io)
        @lock _OPEN_FILES_LOCK begin
            i = findfirst(==(bc.path), _OPEN_FILES)
            i !== nothing && deleteat!(_OPEN_FILES, i)
        end
    end
    return nothing
end

"""
Forget what is kept in memory of stream `id`. This is done whenever the stream is
written or deleted, so a later read never sees the old data.
"""
function drop_reader!(bc::BlockCollection, id::UInt32)
    haskey(bc.readers, id) || return nothing
    delete!(bc.readers, id)
    foreach(key -> _drop_block!(bc.cache, key), [k for k in keys(bc.cache.blocks) if k[1] == id])
    return nothing
end

# --- reading streams ---

has_stream(bc::BlockCollection, id::UInt32) = haskey(bc.streams, id)

function _stream(bc::BlockCollection, id::UInt32)
    s = get(bc.streams, id, nothing)
    s === nothing && throw(StreamError("No GDS stream with id 0x$(string(id, base=16))"))
    return s
end

"""Logical (decoded on-disk) byte size of stream `id`."""
stream_size(bc::BlockCollection, id::UInt32) = _stream(bc, id).logical_size

"""All bytes of stream `id`."""
stream_bytes(bc::BlockCollection, id::UInt32) =
    stream_bytes_range(bc, id, 0, stream_size(bc, id))

"""Read `len` bytes of stream `id` starting at logical offset `off` (0-based),
reading only the bytes needed (memory-bounded)."""
function stream_bytes_range(bc::BlockCollection, id::UInt32, off::Integer, len::Integer)
    out = Vector{UInt8}(undef, len)
    _each_segment(_stream(bc, id), Int64(off), Int64(len)) do pos, rng
        seek(bc.io, pos)
        read!(bc.io, view(out, rng))
    end
    return out
end

# Call `f(pos, rng)` for each physical piece of the logical range [off, off+len):
# `pos` is its file offset, `rng` the matching 1-based range within the request.
function _each_segment(f, s::BlockStream, off::Int64, len::Int64)
    skip_n = off
    done = Int64(0)
    for b in s.blocks
        done >= len && break
        cap = _capacity(b)
        if skip_n >= cap
            skip_n -= cap
            continue
        end
        take = min(cap - skip_n, len - done)
        f(_data_start(b) + skip_n, done+1:done+take)
        skip_n = Int64(0)
        done += take
    end
    done == len || throw(StreamError("Stream $(s.id): range past the end of its blocks"))
    return nothing
end

# --- block allocation ---

function _write_block_header!(bc::BlockCollection, b::BlockInfo)
    seek(bc.io, b.abs_start)
    write_gdspos(bc.io, b.total_span | (b.head ? POS_HEAD_BIT : 0))
    write_gdspos(bc.io, b.next_abs)
end

# Ensure the file is at least `n` bytes long.
function _ensure_size!(bc::BlockCollection, n::Int64)
    if n > bc.streamsize
        seek(bc.io, n - 1); write(bc.io, 0x00)
        bc.streamsize = n
    end
end

# Allocate a block with data capacity `cap` (best-fit reuse or append at EOF).
function _need_block!(bc::BlockCollection, cap::Int64, head::Bool)
    need_span = cap + (head ? PREFIX_HEAD : PREFIX_NONHEAD)
    best = 0
    for i in eachindex(bc.unused)
        b = bc.unused[i]
        if b.total_span >= need_span && (best == 0 || b.total_span < bc.unused[best].total_span)
            best = i
        end
    end
    if best == 0
        blk = BlockInfo(bc.streamsize, need_span, head, 0)
        _ensure_size!(bc, blk.abs_start + need_span)
    else
        blk = bc.unused[best]; deleteat!(bc.unused, best)
        blk.head = head; blk.next_abs = 0      # total_span (whole block) reused as-is
    end
    _write_block_header!(bc, blk)
    return blk
end

# Grow a stream's capacity to at least `newcap` (extend the EOF block or chain).
function _grow_stream!(bc::BlockCollection, s::BlockStream, newcap::Int64)
    while (extra = newcap - _capacity(s)) > 0
        last = s.blocks[end]
        if last.abs_start + last.total_span == bc.streamsize
            last.total_span += extra
            _ensure_size!(bc, last.abs_start + last.total_span)
        else
            nb = _need_block!(bc, extra, false)
            last.next_abs = nb.abs_start
            push!(s.blocks, nb)
        end
        _write_block_header!(bc, last)
    end
end

# --- writing streams ---

# Write `bytes` at logical offset `off` (the capacity must already exist).
function _stream_write_at!(bc::BlockCollection, s::BlockStream, off::Int64,
                           bytes::AbstractVector{UInt8})
    drop_reader!(bc, s.id)
    _each_segment(s, off, Int64(length(bytes))) do pos, rng
        seek(bc.io, pos)
        write(bc.io, view(bytes, rng))
    end
end

# Update the logical size, also in the head block ([id:4][logicalsize:6]).
function _set_logical_size!(bc::BlockCollection, s::BlockStream, n::Int64)
    s.logical_size = n
    seek(bc.io, _data_start(s.blocks[1]) - GDS_POS_SIZE)
    write_gdspos(bc.io, n)
end

"""Reserve the id of a new stream; `write_stream!` allocates its blocks."""
function reserve_id!(bc::BlockCollection)
    while haskey(bc.streams, bc.next_id); bc.next_id += UInt32(1); end
    id = bc.next_id
    bc.next_id += UInt32(1)
    return id
end

"""Replace the content of stream `id`, creating the stream if it does not exist."""
function write_stream!(bc::BlockCollection, id::UInt32, bytes::AbstractVector{UInt8})
    n = Int64(length(bytes))
    s = get(bc.streams, id, nothing)
    if s === nothing
        hb = _need_block!(bc, n, true)
        seek(bc.io, _data_start(hb) - GDS_HEAD_SIZE)
        write_blockid(bc.io, id)
        s = bc.streams[id] = BlockStream(id, 0, BlockInfo[hb])
    end
    _grow_stream!(bc, s, n)
    _stream_write_at!(bc, s, Int64(0), bytes)
    _set_logical_size!(bc, s, n)
    return nothing
end

"""Store `bytes` in a new stream and return its id."""
function new_stream!(bc::BlockCollection, bytes::AbstractVector{UInt8})
    id = reserve_id!(bc)
    write_stream!(bc, id, bytes)
    return id
end

"""Append `bytes` to the end of stream `id` (growing it); returns the new size."""
function append_stream!(bc::BlockCollection, id::UInt32, bytes::AbstractVector{UInt8})
    s = _stream(bc, id)
    old = s.logical_size
    newlen = Int64(old + length(bytes))
    _grow_stream!(bc, s, newlen)
    _stream_write_at!(bc, s, old, bytes)
    _set_logical_size!(bc, s, newlen)
    return newlen
end

"""Overwrite `bytes` at logical offset `off` of stream `id` (within its current size)."""
patch_stream!(bc::BlockCollection, id::UInt32, off::Integer, bytes::AbstractVector{UInt8}) =
    _stream_write_at!(bc, _stream(bc, id), Int64(off), bytes)

"""Free a stream: its blocks become unused (non-head, unchained). No error if missing."""
function delete_stream!(bc::BlockCollection, id::UInt32)
    s = get(bc.streams, id, nothing)
    s === nothing && return nothing
    drop_reader!(bc, id)
    for b in s.blocks
        b.head = false                  # the span is unchanged: the head's 10
        b.next_abs = 0                  # extra bytes join the free data region
        _write_block_header!(bc, b)
        push!(bc.unused, b)
    end
    delete!(bc.streams, id)
    return nothing
end

# --- streaming defragment ---

"""
Copy every stream of `bc` to `out`, each packed into one tight block. Data are
copied in 1 MiB chunks, so memory use does not depend on the file size. Stream
contents and ids are preserved verbatim.
"""
function write_packed(bc::BlockCollection, out::IO)
    _write_file_header(out, bc.version, bc.entry_id)
    chunk = Int64(1) << 20
    for (id, s) in bc.streams
        n = s.logical_size
        write_gdspos(out, (n + PREFIX_HEAD) | POS_HEAD_BIT)
        write_gdspos(out, 0)                     # next pointer (single block)
        write_blockid(out, id)
        write_gdspos(out, n)
        for off in Int64(0):chunk:n-1
            write(out, stream_bytes_range(bc, id, off, min(chunk, n - off)))
        end
    end
    return nothing
end
