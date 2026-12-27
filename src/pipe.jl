# Compression of a node's data stream.
#
# A node may carry a PIPE coder: "ZIP"/"ZIP_ra" (DEFLATE), "LZ4"/"LZ4_ra",
# "LZMA"/"LZMA_ra" (xz). The `_ra` variants compress in independent blocks and
# keep a block index for random access. We use Julia codec packages for the
# underlying DEFLATE/LZ4/LZMA, and implement the `_ra` block framing. This file is
# about the options and decompression, compress.jl about compression.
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
const ZIP_LEVEL_NAMES = ("min", "fast", "def", "max")
const LZ4_LEVEL_NAMES = ("min", "fast", "hc", "max")
const XZ_LEVEL_NAMES = ("min", "fast", "def", "max", "ultra", "ultra_max")
const RA_BKSIZE_NAMES = ("16K", "32K", "64K", "128K", "256K", "512K", "1M", "2M", "4M", "8M")
const LZ4_BKSIZE_NAMES = ("64K", "256K", "1M", "4M")

level_names(::Type{<:Union{PipeZIP,PipeZRA}}) = ZIP_LEVEL_NAMES
level_names(::Type{<:Union{PipeLZ4,PipeLZ4RA}}) = LZ4_LEVEL_NAMES
level_names(::Type{<:Union{PipeXZ,PipeXZ_RA}}) = XZ_LEVEL_NAMES
bksize_names(::Type{<:AbstractPipeMgrItem}) = ()
bksize_names(::Type{<:PIPE_RA}) = RA_BKSIZE_NAMES
bksize_names(::Type{PipeLZ4}) = LZ4_BKSIZE_NAMES

"""The compression option that a pipe stands for, e.g. "LZMA_RA.def:256K"."""
coder_param(::Nothing) = ""
coder_param(p::PipeUnknown) = p.coder
function coder_param(p::T) where {T<:AbstractPipeMgrItem}
    level = get(level_names(T), p.level + 1, "")
    bksize = get(bksize_names(T), p.block_size + 1, "")
    return uppercase(coder_name(p)) * (isempty(level) ? "" : "." * level) *
           (isempty(bksize) ? "" : ":" * bksize)
end

"""Create the pipe for an on-disk coder name."""
function pipe_for(coder::AbstractString, raw_size, cmp_size, level, block_size)
    T = get(PIPE_TYPES, coder, nothing)
    T === nothing && return PipeUnknown(coder, raw_size, cmp_size, level, block_size)
    return T(raw_size, cmp_size, level, block_size)
end

const CL_MIN = 0            # TLevel clMin: LZ4 stores the data without compression (dStream.h)
const CL_FAST = 1           # TLevel clFast
const CL_DEFAULT = 2        # TLevel clDefault
const CL_ULTRA = 4          # TLevel clUltra, LZMA only
const RA_BKSIZE_256K = 4    # TBlockSize ra256KB (raDefault)
const LZ4_BKSIZE_256K = 1   # TLZ4Chunk bs256KB (bsDefault)

"""The block-size category (PIPE_BKSIZE) used if none is given; -1 without blocks."""
default_bksize(::Type{<:AbstractPipeMgrItem}) = -1
default_bksize(::Type{<:PIPE_RA}) = RA_BKSIZE_256K
default_bksize(::Type{PipeLZ4}) = LZ4_BKSIZE_256K

"""The pipe with the default level and block size where the file does not give them."""
function with_defaults(p::T) where {T<:AbstractPipeMgrItem}
    level = 0 <= p.level < length(level_names(T)) ? p.level : CL_DEFAULT
    block_size = 0 <= p.block_size < length(bksize_names(T)) ? p.block_size : default_bksize(T)
    return T(p.raw_size, p.cmp_size, level, block_size)
end
with_defaults(p::PipeUnknown) =
    throw(RecodeStreamError("Unsupported compression coder '$(p.coder)'"))

"""
    resolve_compress(opt) -> pipe or nothing

The pipe that an R-style `compress=` option stands for, without data: a coder, e.g.
"ZIP_RA", which can be followed by a level and a block size as in "LZMA_RA.max:1M".
The case does not matter. Returns `nothing` for an empty option.
"""
function resolve_compress(opt::AbstractString)
    isempty(opt) && return nothing
    same(s) = t -> uppercase(t) == uppercase(s)
    mode, bksize... = split(opt, ':'; limit=2)
    coder, level... = split(mode, '.'; limit=2)
    for (name, T) in PIPE_TYPES
        same(coder)(name) || continue
        i = isempty(level) ? CL_DEFAULT + 1 : findfirst(same(level[1]), level_names(T))
        # as in gdsfmt, a block size has no meaning for "ZIP" and "LZMA", and is ignored
        j = isempty(bksize) || isempty(bksize_names(T)) ? default_bksize(T) + 1 :
            findfirst(same(bksize[1]), bksize_names(T))
        (i === nothing || j === nothing) && break
        return T(-1, -1, i - 1, j - 1)
    end
    throw(RecodeStreamError("Unsupported compression '$opt'"))
end

# ---------------------------------------------------------------------------
# Whole-stream decompression
# ---------------------------------------------------------------------------

"""
    decompress(pipe, raw) -> Vector{UInt8}

Decompress the on-disk data bytes `raw` of a node. Returns `raw` unchanged when
`pipe` is `nothing`.
"""
decompress(::Nothing, raw::Vector{UInt8}) = raw
decompress(p::PipeZIP, raw::Vector{UInt8}) = _decompress(CodecZlib.ZlibDecompressor, raw, p)
decompress(p::PipeXZ, raw::Vector{UInt8}) = _decompress(CodecXz.XzDecompressor, raw, p)
decompress(p::PipeLZ4, raw::Vector{UInt8}) = _decompress(CodecLz4.LZ4FrameDecompressor, raw, p)
decompress(p::PipeUnknown, ::Vector{UInt8}) =
    throw(RecodeStreamError("Unsupported compression coder '$(p.coder)'"))

function _decompress(::Type{Codec}, raw::Vector{UInt8}, p::AbstractPipeMgrItem) where {Codec}
    try
        return transcode(Codec, raw)
    catch
        _is_unfinished(p, raw) || rethrow()
        s = CodecZlib.TranscodingStreams.TranscodingStream(Codec(),
            IOBuffer([raw[1:p.cmp_size]; zeros(UInt8, 4)]))
        out = try read(s, p.raw_size) finally close(s) end
        length(out) == p.raw_size || rethrow()
        return out
    end
end

# If gdsfmt stopped unexpectedly while a node was being written, its data have no end. What
# was saved by `sync.gds` can be read: `raw_size` bytes from the first `cmp_size` bytes,
# where ZIP data end with the bytes of a flush. LZ4 and LZMA need an end mark after them,
# four zeros, which gdsfmt writes there as well until there are more data.
_is_unfinished(p::Union{PipeLZ4,PipeXZ}, raw::Vector{UInt8}) = p.raw_size >= 0 && 0 < p.cmp_size < length(raw)
_is_unfinished(p::PipeZIP, raw::Vector{UInt8}) = p.raw_size >= 0 && 4 <= p.cmp_size <= length(raw) &&
    raw[p.cmp_size-3:p.cmp_size] == [0x00, 0x00, 0xff, 0xff]

function decompress(p::PIPE_RA, raw::Vector{UInt8})
    r = ra_open((off, len) -> raw[off+1:off+len], typeof(p), length(raw))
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

function _read_ra_block_header(io::IO)
    cmplen = Int(read_u16(io)) | (Int(read_u8(io)) << 16)
    return cmplen, Int(read_u32(io))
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
    ra_open(cread, T, size) -> RA_Read

Open a stream of `size` bytes written by the pipe type `T` for ranged reads, parsing its
block index. `cread(off, len)` returns `len` compressed bytes at stream offset `off`.
"""
function ra_open(cread, ::Type{T}, size::Integer) where {T<:PIPE_RA}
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
    # each block takes some space: a damaged number is not used to allocate a huge memory
    0 <= nblock <= (size - n0) ÷ SIZE_RA_BLOCK_HEADER ||
        throw(RecodeStreamError("Invalid number of compression blocks ($nblock)"))

    cmpstart = Vector{Int64}(undef, nblock)
    cmplen = Vector{Int}(undef, nblock)
    rawstart = zeros(Int64, nblock + 1)
    if version == RA_VERSION_11
        len = read_gdspos(IOBuffer(cread(Int64(n0), Int64(GDS_POS_SIZE))))
        pos = Int64(n0 + GDS_POS_SIZE)
        idx = IOBuffer(cread(pos + len, Int64(nblock * SIZE_RA_BLOCK_HEADER)))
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
        ra_open((off, len) -> stream_bytes_range(bc, id, off, len), T, stream_size(bc, id))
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
