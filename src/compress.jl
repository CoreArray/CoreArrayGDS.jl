# Compressing data: the encoders of the coders in pipe.jl, and the writer of
# random-access streams.
#
# The encoders make the same choices as those of gdsfmt (level, size of the window,
# checksum, where a block ends), so that both write files of the same size.
#
# Reference: gdsfmt/src/CoreArray/dStream.cpp (CdZEncoder, CdXZEncoder, CdLZ4Encoder,
# their _RA versions and CdRA_Write).

using CodecZlib: ZStream, deflate_init!, deflate!, deflate_reset!, deflate_end!,
    Z_OK, Z_STREAM_END, Z_BUF_ERROR, Z_NO_FLUSH, Z_FINISH
using CodecXz: LZMAStream, easy_encoder, LZMA_OK, LZMA_STREAM_END, LZMA_BUF_ERROR,
    LZMA_RUN, LZMA_FINISH, LZMA_CHECK_CRC32

# What the levels (TLevel) stand for in each library
const ZLIB_LEVELS = (1, 3, -1, 9)
const LZ4_LEVELS = (0, 3, 9, 12)
const LZMA_PRESET_EXTREME = UInt32(1) << 31
const XZ_PRESETS = (0, 2, 6, 9 | LZMA_PRESET_EXTREME)    # "ultra" and "ultra_max": see below

# ---------------------------------------------------------------------------
# Encoders
# ---------------------------------------------------------------------------

"""
An encoder for a sequence of blocks (C++ `CdRecodeStream`). Every subtype has the
fields `out` (the compressed data of the current block), `raw_size` (its number of
bytes before compression) and `limit` (the compressed size at which a block ends, or
`NO_LIMIT`), and the methods

- `feed!(e, data, pos, len)`: compress up to `len` bytes of `data` from the index
  `pos` on, and return how many were taken and whether the block has to end here;
- `finish!(e)`: complete the block, all of which is in `out` then.

`finalize(e)` releases the memory held by the library.
"""
abstract type AbstractEncoder end

const NO_LIMIT = typemax(Int64)
const RA_MAX_RAW = 0xF8000000          # the size of a block before compression is a UInt32
# As in gdsfmt, since where a block ends depends on both:
const ENCODER_BUFFER = 8192            # the size of a block is checked each time it is filled
const ENCODER_CHUNK = 128 * 1024       # bytes given to the library at a time

# Whether the current block ends, `pending` bytes being still inside the library
_is_full(e::AbstractEncoder, pending::Integer, raw_size::Integer) = e.limit != NO_LIMIT &&
    (length(e.out) + pending >= e.limit || raw_size >= RA_MAX_RAW)

# Move the bytes in the output buffer of a zlib or lzma stream to `out`
function _flush!(e::AbstractEncoder)
    n = length(e.buffer) - Int(e.stream.avail_out)
    append!(e.out, view(e.buffer, 1:n))
    e.stream.next_out = pointer(e.buffer)
    e.stream.avail_out = length(e.buffer)
    return n
end

# --- zlib ---

mutable struct ZEncoder <: AbstractEncoder
    stream::ZStream
    buffer::Vector{UInt8}
    out::Vector{UInt8}
    raw_size::Int64
    limit::Int64
end

# windowbits < 0: deflate data without the zlib header and trailer
function ZEncoder(level::Int, windowbits::Int, limit::Integer)
    e = ZEncoder(ZStream(), Vector{UInt8}(undef, ENCODER_BUFFER), UInt8[], 0, limit)
    _zcheck(deflate_init!(e.stream, ZLIB_LEVELS[level+1], windowbits))
    e.stream.avail_out = length(e.buffer)
    _flush!(e)
    return finalizer(x -> (deflate_end!(x.stream); nothing), e)
end

_zcheck(code) = code >= 0 || code == Z_BUF_ERROR ? code :
    throw(RecodeStreamError("zlib: compression failed (code $code)"))

# Compressed bytes that are in the state of zlib, but not in its output yet
function _pending(s::ZStream)
    bytes, bits = Ref{Cuint}(0), Ref{Cint}(0)
    _zcheck(ccall((:deflatePending, CodecZlib.libz), Cint,
                  (Ref{ZStream}, Ref{Cuint}, Ref{Cint}), s, bytes, bits))
    return Int(bytes[]) + (bits[] > 0)
end

function feed!(e::ZEncoder, data::Vector{UInt8}, pos::Int, len::Int)
    s = e.stream
    full = false
    GC.@preserve e data begin
        s.next_in = pointer(data, pos)
        s.avail_in = len
        while s.avail_in > 0 && !full
            _zcheck(deflate!(s, Z_NO_FLUSH))
            if s.avail_out == 0
                _flush!(e)
                full = _is_full(e, _pending(s), e.raw_size + len - Int(s.avail_in))
            end
        end
    end
    taken = len - Int(s.avail_in)
    e.raw_size += taken
    return taken, full
end

function finish!(e::ZEncoder)
    e.stream.avail_in = 0
    GC.@preserve e while _zcheck(deflate!(e.stream, Z_FINISH)) != Z_STREAM_END
        _flush!(e)
    end
    _flush!(e)
    _zcheck(deflate_reset!(e.stream))
    return nothing
end

# --- xz ---

mutable struct XZEncoder <: AbstractEncoder
    stream::LZMAStream
    level::Int
    active::Bool                       # whether a block has been started
    buffer::Vector{UInt8}
    out::Vector{UInt8}
    raw_size::Int64
    limit::Int64
end

function XZEncoder(level::Int, limit::Integer)
    e = XZEncoder(LZMAStream(), level, false, Vector{UInt8}(undef, ENCODER_BUFFER), UInt8[], 0, limit)
    return finalizer(x -> (CodecXz.free(x.stream); nothing), e)
end

function _xzcheck(code)
    code == LZMA_OK || code == LZMA_STREAM_END || code == LZMA_BUF_ERROR ||
        throw(RecodeStreamError(code == CodecXz.LZMA_MEM_ERROR ?
            "LZMA: cannot allocate memory" : "LZMA: compression failed (code $code)"))
    return code
end

# The beginning of the C struct `lzma_options_lzma`, and enough room for the rest of it
mutable struct LZMAOptions
    dict_size::UInt32
    preset_dict::Ptr{UInt8}
    preset_dict_size::UInt32
    lc::UInt32
    lp::UInt32
    pb::UInt32
    mode::Cint
    nice_len::UInt32
    mf::Cint
    depth::UInt32
    reserved::NTuple{32,UInt32}
    LZMAOptions() = (x = new(); x.preset_dict = C_NULL; x.reserved = ntuple(_ -> UInt32(0), 32); x)
end

struct LZMAFilter
    id::UInt64
    options::Ptr{Cvoid}
end
const LZMA_FILTER_LZMA2 = UInt64(0x21)
const LZMA_VLI_UNKNOWN = typemax(UInt64)

# "ultra" and "ultra_max": the preset "-9e" with a dictionary of 512 MiB or 1.5 GiB
function _ultra_encoder(s::LZMAStream, level::Int)
    opt = LZMAOptions()
    ccall((:lzma_lzma_preset, CodecXz.liblzma), UInt8, (Ref{LZMAOptions}, UInt32),
          opt, 9 | LZMA_PRESET_EXTREME) == 0 ||
        throw(RecodeStreamError("LZMA: the preset is not supported"))
    opt.dict_size = (level == CL_ULTRA ? 512 : 1536) * 1024 * 1024
    opt.depth = level == CL_ULTRA ? 512 * 8 : 65536
    GC.@preserve opt begin
        filters = [LZMAFilter(LZMA_FILTER_LZMA2, pointer_from_objref(opt)),
                   LZMAFilter(LZMA_VLI_UNKNOWN, C_NULL)]
        return ccall((:lzma_stream_encoder, CodecXz.liblzma), Cint,
                     (Ref{LZMAStream}, Ptr{LZMAFilter}, Cint), s, filters, LZMA_CHECK_CRC32)
    end
end

# Each block is an xz stream of its own
function _start!(e::XZEncoder)
    e.active && return nothing
    _xzcheck(e.level >= CL_ULTRA ? _ultra_encoder(e.stream, e.level) :
             easy_encoder(e.stream, XZ_PRESETS[e.level+1], LZMA_CHECK_CRC32))
    e.stream.avail_out = length(e.buffer)
    _flush!(e)
    e.active = true
    return nothing
end

function feed!(e::XZEncoder, data::Vector{UInt8}, pos::Int, len::Int)
    _start!(e)
    s = e.stream
    full = false
    GC.@preserve e data begin
        s.next_in = pointer(data, pos)
        s.avail_in = len
        while s.avail_in > 0 && !full
            _xzcheck(CodecXz.code(s, LZMA_RUN))
            _flush!(e) > 0 && (full = _is_full(e, 0, e.raw_size + len - Int(s.avail_in)))
        end
    end
    taken = len - Int(s.avail_in)
    e.raw_size += taken
    return taken, full
end

function finish!(e::XZEncoder)
    _start!(e)
    e.stream.avail_in = 0
    GC.@preserve e while _xzcheck(CodecXz.code(e.stream, LZMA_FINISH)) != LZMA_STREAM_END
        _flush!(e)
    end
    _flush!(e)
    e.active = false
    return nothing
end

# --- LZ4 with random access ---

# A block is a sequence of [u16 length][data], each for up to LZ4_RA_RAW_BUFFER_SIZE bytes
# and with those before as the dictionary: `raw` has room for two, used in turn, since
# the library refers to the data themselves. The level clMin does not compress.
mutable struct LZ4Encoder <: AbstractEncoder
    stream::Ptr{Cvoid}
    level::Int
    raw::Vector{UInt8}
    half::Int                          # which half of `raw` is filled: 0 or 1
    used::Int                          # number of bytes in it
    out::Vector{UInt8}
    raw_size::Int64
    limit::Int64
end

function LZ4Encoder(level::Int, limit::Integer)
    stream = level == CL_MIN ? C_NULL : level == CL_FAST ? CodecLz4.LZ4_createStream() :
        CodecLz4.LZ4_createStreamHC()
    e = LZ4Encoder(stream, level, Vector{UInt8}(undef, 2 * LZ4_RA_RAW_BUFFER_SIZE), 0, 0,
                   UInt8[], 0, limit)
    return finalizer(_free_lz4!, e)
end

function _free_lz4!(e::LZ4Encoder)
    e.level == CL_MIN && return nothing
    e.level == CL_FAST ? CodecLz4.LZ4_freeStream(Ptr{CodecLz4.LZ4_stream_t}(e.stream)) :
        CodecLz4.LZ4_freeStreamHC(Ptr{CodecLz4.LZ4_streamHC_t}(e.stream))
    return nothing
end

function _start!(e::LZ4Encoder)
    if e.level == CL_FAST
        CodecLz4.LZ4_resetStream(Ptr{CodecLz4.LZ4_stream_t}(e.stream))
    elseif e.level != CL_MIN
        CodecLz4.LZ4_resetStreamHC(Ptr{CodecLz4.LZ4_streamHC_t}(e.stream), LZ4_LEVELS[e.level+1])
    end
    return nothing
end

function feed!(e::LZ4Encoder, data::Vector{UInt8}, pos::Int, len::Int)
    e.raw_size == 0 && _start!(e)
    taken = min(len, LZ4_RA_RAW_BUFFER_SIZE - e.used)
    copyto!(e.raw, e.half * LZ4_RA_RAW_BUFFER_SIZE + e.used + 1, data, pos, taken)
    e.used += taken
    e.raw_size += taken
    e.used < LZ4_RA_RAW_BUFFER_SIZE && return taken, false
    finish!(e)
    return taken, length(e.out) > e.limit
end

function finish!(e::LZ4Encoder)
    n = e.used
    n == 0 && return nothing
    offset = e.half * LZ4_RA_RAW_BUFFER_SIZE
    if e.level == CL_MIN
        size = n
        part = view(e.raw, offset+1:offset+n)
    else
        part = Vector{UInt8}(undef, CodecLz4.LZ4_compressBound(n))
        size = GC.@preserve e _lz4_continue(e, pointer(e.raw, offset + 1), part, n)
        size > 0 || throw(RecodeStreamError("LZ4: compression failed"))
        resize!(part, size)
    end
    push!(e.out, size & 0xff, size >> 8)
    append!(e.out, part)
    e.used = 0
    e.half = 1 - e.half
    return nothing
end

# (CodecLz4.LZ4_compress_HC_continue calls another function of the library.)
_lz4_continue(e::LZ4Encoder, src::Ptr{UInt8}, dst::Vector{UInt8}, n::Int) =
    e.level == CL_FAST ?
    Int(ccall((:LZ4_compress_fast_continue, CodecLz4.liblz4), Cint,
        (Ptr{Cvoid}, Ptr{UInt8}, Ptr{UInt8}, Cint, Cint, Cint), e.stream, src, dst, n, length(dst), 1)) :
    Int(ccall((:LZ4_compress_HC_continue, CodecLz4.liblz4), Cint,
        (Ptr{Cvoid}, Ptr{UInt8}, Ptr{UInt8}, Cint, Cint), e.stream, src, dst, n, length(dst)))

# ---------------------------------------------------------------------------
# Compressing a sequence of blocks
# ---------------------------------------------------------------------------

new_encoder(p::PipeZIP) = ZEncoder(p.level, 15, NO_LIMIT)
new_encoder(p::PipeXZ) = XZEncoder(p.level, NO_LIMIT)
# the window is not larger than needed: 2^11 bytes for 16K, ..., 2^15 for 256K and more
new_encoder(p::PipeZRA) = ZEncoder(p.level, -min(p.block_size + 11, 15), _ra_limit(p))
new_encoder(p::PipeXZ_RA) = XZEncoder(p.level, _ra_limit(p))
new_encoder(p::PipeLZ4RA) = LZ4Encoder(p.level, _ra_limit(p))

# The size of a block after compression: 16K, 32K, ..., 8M
_ra_limit(p::PIPE_RA) = 16 * 1024 << p.block_size

"""
Compress `data[from:to]`. Each block that is complete is passed to `emit(block, raw_size)`.
The bytes are given to the encoder in parts of `ENCODER_CHUNK`: as this can change
where a block ends, `from` should be at a multiple of it in all of the data.
"""
function encode_blocks!(emit, e::AbstractEncoder, data::Vector{UInt8}, from::Int = 1, to::Int = length(data))
    for start in from:ENCODER_CHUNK:to
        stop = min(start + ENCODER_CHUNK - 1, to)
        while start <= stop
            n, full = feed!(e, data, start, stop - start + 1)
            start += n
            full && _emit_block!(emit, e)
        end
    end
    return nothing
end

"""Complete the last block, if any."""
finish_blocks!(emit, e::AbstractEncoder) = e.raw_size > 0 && _emit_block!(emit, e)

function _emit_block!(emit, e::AbstractEncoder)
    finish!(e)
    emit(e.out, Int(e.raw_size))
    empty!(e.out)
    e.raw_size = 0
    return nothing
end

"""
    compress_data(pipe, raw) -> (bytes, pipe)

Compress `raw` with the coder, the level and the block size of `pipe` (`nothing` = no
compression), see [`resolve_compress`](@ref). The pipe returned has the sizes of the
data in addition.
"""
compress_data(::Nothing, raw::Vector{UInt8}) = raw, nothing
function compress_data(p::T, raw::Vector{UInt8}) where {T<:AbstractPipeMgrItem}
    p = with_defaults(p)
    bytes = _compress(p, raw)
    return bytes, T(length(raw), length(bytes), p.level, p.block_size)
end

function _compress(p::Union{PipeZIP,PipeXZ}, raw::Vector{UInt8})
    e = new_encoder(p)
    try
        encode_blocks!((_, _) -> nothing, e, raw)        # without a limit: one block
        finish!(e)
        return e.out
    finally
        finalize(e)
    end
end

# An LZ4 frame
function _compress(p::PipeLZ4, raw::Vector{UInt8})
    size = (CodecLz4.max64KB, CodecLz4.max256KB, CodecLz4.max1MB, CodecLz4.max4MB)[p.block_size+1]
    stream = CodecLz4.LZ4FrameCompressorStream(IOBuffer(raw);
        blocksizeid = size, blockmode = CodecLz4.block_linked,
        contentchecksum = true, compressionlevel = LZ4_LEVELS[p.level+1])
    try
        return read(stream)
    finally
        close(stream)
    end
end

function _compress(p::PIPE_RA, raw::Vector{UInt8})
    hdr, count_off, size_off = _ra_header(p)
    io = IOBuffer()
    write(io, hdr)
    index = Tuple{Int,Int}[]
    emit(block, raw_size) = (write(io, block); push!(index, (length(block), raw_size)))
    e = new_encoder(p)
    try
        encode_blocks!(emit, e, raw)
        finish_blocks!(emit, e)
    finally
        finalize(e)
    end
    write(io, _ra_index(index))
    seek(io, count_off); write_i32(io, length(index))
    seek(io, size_off); write_gdspos(io, sum(first, index; init=0))
    return take!(io)
end

# ---------------------------------------------------------------------------
# Writing a random-access stream block by block
# ---------------------------------------------------------------------------

# The v1.1 header with blank block count and size, and the offsets of these two.
function _ra_header(p::PIPE_RA)
    io = IOBuffer()
    write(io, _ra_magic(typeof(p)))
    p isa PipeLZ4RA && write_u8(io, p.level)
    write_u8(io, RA_VERSION_11)
    write_i8(io, -1)                   # the block size: gdsfmt has it only in PIPE_BKSIZE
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

"""
A writer that appends to a random-access stream of a file, holding only one
compressed block in memory (C++ `CdRA_Write`).
"""
mutable struct RA_Write{T<:PIPE_RA}
    blocks::BlockCollection
    id::UInt32                     # the stream written to
    pipe::T                        # with the level and the block size
    encoder::AbstractEncoder
    count_off::Int                 # header offsets to back-patch
    size_off::Int
    buf::Vector{UInt8}             # raw bytes not given to the encoder yet
    index::Vector{Tuple{Int,Int}}  # (cmplen, rawlen) of the blocks written
    raw_size::Int64                # raw bytes appended, including the pending ones
    failed::Bool                   # an error has left the data incomplete
    pos::Int64                     # offset of the next block in the stream
    # the index written by `ra_sync!`, to which the header refers
    saved_pos::Int64
    saved_count::Int               # number of blocks in it
    saved_raw::Int64               # raw bytes in these blocks, -1 if there is no index
end

"""Reset stream `id` to the header of an empty random-access stream."""
function RA_Write(bc::BlockCollection, id::UInt32, pipe::PIPE_RA)
    pipe = with_defaults(pipe)
    hdr, count_off, size_off = _ra_header(pipe)
    write_stream!(bc, id, hdr)
    return RA_Write(bc, id, pipe, new_encoder(pipe), count_off, size_off, UInt8[], Tuple{Int,Int}[],
                    0, false, length(hdr), 0, 0, -1)
end

function _write_ra_block!(w::RA_Write, block::Vector{UInt8}, raw_size::Int)
    _keep_index!(w, length(block))
    patch_stream!(w.blocks, w.id, w.pos, block)
    w.pos += length(block)
    push!(w.index, (length(block), raw_size))
    return nothing
end

# Write the index of the first `count` blocks at the offset `pos`. The header refers to it
# only after it is complete.
function _write_index!(w::RA_Write, pos::Int64, count::Int)
    patch_stream!(w.blocks, w.id, pos, _ra_index(w.index[1:count]))
    io = IOBuffer()
    write_i32(io, count)
    write_gdspos(io, pos - w.size_off - GDS_POS_SIZE)
    patch_stream!(w.blocks, w.id, w.count_off, take!(io))
    return nothing
end

# The index saved by `ra_sync!` is in use until there is another one. If the next `size`
# bytes of data would overwrite it, it is moved first, with some room for more data.
function _keep_index!(w::RA_Write, size::Int)
    len = w.saved_count * SIZE_RA_BLOCK_HEADER
    len > 0 && w.pos + size > w.saved_pos || return nothing
    room = clamp(w.pos, 4096, 1 << 18)
    pos = max(w.pos + size + room + 16 * len, w.saved_pos + len)
    _write_index!(w, pos, w.saved_count)
    w.saved_pos = pos
    return nothing
end

# Compress and write all data appended so far; this completes the last block.
function _finish_blocks!(w::RA_Write)
    emit(block, len) = _write_ra_block!(w, block, len)
    encode_blocks!(emit, w.encoder, w.buf)
    finish_blocks!(emit, w.encoder)
    w.buf = UInt8[]
    return nothing
end

# Call `f` to write data. After an error, e.g. of a full disk, it is not known which data
# were written: nothing can be added then, and the node has the data of the last `ra_sync!`.
function _write_or_fail(f, w::RA_Write)
    w.failed && throw(GDSArrayError("The data are incomplete because of an earlier error in writing"))
    w.failed = true
    r = f()
    w.failed = false
    return r
end

"""Append raw bytes; they are compressed at once, and written block by block."""
ra_write!(w::RA_Write, raw::Vector{UInt8}) = _write_or_fail(() -> _ra_write!(w, raw), w)
function _ra_write!(w::RA_Write, raw::Vector{UInt8})
    data = isempty(w.buf) ? raw : vcat(w.buf, raw)
    n = length(data) ÷ ENCODER_CHUNK * ENCODER_CHUNK
    encode_blocks!((b, len) -> _write_ra_block!(w, b, len), w.encoder, data, 1, n)
    w.buf = data[n+1:end]
    w.raw_size += length(raw)
    return nothing
end

"""
Make the data appended so far readable from the stream, even if `ra_close!` is never
called; more data can be appended afterwards (C++ `SyncData`). Returns the pipe, or
`nothing` if there are no new data.
"""
function ra_sync!(w::RA_Write{T}) where {T}
    _write_or_fail(w) do
        w.raw_size == w.saved_raw && return nothing
        _finish_blocks!(w)
        pos, count = w.pos, length(w.index)
        # the index saved last time is in use until the new one is complete
        stop = w.saved_pos + w.saved_count * SIZE_RA_BLOCK_HEADER
        if pos < stop && w.saved_pos < pos + count * SIZE_RA_BLOCK_HEADER
            pos = stop
        end
        _write_index!(w, pos, count)
        w.saved_pos, w.saved_count, w.saved_raw = pos, count, w.raw_size
        return T(w.raw_size, w.pos, w.pipe.level, w.pipe.block_size)
    end
end

"""Write the last block and the block index, complete the header, return the pipe."""
function ra_close!(w::RA_Write{T}) where {T}
    _write_or_fail(w) do
        _finish_blocks!(w)
        finalize(w.encoder)
        count = length(w.index)
        len = count * SIZE_RA_BLOCK_HEADER
        if w.saved_raw < 0 || w.saved_pos != w.pos || w.saved_count != count
            _keep_index!(w, len)
            _write_index!(w, w.pos, count)
        end
        truncate_stream!(w.blocks, w.id, w.pos + len)       # nothing is stored after the index
        return T(w.raw_size, w.pos + len, w.pipe.level, w.pipe.block_size)
    end
end
