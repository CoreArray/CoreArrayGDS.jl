# Network GDS files: open a .gds directly from a URL via HTTP range requests,
# fetching only the bytes that are read — never downloading the whole file. This
# is the analogue of gdsfmt's CdCallbackStream / gdscloud: because CoreArrayGDS is
# already seek-based, a URL-backed seekable IO is all that's needed.
#
# Built-in handlers cover http:// and https:// (which also serve presigned
# S3 / GCS / Azure URLs). Other schemes (s3://, gs://, az://) can be plugged in
# with `register_url_handler`, returning a seekable read-only IO (e.g. a
# CloudStream over a signed HTTPS URL, or a cloud-SDK-backed stream).

import Downloads

"""
A read-only, seekable `IO` backed by HTTP(S) range requests. Reads are served
from an aligned, fixed-size **chunk cache** with LRU eviction, so the GDS tree
scan (which bounces between header blocks at the file head and the directory near
the tail) and clustered sub-block reads coalesce into few requests and reuse
recently-fetched regions. Whole-node reads larger than the cache bypass it as a
single range request.
"""
mutable struct CloudStream <: IO
    url::String
    headers::Vector{Pair{String,String}}
    size::Int64
    pos::Int64
    chunk::Int                          # aligned chunk size
    maxchunks::Int                      # LRU capacity (chunk * maxchunks = cache cap)
    cache::Dict{Int64,Vector{UInt8}}    # chunk index -> bytes
    order::Vector{Int64}                # LRU order, most-recent at the end
end

function CloudStream(url::AbstractString; headers=Pair{String,String}[],
                      chunk::Int = 1 << 18, maxchunks::Int = 32)
    h = Pair{String,String}[k => v for (k, v) in headers]
    sz = _remote_size(String(url), h)
    return CloudStream(String(url), h, sz, 0, chunk, maxchunks,
                        Dict{Int64,Vector{UInt8}}(), Int64[])
end

# --- HTTP helpers ---

function _http_range(url, headers, lo::Integer, hi::Integer)
    buf = IOBuffer()
    hdrs = vcat(headers, ["Range" => "bytes=$lo-$hi"])
    r = Downloads.request(url; method = "GET", headers = hdrs, output = buf)
    r.status == 206 || r.status == 200 ||
        throw(GDSFileError("HTTP $(r.status) requesting bytes $lo-$hi of $url"))
    (r.status == 200 && lo > 0) &&
        throw(GDSFileError("remote server ignored Range (HTTP 200); it must support byte ranges"))
    return take!(buf)
end

function _remote_size(url, headers)
    try
        r = Downloads.request(url; method = "HEAD", headers = headers)
        for (k, v) in r.headers
            lowercase(k) == "content-length" && return parse(Int64, v)
        end
    catch
    end
    # fallback: a 1-byte range, read the total from Content-Range "bytes 0-0/SIZE"
    buf = IOBuffer()
    r = Downloads.request(url; method = "GET", headers = vcat(headers, ["Range" => "bytes=0-0"]),
                          output = buf)
    for (k, v) in r.headers
        if lowercase(k) == "content-range"
            m = match(r"/(\d+)\s*$", v)
            m !== nothing && return parse(Int64, m.captures[1])
        end
    end
    throw(GDSFileError("cannot determine the size of remote GDS file $url (no Content-Length/Range)"))
end

# --- chunk cache (aligned, LRU) ---

function _fetch_chunk!(rs::CloudStream, ci::Int64)
    data = get(rs.cache, ci, nothing)
    if data !== nothing
        i = findfirst(==(ci), rs.order)         # touch -> most recent
        i !== nothing && deleteat!(rs.order, i)
        push!(rs.order, ci)
        return data
    end
    lo = ci * rs.chunk
    lo < rs.size || throw(GDSFileError("read past end of remote GDS stream"))
    hi = Int64(min(lo + rs.chunk, rs.size)) - 1
    data = _http_range(rs.url, rs.headers, lo, hi)
    rs.cache[ci] = data
    push!(rs.order, ci)
    while length(rs.order) > rs.maxchunks
        delete!(rs.cache, popfirst!(rs.order))
    end
    return data
end

# Copy `n` bytes starting at file offset `lo` into `dest`, serving from the chunk
# cache. Reads too large to fit the cache go straight through as one range.
function _read_into!(rs::CloudStream, dest::Ptr{UInt8}, lo::Int64, n::Int)
    (lo + n) <= rs.size || throw(GDSFileError("read past end of remote GDS stream"))
    if n > (rs.maxchunks - 1) * rs.chunk
        data = _http_range(rs.url, rs.headers, lo, lo + n - 1)
        GC.@preserve data unsafe_copyto!(dest, pointer(data), n)
        return
    end
    done = 0
    while done < n
        ci = div(lo + done, rs.chunk)
        data = _fetch_chunk!(rs, ci)
        off = Int((lo + done) - ci * rs.chunk)
        take = min(length(data) - off, n - done)
        take > 0 || throw(GDSFileError("short read from remote stream"))
        GC.@preserve data unsafe_copyto!(dest + done, pointer(data, off + 1), take)
        done += take
    end
    return
end

# --- IO interface (only seek/read needed; never written) ---

Base.position(rs::CloudStream) = rs.pos
Base.seek(rs::CloudStream, n::Integer) = (rs.pos = Int64(n); rs)
Base.skip(rs::CloudStream, n::Integer) = (rs.pos += Int64(n); rs)
Base.eof(rs::CloudStream) = rs.pos >= rs.size
Base.isopen(::CloudStream) = true
Base.close(::CloudStream) = nothing
Base.bytesavailable(rs::CloudStream) = Int(max(Int64(0), rs.size - rs.pos))

function Base.read(rs::CloudStream, ::Type{UInt8})
    rs.pos < rs.size || throw(EOFError())
    ci = div(rs.pos, rs.chunk)
    data = _fetch_chunk!(rs, ci)
    b = @inbounds data[Int(rs.pos - ci * rs.chunk) + 1]
    rs.pos += 1
    return b
end

function Base.unsafe_read(rs::CloudStream, p::Ptr{UInt8}, n::UInt)
    n == 0 && return nothing
    _read_into!(rs, p, rs.pos, Int(n))
    rs.pos += Int(n)
    return nothing
end

# --- URL scheme handler registry ---

const _URL_HANDLERS = Dict{String,Function}()

"""
    register_url_handler(scheme, fn)

Register a handler for a URL `scheme` (e.g. `"s3"`). `fn(url) -> IO` must return a
read-only, seekable `IO` for the file. http/https are built in; use this to add
schemes like `s3://`, `gs://`, `az://` (e.g. by presigning to an HTTPS URL and
returning `CloudStream(presigned)`, or via a cloud SDK).
"""
register_url_handler(scheme::AbstractString, fn) = (_URL_HANDLERS[lowercase(scheme)] = fn; nothing)

function _url_scheme(s::AbstractString)
    m = match(r"^([A-Za-z][A-Za-z0-9+.\-]*)://", s)
    m === nothing ? nothing : lowercase(m.captures[1])
end

function _open_url(url::AbstractString)
    sch = _url_scheme(url)
    h = get(_URL_HANDLERS, sch, nothing)
    h !== nothing && return h(url)
    (sch == "http" || sch == "https") && return CloudStream(url)
    throw(GDSFileError("no handler for '$(sch)://' URLs; register one with register_url_handler"))
end

_io_total_size(io::CloudStream) = io.size
function _io_total_size(io::IO)
    p = position(io); seekend(io); s = position(io); seek(io, p); return Int64(s)
end

"""Open the block container of a GDS file at a URL, read-only."""
function open_blocks_url(url::AbstractString; allow_error::Bool=false)
    io = _open_url(url)
    return load_blocks(io, url, _io_total_size(io); allow_error)
end
