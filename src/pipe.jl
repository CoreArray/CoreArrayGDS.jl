# Compression of a node's data stream.
#
# A node may carry a PIPE coder: "ZIP"/"ZIP_ra" (DEFLATE), "LZ4"/"LZ4_ra",
# "LZMA"/"LZMA_ra" (xz). The `_ra` variants compress in independent blocks and
# keep a block index for random access. We use Julia codec packages for the
# underlying DEFLATE/LZ4/LZMA, and implement the `_ra` block framing here.
#
# Reference: gdsfmt/src/CoreArray/dFile.cpp (CdPipeZIP, ..., CdPipeXZ_RA) and
# dStream.cpp (CdRA_Read, CdRA_Write, magic headers, SIZE_RA_BLOCK_HEADER).

import CodecZlib
import CodecLz4
import CodecXz

# ---------------------------------------------------------------------------
# Pipe types
# ---------------------------------------------------------------------------

"""
Compression of one node (C++ `CdPipeMgrItem`). Every subtype has the fields of
the PIPE_* properties, -1 if unknown: `raw_size` and `cmp_size` (bytes before
and after compression), `level` (`TLevel`: 0 = clMin .. 5) and `block_size` (the
category of the block size, `_ra` coders and LZ4 only).
"""
abstract type AbstractPipeMgrItem end

for (T, coder) in ((:PipeZIP, "ZIP"), (:PipeZRA, "ZIP_ra"), (:PipeLZ4, "LZ4"),
                   (:PipeLZ4RA, "LZ4_ra"), (:PipeXZ, "LZMA"), (:PipeXZ_RA, "LZMA_ra"))
    @eval begin
        @doc $("Data compressed with the coder `\"$coder\"` (C++ `Cd$T`).")
        struct $T <: AbstractPipeMgrItem
            raw_size::Int64
            cmp_size::Int64
            level::Int
            block_size::Int
        end
        coder_name(::Type{$T}) = $coder
    end
end

"""A coder this package does not know: the file can be opened, the data not read."""
struct PipeUnknown <: AbstractPipeMgrItem
    coder::String
    raw_size::Int64
    cmp_size::Int64
    level::Int
    block_size::Int
end

coder_name(p::AbstractPipeMgrItem) = coder_name(typeof(p))
coder_name(p::PipeUnknown) = p.coder
coder_name(::Nothing) = ""

const PIPE_RA = Union{PipeZRA,PipeLZ4RA,PipeXZ_RA}
const PIPE_TYPES = Dict{String,DataType}(coder_name(T) => T for T in
    (PipeZIP, PipeZRA, PipeLZ4, PipeLZ4RA, PipeXZ, PipeXZ_RA))

# Names of `level` and `block_size` in a compression option
const LEVEL_NAMES = ("min", "fast", "def", "max", "ultra", "ultra_max")
const RA_BKSIZE_NAMES = ("16K", "32K", "64K", "128K", "256K", "512K", "1M", "2M", "4M", "8M")
const LZ4_BKSIZE_NAMES = ("64K", "256K", "1M", "4M")

"""The compression option that a pipe stands for, e.g. "LZMA_RA.def:256K"."""
coder_param(::Nothing) = ""
coder_param(p::PipeUnknown) = p.coder
function coder_param(p::AbstractPipeMgrItem)
    level = p isa Union{PipeLZ4,PipeLZ4RA} && p.level == 2 ? "hc" :
            get(LEVEL_NAMES, p.level + 1, "")
    sizes = p isa PIPE_RA ? RA_BKSIZE_NAMES : p isa PipeLZ4 ? LZ4_BKSIZE_NAMES : ()
    bksize = get(sizes, p.block_size + 1, "")
    return uppercase(coder_name(p)) * (isempty(level) ? "" : "." * level) *
           (isempty(bksize) ? "" : ":" * bksize)
end

"""Create the pipe for an on-disk coder name."""
function pipe_for(coder::AbstractString, raw_size, cmp_size, level, block_size)
    T = get(PIPE_TYPES, coder, nothing)
    T === nothing && return PipeUnknown(coder, raw_size, cmp_size, level, block_size)
    return T(raw_size, cmp_size, level, block_size)
end

const CL_MIN = 0            # TLevel clMin: data stored without compression (dStream.h)
const CL_DEFAULT = 2        # TLevel clDefault
const RA_BKSIZE_64K  = 2    # TBlockSize ra64KB
const RA_BKSIZE_256K = 4    # TBlockSize ra256KB (raDefault)
const LZ4_BKSIZE_256K = 1   # TLZ4Chunk bs256KB (bsDefault)

"""The block-size category (PIPE_BKSIZE) used for writing; -1 without blocks."""
default_bksize(::Type{<:AbstractPipeMgrItem}) = -1
default_bksize(::Type{<:PIPE_RA}) = RA_BKSIZE_256K
default_bksize(::Type{PipeLZ4RA}) = RA_BKSIZE_64K
default_bksize(::Type{PipeLZ4}) = LZ4_BKSIZE_256K

"""
    resolve_compress(opt) -> pipe type or nothing

Map an R-style `compress=` option (e.g. "ZIP_RA", "LZMA", "lz4_ra.max") to its
pipe type. Returns `nothing` for an empty option.
"""
function resolve_compress(opt::AbstractString)
    isempty(opt) && return nothing
    base = uppercase(split(opt, '.')[1])   # drop level suffix (.max etc.)
    for (coder, T) in PIPE_TYPES
        uppercase(coder) == base && return T
    end
    throw(RecodeStreamError("Unsupported compression '$opt'"))
end

# ---------------------------------------------------------------------------
# Whole-stream compression
# ---------------------------------------------------------------------------

"""
    compress_data(T, raw) -> (bytes, pipe)

Compress `raw` with the pipe type `T` (`nothing` = no compression). Produces the
byte stream that [`decompress`](@ref) and gdsfmt expect.
"""
compress_data(::Nothing, raw::Vector{UInt8}) = raw, nothing
function compress_data(T::Type{<:AbstractPipeMgrItem}, raw::Vector{UInt8})
    bytes = _compress(T, raw)
    return bytes, T(length(raw), length(bytes), CL_DEFAULT, default_bksize(T))
end

_compress(::Type{PipeZIP}, raw) = transcode(CodecZlib.ZlibCompressor, raw)
_compress(::Type{PipeXZ}, raw) = transcode(CodecXz.XzCompressor, raw)

# An LZ4 frame with the settings of CdLZ4Encoder: the level is LZ4HC_CLEVEL_DEFAULT
function _compress(::Type{PipeLZ4}, raw)
    stream = CodecLz4.LZ4FrameCompressorStream(IOBuffer(raw);
        blocksizeid = CodecLz4.max256KB, blockmode = CodecLz4.block_linked,
        contentchecksum = true, compressionlevel = 9)
    try
        return read(stream)
    finally
        close(stream)
    end
end

function _compress(::Type{T}, raw) where {T<:PIPE_RA}
    hdr, count_off, size_off = _ra_header(T)
    io = IOBuffer()
    write(io, hdr)
    index = Tuple{Int,Int}[]
    blocksize = _ra_block_bytes(T)
    for off in 0:blocksize:length(raw)-1
        chunk = raw[off+1:min(off + blocksize, length(raw))]
        block = _ra_encode(T, chunk)
        write(io, block)
        push!(index, (length(block), length(chunk)))
    end
    write(io, _ra_index(index))
    seek(io, count_off); write_i32(io, length(index))
    seek(io, size_off); write_gdspos(io, sum(first, index; init=0))
    return take!(io)
end

"""
    decompress(pipe, raw) -> Vector{UInt8}

Decompress the on-disk data bytes `raw` of a node. Returns `raw` unchanged when
`pipe` is `nothing`.
"""
decompress(::Nothing, raw::Vector{UInt8}) = raw
decompress(::PipeZIP, raw::Vector{UInt8}) = transcode(CodecZlib.ZlibDecompressor, raw)
decompress(::PipeXZ, raw::Vector{UInt8}) = transcode(CodecXz.XzDecompressor, raw)
decompress(::PipeLZ4, raw::Vector{UInt8}) = transcode(CodecLz4.LZ4FrameDecompressor, raw)
decompress(p::PipeUnknown, ::Vector{UInt8}) =
    throw(RecodeStreamError("Unsupported compression coder '$(p.coder)'"))

function decompress(p::PIPE_RA, raw::Vector{UInt8})
    r = ra_open((off, len) -> raw[off+1:off+len], typeof(p))
    out = Vector{UInt8}(undef, r.rawstart[end])
    for k in 1:length(r.cmplen)
        block = _decode_block(r, k)
        copyto!(out, r.rawstart[k] + 1, block, 1, length(block))
    end
    return out
end

# ---------------------------------------------------------------------------
# Random-access (`_ra`) streams: layout and block codecs
# ---------------------------------------------------------------------------
# Header: magic [+ level byte for LZ4], version, sizetype, blocknum:4[, Len:6].
#   v1.0: each block is [cmplen:3][rawlen:4][data], cmplen includes these 7 bytes
#   v1.1: Len bytes of block data, then an index of [cmplen:3][rawlen:4] per block

const RA_VERSION_10 = 0x10
const RA_VERSION_11 = 0x11
const SIZE_RA_BLOCK_HEADER = 7
# LZ4 raw sub-chunk size (dStream.h: 0xFE00). Chosen so the LZ4-compressed chunk
# always fits in the u16 length prefix; also used as the decompress buffer size.
const LZ4_RA_RAW_BUFFER_SIZE = 0xFE00 % Int   # 65024

_ra_magic(::Type{PipeZRA})   = UInt8['Z','R','A', 0x10]
_ra_magic(::Type{PipeLZ4RA}) = UInt8['L','Z','4','_','R','A', 0x10]
_ra_magic(::Type{PipeXZ_RA}) = UInt8['X','Z','_','R','A', 0x10]

"""Raw bytes per block when writing."""
_ra_block_bytes(::Type{<:PIPE_RA}) = 256 * 1024
_ra_block_bytes(::Type{PipeLZ4RA}) = LZ4_RA_RAW_BUFFER_SIZE

# The v1.1 header with blank block count and size, and the offsets of these two.
function _ra_header(T::Type{<:PIPE_RA})
    io = IOBuffer()
    write(io, _ra_magic(T))
    T === PipeLZ4RA && write_u8(io, CL_DEFAULT)
    write_u8(io, RA_VERSION_11)
    write_i8(io, default_bksize(T))
    count_off = position(io); write_i32(io, 0)
    size_off = position(io); write_gdspos(io, 0)
    return take!(io), count_off, size_off
end

# The trailing index: [cmplen:3][rawlen:4] per block.
function _ra_index(index::Vector{Tuple{Int,Int}})
    io = IOBuffer()
    for (cmplen, rawlen) in index
        write_u16(io, cmplen & 0xffff); write_u8(io, cmplen >> 16)
        write_u32(io, rawlen)
    end
    return take!(io)
end

function _read_ra_block_header(io::IO)
    cmplen = Int(read_u16(io)) | (Int(read_u8(io)) << 16)
    return cmplen, Int(read_u32(io))
end

_ra_encode(::Type{PipeZRA}, chunk) = transcode(CodecZlib.DeflateCompressor, chunk)
_ra_encode(::Type{PipeXZ_RA}, chunk) = transcode(CodecXz.XzCompressor, chunk)

# One LZ4 sub-chunk: [u16 compressed-length][raw LZ4 block] (acceleration 1).
function _ra_encode(::Type{PipeLZ4RA}, chunk)
    n = length(chunk)
    bound = CodecLz4.LZ4_compressBound(n)
    dst = Vector{UInt8}(undef, bound)
    nc = CodecLz4.LZ4_compress_fast(chunk, dst, Cint(n), Cint(bound), Cint(1))
    nc <= 0 && throw(RecodeStreamError("LZ4_compress_fast failed"))
    io = IOBuffer()
    write_u16(io, nc)
    write(io, view(dst, 1:Int(nc)))
    return take!(io)
end

_ra_decode(::Type{PipeZRA}, block, rawlen, level) =
    transcode(CodecZlib.DeflateDecompressor, block)
_ra_decode(::Type{PipeXZ_RA}, block, rawlen, level) =
    transcode(CodecXz.XzDecompressor, block)

# Each LZ4 block is a fresh LZ4 stream: a sequence of [u16 len][len bytes]
# sub-chunks, which are decoded alternately into the two halves of `buf` with the
# data decoded before as the dictionary. The halves must be adjacent in memory, as
# in CdLZ4Decoder_RA: a sub-chunk can refer to the end of the one before the
# previous one. When level == clMin the bytes are stored verbatim.
function _ra_decode(::Type{PipeLZ4RA}, block, rawlen, level)
    io = IOBuffer(block)
    out = Vector{UInt8}(undef, rawlen)
    produced = 0
    if level == CL_MIN
        while produced < rawlen
            len = Int(read_u16(io))
            read!(io, view(out, produced+1:produced+len))
            produced += len
        end
        return out
    end
    stream = CodecLz4.LZ4_createStreamDecode()
    buf = Vector{UInt8}(undef, 2 * LZ4_RA_RAW_BUFFER_SIZE)
    half = 0
    try
        while produced < rawlen
            src = read(io, Int(read_u16(io)))
            offset = half * LZ4_RA_RAW_BUFFER_SIZE
            n = GC.@preserve buf CodecLz4.LZ4_decompress_safe_continue(stream, src,
                pointer(buf, offset + 1), Cint(length(src)), Cint(LZ4_RA_RAW_BUFFER_SIZE))
            copyto!(out, produced + 1, buf, offset + 1, n)
            produced += n
            half = 1 - half
        end
    finally
        CodecLz4.LZ4_freeStreamDecode(stream)
    end
    return out
end

# ---------------------------------------------------------------------------
# Reading a random-access stream
# ---------------------------------------------------------------------------

"""
A reader over a random-access (`_ra`) compressed stream (C++ `CdRA_Read`). It
parses the block index once and keeps the block decoded last, so a sequential read
in small parts does not decompress a block more than once.
"""
mutable struct RA_Read{T<:PIPE_RA}
    cread::Function                  # (off, len) -> compressed bytes at stream offset
    level::Int                       # compression level in the LZ4 header
    cmpstart::Vector{Int64}          # offset of each block's data in the stream
    cmplen::Vector{Int}              # compressed size of each block
    rawstart::Vector{Int64}          # length nblock+1, cumulative raw offsets
    current::Int                     # the block decoded last, 0 if none
    block::Vector{UInt8}             # ... and its data
end

"""
    ra_open(cread, T) -> RA_Read

Open a stream written by the pipe type `T` for ranged reads, parsing its block
index. `cread(off, len)` returns `len` compressed bytes at stream offset `off`.
"""
function ra_open(cread, ::Type{T}) where {T<:PIPE_RA}
    magic = _ra_magic(T)
    haslevel = T === PipeLZ4RA
    n0 = length(magic) + haslevel + 1 + 1 + 4          # up to and including blocknum
    io = IOBuffer(cread(Int64(0), Int64(n0)))
    read(io, length(magic)) == magic ||
        throw(RecodeStreamError("Invalid random-access magic header"))
    level = haslevel ? Int(read_u8(io)) : 0
    version = read_u8(io)
    read_i8(io)                                        # block-size category
    nblock = Int(read_i32(io))
    nblock < 0 && throw(RecodeStreamError("Invalid number of blocks $nblock"))

    cmpstart = Vector{Int64}(undef, nblock)
    cmplen = Vector{Int}(undef, nblock)
    rawstart = zeros(Int64, nblock + 1)
    if version == RA_VERSION_11
        size = read_gdspos(IOBuffer(cread(Int64(n0), Int64(GDS_POS_SIZE))))
        pos = Int64(n0 + GDS_POS_SIZE)
        idx = IOBuffer(cread(pos + size, Int64(nblock * SIZE_RA_BLOCK_HEADER)))
        for k in 1:nblock
            cmplen[k], rawlen = _read_ra_block_header(idx)
            cmpstart[k] = pos
            pos += cmplen[k]
            rawstart[k+1] = rawstart[k] + rawlen
        end
    elseif version == RA_VERSION_10
        pos = Int64(n0)
        for k in 1:nblock
            len, rawlen = _read_ra_block_header(IOBuffer(cread(pos, Int64(SIZE_RA_BLOCK_HEADER))))
            cmpstart[k] = pos + SIZE_RA_BLOCK_HEADER
            cmplen[k] = len - SIZE_RA_BLOCK_HEADER
            pos += len
            rawstart[k+1] = rawstart[k] + rawlen
        end
    else
        throw(RecodeStreamError(
            "Unsupported random-access version $(version >> 4).$(version & 0x0f)"))
    end
    return RA_Read{T}(cread, level, cmpstart, cmplen, rawstart, 0, UInt8[])
end

function _decode_block(r::RA_Read{T}, k::Int) where {T}
    rawlen = Int(r.rawstart[k+1] - r.rawstart[k])
    block = _ra_decode(T, r.cread(r.cmpstart[k], Int64(r.cmplen[k])), rawlen, r.level)
    length(block) == rawlen ||
        throw(RecodeStreamError("Block $k: $(length(block)) bytes instead of $rawlen"))
    return block
end

"""
The reader of the random-access stream `id` of a file, compressed by the pipe type
`T`. It is kept, as each node has its own decoder in gdsfmt, until the stream is
changed, the node is unloaded or the file is closed.
"""
ra_reader(bc::BlockCollection, id::UInt32, ::Type{T}) where {T<:PIPE_RA} =
    get!(bc.readers, id) do
        ra_open((off, len) -> stream_bytes_range(bc, id, off, len), T)
    end

"""
    ra_read_range!(r::RA_Read, rawoff, rawlen) -> Vector{UInt8}

Read `rawlen` decompressed bytes starting at raw offset `rawoff`, decoding only
the blocks that intersect the range.
"""
function ra_read_range!(r::RA_Read, rawoff::Int64, rawlen::Int64)
    total = r.rawstart[end]
    (rawoff >= 0 && rawoff + rawlen <= total) || throw(RecodeStreamError(
        "Bytes [$rawoff, $(rawoff+rawlen)) out of [0, $total)"))
    out = Vector{UInt8}(undef, rawlen)
    done = 0
    k = searchsortedlast(r.rawstart, rawoff)           # the block containing rawoff
    while done < rawlen
        if k != r.current
            r.block = _decode_block(r, k)
            r.current = k
        end
        skip_n = Int(rawoff + done - r.rawstart[k])
        take = min(length(r.block) - skip_n, Int(rawlen) - done)
        copyto!(out, done + 1, r.block, skip_n + 1, take)
        done += take
        k += 1
    end
    return out
end

# ---------------------------------------------------------------------------
# Writing a random-access stream block by block
# ---------------------------------------------------------------------------

"""
A writer that appends to a random-access stream of a file, holding only one
uncompressed block in memory (C++ `CdRA_Write`).
"""
mutable struct RA_Write{T<:PIPE_RA}
    blocks::BlockCollection
    id::UInt32                     # the stream written to
    count_off::Int                 # header offsets to back-patch
    size_off::Int
    buf::Vector{UInt8}             # pending raw bytes (less than a block)
    index::Vector{Tuple{Int,Int}}  # (cmplen, rawlen) of the blocks written
    raw_size::Int64                # raw bytes appended, including the pending ones
end

"""Reset stream `id` to the header of an empty random-access stream."""
function RA_Write{T}(bc::BlockCollection, id::UInt32) where {T}
    hdr, count_off, size_off = _ra_header(T)
    write_stream!(bc, id, hdr)
    return RA_Write{T}(bc, id, count_off, size_off, UInt8[], Tuple{Int,Int}[], 0)
end

function _write_ra_block!(w::RA_Write{T}, chunk::Vector{UInt8}) where {T}
    block = _ra_encode(T, chunk)
    append_stream!(w.blocks, w.id, block)
    push!(w.index, (length(block), length(chunk)))
end

"""Append raw bytes; full blocks are compressed and written at once."""
function ra_write!(w::RA_Write{T}, raw::Vector{UInt8}) where {T}
    blocksize = _ra_block_bytes(T)
    data = isempty(w.buf) ? raw : vcat(w.buf, raw)
    pos = 1
    while length(data) - pos + 1 >= blocksize
        _write_ra_block!(w, data[pos:pos+blocksize-1])
        pos += blocksize
    end
    w.buf = data[pos:end]
    w.raw_size += length(raw)
    return nothing
end

"""Write the last block and the block index, complete the header, return the pipe."""
function ra_close!(w::RA_Write{T}) where {T}
    isempty(w.buf) || _write_ra_block!(w, w.buf)
    w.buf = UInt8[]
    append_stream!(w.blocks, w.id, _ra_index(w.index))
    io = IOBuffer(); write_i32(io, length(w.index))
    patch_stream!(w.blocks, w.id, w.count_off, take!(io))
    io = IOBuffer(); write_gdspos(io, sum(first, w.index; init=0))
    patch_stream!(w.blocks, w.id, w.size_off, take!(io))
    return T(w.raw_size, stream_size(w.blocks, w.id), CL_DEFAULT, default_bksize(T))
end

# ---------------------------------------------------------------------------
# Reading data through a buffer
# ---------------------------------------------------------------------------

"""
A window that slides over the decompressed data of a node, to scan them in bounded
memory (C++ `CdBufStream`).
"""
mutable struct DataWindow
    read::Function                     # (off, len) -> bytes
    size::Int64
    chunk::Int64                       # bytes read at a time
    start::Int64                       # offset of buf[1] in the data
    buf::Vector{UInt8}
    mark::Int64                        # if reached, the data from here on are kept
end
DataWindow(read, size::Integer; chunk::Integer = 1 << 16) = DataWindow(read, size, chunk, 0, UInt8[], typemax(Int64))
DataWindow(raw::Vector{UInt8}) = DataWindow(identity, length(raw), 0, 0, raw, typemax(Int64))    # all data

# Make sure that the `len` bytes from the offset `pos` are in the buffer, and return
# the number of bytes before them in it.
@inline function locate!(w::DataWindow, pos::Integer, len::Integer)
    i = pos - w.start
    return 0 <= i && len <= length(w.buf) - i ? Int(i) : _move_window!(w, Int64(pos), Int64(len))
end
@noinline function _move_window!(w::DataWindow, pos::Int64, len::Int64)
    0 <= pos && len <= w.size - pos || throw(GDSArrayError("Unexpected end of the data"))
    stop = w.start + length(w.buf)
    # what is in the buffer is not read again: going back may need another block
    start = w.start <= w.mark < pos ? w.mark : pos
    kept = w.start <= start < stop ? w.buf[start-w.start+1:end] : UInt8[]
    from = start + length(kept)
    more = w.read(from, min(max(pos + len - from, w.chunk), w.size - from))
    w.buf = isempty(kept) ? more : append!(kept, more)
    w.start = start
    return Int(pos - start)
end

@inline function byte_at(w::DataWindow, pos::Int64)
    i = locate!(w, pos, 1)                                  # may replace the buffer
    return w.buf[i+1]
end

# The `n`-byte little-endian integer at the offset `pos`
@inline function int_at(w::DataWindow, pos::Int64, n::Int)
    o = locate!(w, pos, n)
    v = Int64(0)
    for i in 1:n
        v |= Int64(w.buf[o+i]) << (8 * (i - 1))
    end
    return v
end

# The UTF-8 string of `len` bytes at the offset `pos`
function utf8_at(w::DataWindow, pos::Int64, len::Int64)
    len == 0 && return ""
    o = locate!(w, pos, len)
    return String(w.buf[o+1:o+len])
end
