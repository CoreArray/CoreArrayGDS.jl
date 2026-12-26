# Functions built on the main API: diagnostics, applying a function over an array,
# checksums and summaries.

# ===========================================================================
# Diagnostics
# ===========================================================================

function _diag(bc::BlockCollection)
    used = sum(s.logical_size for s in values(bc.streams); init = Int64(0))
    freeb = sum(b.total_span for b in bc.unused; init = Int64(0))
    return (filename = bc.path, file_size = bc.streamsize,
            num_stream = length(bc.streams), used_bytes = used,
            num_free_block = length(bc.unused), free_bytes = freeb)
end

"""
    diagnosis_gds(file) -> NamedTuple

Report the physical block structure of a GDS file: number of streams, used
bytes, and free (reclaimable) blocks. Accepts a filename or an open file.
"""
diagnosis_gds(f::GDSFile) = _diag(f.blocks)
function diagnosis_gds(filename::AbstractString)
    bc = open_blocks(filename; readonly = true)
    try
        return _diag(bc)
    finally
        close_blocks(bc)
    end
end

"""Configuration of the CoreArrayGDS GDS system (cores, compressors, versions)."""
system_gds() = (
    num_logical_core   = Sys.CPU_THREADS,
    compression_method = ["ZIP", "ZIP_RA", "LZMA", "LZMA_RA", "LZ4", "LZ4_RA"],
    word_size          = Sys.WORD_SIZE,
    julia_version      = string(VERSION),
)

"""Paths of currently-open GDS files."""
showfile_gds() = @lock _OPEN_FILES_LOCK copy(_OPEN_FILES)

# ===========================================================================
# apply_gdsn — apply a function over an array margin (memory-streaming)
# ===========================================================================

# Whether the slices of a margin can be read one by one: they are contiguous in
# the last dimension
_apply_streamable(n::AbstractGDSArray, margin::Int) =
    margin == length(n.dim) && _can_range_read(n)

function _check_margin(n::AbstractGDSObj, margin::Integer)
    check_readable(n)
    1 <= margin <= length(n.dim) ||
        throw(GDSArrayError("margin $margin out of range 1:$(length(n.dim))"))
    return Int(margin)
end

# Apply FUN over margin indices `idxs` (in order), returning a Vector of results.
function _apply_collect(n::AbstractGDSArray, margin::Int, FUN, idxs::AbstractUnitRange,
                        withidx::Bool)
    res = Any[]
    call = (i, slice) -> push!(res, withidx ? FUN(i, slice) : FUN(slice))
    if _apply_streamable(n, margin)
        inner = n.dim[1:end-1]
        len = prod(inner)
        span = span_reader(n)
        nbit = n isa GDSRLEArray ? 64 : bits_of(n)
        step = max(1, 32_000_000 ÷ max(len * nbit, 1))            # about 4 MB at a time
        for i0 in first(idxs):step:last(idxs)
            k = min(step, last(idxs) - i0 + 1)
            flat = span((i0 - 1) * len, k * len)
            for j in 0:k-1
                slice = flat[j*len+1:(j+1)*len]
                call(i0 + j, length(inner) <= 1 ? slice : reshape(slice, inner...))
            end
        end
    else
        A = read_gdsn(n)
        for i in idxs
            call(i, copy(selectdim(A, margin, i)))
        end
    end
    return res
end

_finalize_apply(res, as_is) =
    as_is == "none"    ? nothing :
    as_is == "double"  ? Float64.(res) :
    as_is == "integer" ? Int.(res) : res

"""
    apply_gdsn(node, margin, FUN; as_is="list", var_index="none") -> results

Apply `FUN` over a margin of an array node — the equivalent of R's `apply.gdsn`.
For each index `i` along dimension `margin`, `FUN` is called with the
corresponding slice (`selectdim(A, margin, i)`). When `margin` is the last
dimension and the elements have a fixed width (numbers, bit-packed integers,
packed reals, fixed-length strings) or are run-length encoded, optionally
`*_ra`-compressed, slices are read in small groups, so the whole array is never
held in memory; otherwise the array is read once and iterated.

`as_is` collects the results: `"list"` (a `Vector`), `"none"` (discard, return
`nothing`), `"double"` or `"integer"` (a typed vector of scalar results).
`var_index="relative"`/`"absolute"` passes the slice index as `FUN`'s first
argument. See also [`clusterapply_gdsn`](@ref) for the parallel version.
"""
function apply_gdsn(node::AbstractGDSObj, margin::Integer, FUN;
                    as_is::AbstractString = "list", var_index::AbstractString = "none")
    m = _check_margin(node, margin)
    res = _apply_collect(node, m, FUN, 1:node.dim[m], var_index != "none")
    return _finalize_apply(res, as_is)
end

# Split 1:n into `k` contiguous, near-equal ranges.
function _split_indices(n::Int, k::Int)
    k = clamp(k, 1, max(n, 1))
    base, rem = divrem(n, k)
    ranges = UnitRange{Int}[]; lo = 1
    for j in 1:k
        len = base + (j <= rem ? 1 : 0)
        len == 0 && continue
        push!(ranges, lo : lo + len - 1); lo += len
    end
    return ranges
end

"""
    clusterapply_gdsn(node, margin, FUN; as_is="list", var_index="none", njobs=Threads.nthreads())

Parallel [`apply_gdsn`](@ref) — the equivalent of R's `clusterApply.gdsn`, using
Julia's threads. The margin is split into `njobs` contiguous ranges processed
concurrently; each task opens the file by itself (so seeks don't clash) and
applies `FUN` to its slices. Results are combined in margin order. Run Julia with
`-t N` (or `JULIA_NUM_THREADS`) to use `N` threads.

`FUN` must be thread-safe (a pure function). The work is done in parallel where
[`apply_gdsn`](@ref) reads slices in small groups, for a file opened read-only;
other cases fall back to a single thread.
"""
function clusterapply_gdsn(node::AbstractGDSObj, margin::Integer, FUN;
                           as_is::AbstractString = "list", var_index::AbstractString = "none",
                           njobs::Integer = Threads.nthreads())
    m = _check_margin(node, margin)
    n = node.dim[m]
    if !node.blocks.readonly || !_apply_streamable(node, m) ||
       njobs <= 1 || Threads.nthreads() <= 1 || n < 2
        return apply_gdsn(node, margin, FUN; as_is, var_index)
    end
    filename = node.blocks.path
    path = full_name(node)
    ranges = _split_indices(n, Int(njobs))
    parts = Vector{Vector{Any}}(undef, length(ranges))
    @sync for (j, rng) in enumerate(ranges)
        Threads.@spawn begin
            f = open_gds(filename; allow_error=true)    # own read handle per task
            try
                parts[j] = _apply_collect(index_gdsn(f, path), m, FUN, rng, var_index != "none")
            finally
                close_gds(f)
            end
        end
    end
    return _finalize_apply(reduce(vcat, parts; init = Any[]), as_is)
end

# ===========================================================================
# digest / summarize / is.element
# ===========================================================================

import MD5, SHA

# Hash the bytes in the streams of a node, as digest.gdsn(, action="none") does in R
# (GetOwnBlockStream): the data, compressed or not, and then the checkpoints for
# random access, which only some types have. These are the literal on-disk bytes, so
# the digest is identical to R's for the same file.
function _digest_bytes(algo::AbstractString, data::Vector{UInt8})
    a = lowercase(algo)
    a == "md5"    && return bytes2hex(MD5.md5(data))
    a == "sha1"   && return bytes2hex(SHA.sha1(data))
    a == "sha256" && return bytes2hex(SHA.sha256(data))
    a == "sha384" && return bytes2hex(SHA.sha384(data))
    a == "sha512" && return bytes2hex(SHA.sha512(data))
    throw(GDSObjError("digest_gdsn: unknown algo '$algo' (md5/sha1/sha256/sha384/sha512)"))
end

"""
    digest_gdsn(node, algo="md5") -> String

Hexadecimal hash digest of a node's raw on-disk data, matching R's
`digest.gdsn(node, algo, action="none")` byte-for-byte (it hashes the same
on-disk streams: the data and, for types like strings, the table for random
access). `algo` is one of `"md5"`, `"sha1"`, `"sha256"`, `"sha384"`, `"sha512"`.
Use this to compare data integrity across platforms.
"""
function digest_gdsn(obj::AbstractGDSObj, algo::AbstractString = "md5")
    obj isa AbstractGDSObjPipe && obj.data_id != 0 ||
        throw(GDSObjError("digest_gdsn: '$(full_name(obj))' has no data field"))
    bytes = stream_bytes(obj.blocks, obj.data_id)
    if obj isa AbstractGDSArray && has_stream(obj.blocks, obj.index_id)
        append!(bytes, stream_bytes(obj.blocks, obj.index_id))
    end
    return _digest_bytes(algo, bytes)
end

"""
    summarize_gdsn(node) -> NamedTuple

Summary statistics of a numeric node: `(min, max, num_na, mean, n)`. `num_na`
counts non-finite (`NaN`) values, which are excluded from `min`/`max`/`mean`.
"""
function summarize_gdsn(obj::AbstractGDSObj)
    flat = vec(read_gdsn(obj))
    n = length(flat)
    if eltype(flat) <: AbstractFloat
        fin = filter(isfinite, flat)
        nna = n - length(fin)
        return (min = isempty(fin) ? NaN : minimum(fin),
                max = isempty(fin) ? NaN : maximum(fin),
                num_na = nna,
                mean = isempty(fin) ? NaN : sum(fin) / length(fin),
                n = n)
    else
        return (min = minimum(flat), max = maximum(flat), num_na = 0,
                mean = sum(Float64.(flat)) / n, n = n)
    end
end

"""
    is_element_gdsn(node, set) -> Array{Bool}

Element-wise test of whether each value of a node is in `set` (R's
`is.element.gdsn`). The result has the node's shape.
"""
is_element_gdsn(obj::AbstractGDSObj, set) = in.(read_gdsn(obj), Ref(Set(set)))
