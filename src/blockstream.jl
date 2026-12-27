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

"""
The block streams of one GDS file, local or remote (C++ `CdBlockCollection`).

`deferred` tells when changed metadata is written: at once (`false`, editing an
existing file) or when the file is synchronized or closed (`true`, a new file).
`readers` has the reader of each random-access stream that has been read in part, with
the block it decompressed last; see `drop_reader!`. `shared` has the streams that more
than one node of a damaged file claims; see `find_shared!`. `corrected` has all blocks of a
damaged file, if some differ from what is in the file; see `repair_blocks!`.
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
    shared::Set{UInt32}
    corrected::Vector{BlockInfo}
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
function open_blocks(path::AbstractString; readonly::Bool=false, allow_error::Bool=false)
    io = open(path, readonly ? "r" : "r+")
    try
        return load_blocks(io, path, Int64(filesize(path)); readonly, allow_error)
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
        UInt32(2), true, Dict{UInt32,Any}(), Set{UInt32}(), BlockInfo[]))
end

function _write_file_header(io::IO, version::UInt16, entry_id::UInt32)
    write(io, GDS_FILE_PREFIX)
    write_u16(io, version)
    write_blockid(io, entry_id)
end

# Scan a block container over any seekable `IO` (local file or remote stream).
# Only the block headers are read. A damaged file is an error unless `allow_error`: what
# is wrong is then corrected or left out, as in gdsfmt. For writing, `repair_blocks!` has
# to follow, or else the scan might not find a new block when the file is opened again.
function load_blocks(io::IO, path::AbstractString, sz::Int64; readonly::Bool=true,
                     allow_error::Bool=false)
    sz < GDS_CODE_START && throw(GDSFileError("'$path' is not a GDS file: too short"))
    seek(io, 0)
    read(io, length(GDS_FILE_PREFIX)) == GDS_FILE_PREFIX ||
        throw(GDSFileError("'$path' is not a GDS file: invalid magic prefix"))
    version = read_u16(io)
    entry_id = read_blockid(io)
    corrected = false
    function damaged(msg)
        allow_error || throw(StreamError("$msg. The file is damaged: use `allow_error=true` " *
                                         "to open it as far as possible"))
        corrected = true
    end

    all = BlockInfo[]
    pos = Int64(GDS_CODE_START)
    while pos <= sz - PREFIX_NONHEAD
        seek(io, pos)
        sizefield = read_gdspos(io)
        next = read_gdspos(io)
        span = sizefield & POS_MASK
        head = (sizefield & POS_HEAD_BIT) != 0
        if span < PREFIX_NONHEAD
            damaged("Invalid block size ($span) at position $pos")
            # It is unknown where the next block starts: a file can end with zeros after a crash.
            readonly || throw(StreamError(
                "The file is damaged from position $pos on: it can only be opened with `readonly=true`"))
            break
        end
        if span > sz - pos
            damaged("Invalid block size ($span) at position $pos, unexpected end of file")
            span = sz - pos
        end
        if head && span < PREFIX_HEAD
            damaged("Invalid block size ($span) at position $pos")
            head = false                        # without a complete id and size: not used
            next = Int64(0)
        end
        if next >= sz
            damaged("Invalid position of the next block ($next), unexpected end of file")
            next = Int64(0)
        end
        push!(all, BlockInfo(pos, span, head, next))
        pos += span
    end
    pos < sz && damaged("Unexpected end of file")

    # Each head block and those linked to it are a stream. A block is in one stream only.
    unlinked = Dict{Int64,BlockInfo}(b.abs_start => b for b in all if !b.head)
    streams = Dict{UInt32,BlockStream}()
    maxid = UInt32(0)
    for hb in all
        hb.head || continue
        seek(io, _data_start(hb) - GDS_HEAD_SIZE)
        id = read_blockid(io)
        logsize = read_gdspos(io)
        chain = BlockInfo[hb]
        while (next = chain[end].next_abs) != 0
            b = pop!(unlinked, next, nothing)
            if b === nothing
                damaged("No block at position $next for the stream $id")
                chain[end].next_abs = 0
                break
            end
            push!(chain, b)
        end
        s = BlockStream(id, logsize, chain)
        # a stream cannot be larger than its blocks: a damaged size is not used, as it could
        # need a huge amount of memory
        if logsize > _capacity(s)
            s.logical_size = _capacity(s)
            corrected = true
        end
        get!(streams, id, s)
        id > maxid && (maxid = id)
    end
    unused = BlockInfo[b for b in all if haskey(unlinked, b.abs_start)]
    foreach(b -> b.next_abs = 0, unused)
    return _register!(BlockCollection(io, String(path), readonly, version, entry_id,
        readonly ? sz : pos, streams, unused, maxid + UInt32(1), false, Dict{UInt32,Any}(),
        Set{UInt32}(), corrected ? all : BlockInfo[]))
end

function close_blocks(bc::BlockCollection)
    empty!(bc.readers)
    if isopen(bc.io)
        try
            close(bc.io)
        finally
            @lock _OPEN_FILES_LOCK begin
                i = findfirst(==(bc.path), _OPEN_FILES)
                i !== nothing && deleteat!(_OPEN_FILES, i)
            end
        end
    end
    return nothing
end

"""
Forget the reader of stream `id` and its decompressed block. This is done whenever
the stream is written or deleted, so a later read never sees the old data.
"""
drop_reader!(bc::BlockCollection, id::UInt32) = (delete!(bc.readers, id); nothing)

# --- file positions and writing ---

"""
Go to the offset `pos` of the file. The data written before can still be in the buffer of
`bc.io`: they are written to the file first, since `seek` would ignore an error, e.g. if
the disk is full.
"""
function seek_file(bc::BlockCollection, pos::Integer)
    bc.readonly || flush(bc.io)
    seek(bc.io, pos)
    return nothing
end

"""Write all `bytes`: `write` gives no error, but a smaller number, if it cannot."""
function write_bytes(io::IO, bytes::AbstractVector{UInt8})
    n = write(io, bytes)
    n == length(bytes) || throw(GDSFileError(
        "Only $n of $(length(bytes)) bytes could be written to the file, is the disk full?"))
    return nothing
end

# --- reading streams ---

# The id 0 stands for no stream, even if a damaged block has it
has_stream(bc::BlockCollection, id::UInt32) = id != 0 && haskey(bc.streams, id)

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
    # before allocating memory: the numbers in a damaged file can be huge
    0 <= len <= bc.streamsize || throw(StreamError("Stream $id: cannot read $len bytes"))
    out = Vector{UInt8}(undef, len)
    _each_segment(_stream(bc, id), Int64(off), Int64(len)) do pos, rng
        seek_file(bc, pos)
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
    seek_file(bc, b.abs_start)
    write_gdspos(bc.io, b.total_span | (b.head ? POS_HEAD_BIT : 0))
    write_gdspos(bc.io, b.next_abs)
end

# Ensure the file is at least `n` bytes long.
function _ensure_size!(bc::BlockCollection, n::Int64)
    if n > bc.streamsize
        seek_file(bc, n - 1); write(bc.io, 0x00)
        flush(bc.io)                             # the size is not changed if this fails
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
            _ensure_size!(bc, last.abs_start + last.total_span + extra)
            last.total_span += extra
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
        seek_file(bc, pos)
        write_bytes(bc.io, view(bytes, rng))
    end
end

# Update the logical size, also in the head block ([id:4][logicalsize:6]).
function _set_logical_size!(bc::BlockCollection, s::BlockStream, n::Int64)
    s.logical_size = n
    seek_file(bc, _data_start(s.blocks[1]) - GDS_POS_SIZE)
    write_gdspos(bc.io, n)
    flush(bc.io)                                 # an error is given now, not by the next change
end

"""Reserve the id of a new stream; `write_stream!` allocates its blocks."""
function reserve_id!(bc::BlockCollection)
    # 0 stands for no stream: it follows the largest id, which a damaged block can have
    while bc.next_id == 0 || haskey(bc.streams, bc.next_id); bc.next_id += UInt32(1); end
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
        seek_file(bc, _data_start(hb) - GDS_HEAD_SIZE)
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

"""Write `bytes` at logical offset `off` of stream `id`, which grows if needed."""
function patch_stream!(bc::BlockCollection, id::UInt32, off::Integer, bytes::AbstractVector{UInt8})
    s = _stream(bc, id)
    stop = Int64(off + length(bytes))
    stop > s.logical_size && _grow_stream!(bc, s, stop)
    _stream_write_at!(bc, s, Int64(off), bytes)
    stop > s.logical_size && _set_logical_size!(bc, s, stop)
    return nothing
end

"""Reduce the size of stream `id` to `n` bytes; the blocks after them become unused."""
function truncate_stream!(bc::BlockCollection, id::UInt32, n::Int64)
    s = _stream(bc, id)
    n < s.logical_size || return nothing
    drop_reader!(bc, id)
    _set_logical_size!(bc, s, n)
    while length(s.blocks) > 1 && _capacity(s) - _capacity(s.blocks[end]) >= n
        b = pop!(s.blocks)
        s.blocks[end].next_abs = 0
        _write_block_header!(bc, s.blocks[end])
        push!(bc.unused, b)
    end
    return nothing
end

"""
Free a stream: its blocks become unused (non-head, unchained). Nothing is done if it is
missing, or if it is shared: it may be the folder with all other nodes.
"""
function delete_stream!(bc::BlockCollection, id::UInt32)
    s = get(bc.streams, id, nothing)
    (s === nothing || id in bc.shared) && return nothing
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

"""
Write the block information of a damaged file corrected by `load_blocks` to the file, so
that new data can be written to it (C++ `RepairStream`). `claimed` has the ids of the
streams of all nodes: a stream that is lost becomes an empty one, so that its id is not
free any more.
"""
function repair_blocks!(bc::BlockCollection, claimed)
    if !isempty(bc.corrected)
        flush(bc.io)
        truncate(bc.io, bc.streamsize)           # an incomplete header at the end
        foreach(b -> _write_block_header!(bc, b), bc.corrected)
        foreach(s -> _set_logical_size!(bc, s, s.logical_size), values(bc.streams))
        empty!(bc.corrected)
    end
    for id in claimed
        id == 0 || has_stream(bc, id) || write_stream!(bc, id, UInt8[])
    end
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
        flush(out)
        for off in Int64(0):chunk:n-1
            write_bytes(out, stream_bytes_range(bc, id, off, min(chunk, n - off)))
        end
    end
    return nothing
end
