# Changing a GDS file: adding, deleting, renaming, moving and copying nodes, and
# writing data and attributes.
#
# Data are written to the streams of the file at once. Metadata go through
# `set_changed!`, which saves just the changed node — never the whole file.

# ---------------------------------------------------------------------------
# Checks
# ---------------------------------------------------------------------------

"""Throw unless the node (or file) `n` can be changed by the function `fn`."""
function check_writable(n::AbstractGDSObj, fn::AbstractString)
    n.blocks.readonly &&
        throw(GDSFileError("$fn requires a file opened with readonly=false"))
    n isa GDSRoot || n.parent !== nothing ||
        throw(GDSObjError("$fn: the node '$(n.name)' has been deleted"))
    return nothing
end

_folder(f::GDSFile) = f.root
_folder(n::ANY_FOLDER) = n
_folder(n::AbstractGDSObj) = throw(GDSObjError("'$(full_name(n))' is not a folder"))

function _array(n::AbstractGDSObj, fn::AbstractString)
    check_writable(n, fn)
    n isa AbstractGDSArray || throw(GDSObjError("$fn: '$(full_name(n))' is not an array"))
    return n
end

# gdsfmt does not allow two nodes of the same name in a folder
function _check_name(folder::ANY_FOLDER, name::AbstractString)
    isempty(name) && throw(GDSObjError("The name of a node cannot be empty"))
    any(c -> c.name == name, folder.children) &&
        throw(GDSObjError("The GDS node '$name' exists in '$(full_name(folder))'"))
    return String(name)
end

_as_array(val) = val isa AbstractArray ? val : [val]

# The length of a dimension is a 32-bit integer in the file. This is checked before
# anything is written: saving the node would fail after its data are changed.
const MAX_DIM = typemax(Int32)
function _check_dim(dim, fn::AbstractString)
    isempty(dim) && throw(GDSArrayError("$fn: an array should have at least one dimension"))
    all(d -> 0 <= d <= MAX_DIM, dim) || throw(GDSArrayError(
        "$fn: the length of a dimension should be from 0 to $MAX_DIM, not $(join(dim, "x"))"))
    return nothing
end

# ---------------------------------------------------------------------------
# Adding nodes
# ---------------------------------------------------------------------------

# Put a new node into the folder and save both.
function _insert!(folder::ANY_FOLDER, n::AbstractGDSObj)
    n.parent = folder
    push!(folder.children, n)
    set_changed!(n)
    set_changed!(folder)
    return n
end

"""
    addfolder_gdsn(parent, name) -> GDSFolder

Add a folder under `parent`, a file or a folder node.
"""
function addfolder_gdsn(parent::Union{GDSFile,AbstractGDSObj}, name::AbstractString)
    folder = _folder(parent)
    check_writable(folder, "addfolder_gdsn")
    name = _check_name(folder, name)
    return _insert!(folder, GDSFolder(; name, flag = FLAG_TYPE_FOLDER, blocks = folder.blocks))
end

"""
    add_gdsn(parent, name, val; storage="", compress="") -> node

Add an array node holding `val` (a Julia array or scalar) under `parent`, a file
or a folder node. `storage` gives the type on disk, e.g. "int8", "bit2" or
"sp.int32"; by default it is inferred from `eltype(val)`.

`compress` selects a compression: "ZIP", "ZIP_RA", "LZMA", "LZMA_RA", "LZ4" or
"LZ4_RA", which can be followed by a level and, except for "ZIP" and "LZMA", by a block
size, e.g. "LZMA_RA.max", "ZIP_RA:1M" or "LZ4_RA.fast:64K". The levels are "min", "fast",
"def" (the default, "hc" for LZ4), "max" and, for LZMA only, "ultra" and "ultra_max". The
size of the `_RA` blocks, from "16K" to "8M" (default "256K"), is that after compression;
the ones of "LZ4" are "64K", "256K", "1M" and "4M".
"""
function add_gdsn(parent::Union{GDSFile,AbstractGDSObj}, name::AbstractString, val;
                  storage::AbstractString="", compress::AbstractString="")
    folder = _folder(parent)
    check_writable(folder, "add_gdsn")
    name = _check_name(folder, name)
    A = _as_array(val)
    _check_dim(size(A), "add_gdsn")
    T = storage_type(A, storage)
    pipe = resolve_compress(compress)
    n = T(; name, flag = FLAG_TYPE_CLASS, blocks = folder.blocks)
    set_data!(n, A, pipe)
    return _insert!(folder, n)
end

"""
    addfile_gdsn(parent, name, filename; compress="") -> GDSStreamContainer

Store the contents of `filename` in a node (the inverse of
[`getfile_gdsn`](@ref)). See [`add_gdsn`](@ref) for `compress`.
"""
function addfile_gdsn(parent::Union{GDSFile,AbstractGDSObj}, name::AbstractString,
                      filename::AbstractString; compress::AbstractString = "")
    folder = _folder(parent)
    check_writable(folder, "addfile_gdsn")
    name = _check_name(folder, name)
    bytes, pipe = compress_data(resolve_compress(compress), read(filename))
    data_id = new_stream!(folder.blocks, bytes)
    return _insert!(folder, GDSStreamContainer(; name, flag = FLAG_TYPE_STREAM,
                                               blocks = folder.blocks, pipe, data_id))
end

"""Write the contents of a file node to `filename` (inverse of [`addfile_gdsn`](@ref))."""
function getfile_gdsn(obj::AbstractGDSObj, filename::AbstractString)
    obj isa GDSStreamContainer ||
        throw(GDSObjError("getfile_gdsn: '$(full_name(obj))' is not a file node"))
    bytes = _file_bytes(obj)
    open(io -> write_bytes(io, bytes), filename, "w")
    return filename
end

_file_bytes(n::GDSStreamContainer) =
    n.data_id == 0 ? UInt8[] : decompress(n.pipe, stream_bytes(n.blocks, n.data_id))

# ---------------------------------------------------------------------------
# Data
# ---------------------------------------------------------------------------

"""
Encode `A` and write it as the whole content of the array node `n`, compressed as
`pipe` says (`nothing` = not compressed). This also replaces the checkpoints for
random access, which do not describe the new data.
"""
function set_data!(n::AbstractGDSArray, A::AbstractArray, pipe)
    bytes, index = encode!(n, A)
    bytes, pipe = compress_data(pipe, bytes)
    n.data_id == 0 && (n.data_id = reserve_id!(n.blocks))
    write_stream!(n.blocks, n.data_id, bytes)
    if index === nothing
        n.index_id == 0 || delete_stream!(n.blocks, n.index_id)
        n.index_id = 0
    else
        n.index_id == 0 && (n.index_id = reserve_id!(n.blocks))
        write_stream!(n.blocks, n.index_id, index)
    end
    n.index = nothing
    n.pipe = pipe
    n.dim = collect(Int, size(A))
    n.writer === nothing || finalize(n.writer.encoder)   # LZMA can hold a lot of memory
    n.writer = nothing
    return n
end

"""Overwrite a node's data with `val` (same storage class and compression)."""
function write_gdsn(obj::AbstractGDSObj, val)
    n = _array(obj, "write_gdsn")
    A = _as_array(val)
    _check_dim(size(A), "write_gdsn")
    set_changed!(set_data!(n, A, n.pipe))
    return obj
end

"""
Change the compression of an array or a file node (`""` for none, or an option as in
[`add_gdsn`](@ref)); the data are written again. A node in write mode (see
[`append_gdsn`](@ref)) is completed first.
"""
function compression_gdsn(obj::AbstractGDSObj, compress::AbstractString = "")
    pipe = resolve_compress(compress)
    if obj isa GDSStreamContainer
        check_writable(obj, "compression_gdsn")
        bytes, pipe = compress_data(pipe, _file_bytes(obj))
        obj.data_id == 0 && (obj.data_id = reserve_id!(obj.blocks))
        write_stream!(obj.blocks, obj.data_id, bytes)
        obj.pipe = pipe
    else
        n = _array(obj, "compression_gdsn")
        readmode_gdsn(n)
        set_data!(n, read_gdsn(n), pipe)
    end
    set_changed!(obj)
    return obj
end

"""Permute (transpose) a node's dimensions by `dimidx` (re-encodes the data)."""
function permdim_gdsn(obj::AbstractGDSObj, dimidx)
    n = _array(obj, "permdim_gdsn")
    set_changed!(set_data!(n, permutedims(read_gdsn(n), collect(Int, dimidx)), n.pipe))
    return obj
end

"""Reshape a node to `valdim` (same number of elements; metadata-only, no data move)."""
function setdim_gdsn(obj::AbstractGDSObj, valdim)
    n = _array(obj, "setdim_gdsn")
    dim = collect(Int, valdim)
    _check_dim(dim, "setdim_gdsn")
    prod(big, dim) == prod(n.dim) || throw(GDSArrayError(        # it can exceed 64 bits
        "setdim_gdsn: new dims must hold the same number of elements ($(prod(n.dim)))"))
    n.dim = dim
    set_changed!(n)
    return obj
end

"""
    assign_gdsn(dest, src)

Replace the data of the array node `dest` by the data of `src`. `dest` keeps its
storage type and compression; the values are converted.
"""
function assign_gdsn(dest::AbstractGDSObj, src::AbstractGDSObj)
    n = _array(dest, "assign_gdsn")
    set_changed!(set_data!(n, read_gdsn(src), n.pipe))
    return dest
end

# ---------------------------------------------------------------------------
# Appending
# ---------------------------------------------------------------------------

"""
    append_gdsn(node, val)

Append `val` to an array node along its last (extendable) dimension. `val` must
hold a whole number of slices (its length divides the product of the other
dimensions).

A dense numeric node with `_RA` compression that is still empty is built block by
block, without holding the data in memory: it is then in write mode and cannot be
read until [`readmode_gdsn`](@ref). [`sync_gds`](@ref) saves the data appended so far.
"""
function append_gdsn(obj::AbstractGDSObj, val)
    n = _array(obj, "append_gdsn")
    isempty(n.dim) && throw(GDSArrayError("append_gdsn: cannot append to a scalar node"))
    A = _as_array(val)
    inner = n.dim[1:end-1]
    length(A) % prod(inner) == 0 || throw(GDSArrayError("append_gdsn: length " *
        "$(length(A)) is not a multiple of the slice size $(prod(inner))"))
    # the elements appended in write mode are not in `n.dim` yet
    count = n.writer === nothing ? prod(n.dim) : n.writer.raw_size * 8 ÷ bits_of(n)
    (count + length(A)) ÷ prod(inner) <= MAX_DIM || throw(GDSArrayError(
        "append_gdsn: the length of the last dimension should not be greater than $MAX_DIM"))
    # Appending to a node with data goes through read + recompress instead, so
    # that unload_gdsn cannot lose data that were complete before.
    if n isa GDSArray && n.pipe isa PIPE_RA && (n.writer !== nothing || prod(n.dim) == 0)
        n.writer === nothing && (n.writer = RA_Write(n.blocks, n.data_id, n.pipe))
        ra_write!(n.writer, encode!(n, A)[1])
        return obj
    end
    new = vcat(vec(read_gdsn(n)), vec(A))
    last_dim = length(new) ÷ prod(inner)
    set_changed!(set_data!(n, reshape(new, inner..., last_dim), n.pipe))
    return obj
end

"""
    readmode_gdsn(node)

Complete a node in write mode (see [`append_gdsn`](@ref)) so that it can be read:
write the last block and the random-access index, and update the dimensions. Does
nothing if the node is not in write mode.
"""
function readmode_gdsn(obj::AbstractGDSObj)
    (obj isa AbstractGDSArray && obj.writer !== nothing) || return obj
    pipe = ra_close!(obj.writer)
    obj.writer = nothing
    _set_written!(obj, pipe)
    return obj
end

# Save the data appended so far to a node in write mode, which can be continued. The
# metadata of the node in the file always describe the data saved by the last call.
function sync_writer!(n::AbstractGDSObj)
    (n isa AbstractGDSArray && n.writer !== nothing) || return nothing
    pipe = ra_sync!(n.writer)
    pipe === nothing || _set_written!(n, pipe)
    return nothing
end

function _set_written!(n::AbstractGDSArray, pipe)
    n.pipe = pipe
    count = pipe.raw_size * 8 ÷ bits_of(n)
    inner = prod(n.dim[1:end-1])
    n.dim[end] = inner == 0 ? 0 : count ÷ inner
    set_changed!(n)
    return nothing
end

"""
    unload_gdsn(node)

Release the memory held for a node and its descendants: the block decompressed last
and the table of positions in variable-length data, which are read again when needed.
The data of a node in write mode (see [`append_gdsn`](@ref)) are discarded, which leaves
the node empty.
"""
function unload_gdsn(obj::AbstractGDSObj)
    foreach(unload_gdsn, children(obj))
    drop_index!(obj)
    if obj isa AbstractGDSArray && obj.writer !== nothing
        empty = Array{read_type(obj)}(undef, obj.dim[1:end-1]..., 0)
        set_changed!(set_data!(obj, empty, obj.pipe))
    end
    return nothing
end

# ---------------------------------------------------------------------------
# Attributes and names
# ---------------------------------------------------------------------------

function _check_known(n::AbstractGDSObj)
    n isa GDSUnknown && namespace_bytes(n)               # throws
    return nothing
end

"""
    put_attr_gdsn(node, name, val)

Set an attribute of a node; the value of an existing attribute is replaced.
"""
function put_attr_gdsn(obj::AbstractGDSObj, name::AbstractString, val)
    check_writable(obj, "put_attr_gdsn")
    _check_known(obj)
    write_cdany(IOBuffer(), val)                         # throws if not supported
    obj.attr[name] = val
    set_changed!(obj)
    return obj
end

"""
    delete_attr_gdsn(node, name)

Remove the attribute `name` from a node.
"""
function delete_attr_gdsn(obj::AbstractGDSObj, name::AbstractString)
    check_writable(obj, "delete_attr_gdsn")
    _check_known(obj)
    haskey(obj.attr, name) || throw(GDSObjError("No attribute named '$name'"))
    delete!(obj.attr, name)
    set_changed!(obj)
    return obj
end

"""
    rename_gdsn(node, newname)

Rename a node.
"""
function rename_gdsn(obj::AbstractGDSObj, newname::AbstractString)
    check_writable(obj, "rename_gdsn")
    obj isa GDSRoot && throw(GDSObjError("Cannot rename the root folder"))
    newname == obj.name && return obj
    obj.name = _check_name(obj.parent, newname)
    set_changed!(obj.parent)                             # names are kept by the folder
    return obj
end

# ---------------------------------------------------------------------------
# Deleting, moving and copying nodes
# ---------------------------------------------------------------------------

"""
    delete_gdsn(node)

Delete a node, and all nodes in it. Its space in the file is reused by new data;
[`cleanup_gds`](@ref) reduces the file size.
"""
function delete_gdsn(obj::AbstractGDSObj)
    check_writable(obj, "delete_gdsn")
    obj isa GDSRoot && throw(GDSObjError("Cannot delete the root folder"))
    folder = obj.parent
    filter!(c -> c !== obj, folder.children)
    set_changed!(folder)                                 # no entry for freed streams
    _free!(obj)
    return nothing
end

_streams(n::AbstractGDSArray) = (n.index_id, n.data_id, n.ns_id)
_streams(n::GDSUnknown) = (n.index_id, n.data_id, n.ns_id)
_streams(n::GDSStreamContainer) = (n.data_id, n.ns_id)
_streams(n::AbstractGDSObj) = (n.ns_id,)

function _free!(n::AbstractGDSObj)
    foreach(_free!, children(n))
    for id in _streams(n)
        id == 0 || delete_stream!(n.blocks, id)
    end
    n.parent = nothing
    return nothing
end

"""
    moveto_gdsn(node, loc; relpos="after")

Relocate `node` relative to another node `loc` of the same file: `relpos` is
`"after"`, `"before"` (beside `loc`) or `"into"` (into the folder `loc`). Only
directory entries are rewritten — the node's data is not moved.
"""
function moveto_gdsn(node::AbstractGDSObj, loc::AbstractGDSObj; relpos::AbstractString = "after")
    check_writable(node, "moveto_gdsn")
    node isa GDSRoot && throw(GDSObjError("Cannot move the root folder"))
    node.blocks === loc.blocks ||
        throw(GDSObjError("moveto_gdsn: the two nodes are in different files"))
    relpos in ("after", "before", "into") ||
        throw(GDSObjError("relpos must be \"before\", \"after\" or \"into\""))
    node === loc && return node
    from = node.parent
    to = relpos == "into" ? _folder(loc) : loc.parent
    to === nothing && throw(GDSObjError("Cannot move a node beside the root folder"))
    p = to
    while p !== nothing
        p === node && throw(GDSObjError("Cannot move a folder into itself"))
        p = p.parent
    end
    from === to || _check_name(to, node.name)

    filter!(c -> c !== node, from.children)
    if relpos == "into"
        push!(to.children, node)
    else
        i = findfirst(c -> c === loc, to.children)
        insert!(to.children, relpos == "after" ? i + 1 : i, node)
    end
    node.parent = to
    set_changed!(to)                                     # first, so it is never lost
    from === to || set_changed!(from)
    return node
end

"""Copy a node and all nodes in it to the root folder of the file `dest`, verbatim."""
function copyto_gdsn(node::AbstractGDSObj, dest::GDSFile)
    check_writable(dest.root, "copyto_gdsn")
    node isa GDSRoot && throw(GDSObjError("copyto_gdsn: cannot copy the root folder"))
    _check_name(dest.root, node.name)
    _check_copy(node)
    _insert!(dest.root, _copy_node(node, dest.blocks))
    return nothing
end

function _check_copy(n::AbstractGDSObj)
    foreach(_check_copy, children(n))
    _check_known(n)
    n isa AbstractGDSArray && n.writer !== nothing && check_readable(n)     # throws
    return nothing
end

_copy_stream(from::BlockCollection, id::UInt32, to::BlockCollection) =
    id == 0 ? UInt32(0) : new_stream!(to, stream_bytes(from, id))

# Copy a node with its data streams; the caller saves its metadata.
function _copy_node(n::T, bc::BlockCollection) where {T<:AbstractGDSObj}
    skip_fields = (:blocks, :ns_id, :parent, :changed, :attr, :children, :data_id,
                   :index_id, :writer, :index)
    same = (f => getfield(n, f) for f in fieldnames(T) if !(f in skip_fields))
    new = T(; blocks = bc, attr = copy(n.attr), same...)
    if new isa AbstractGDSObjPipe
        new.data_id = _copy_stream(n.blocks, n.data_id, bc)
    end
    if new isa AbstractGDSArray
        new.index_id = _copy_stream(n.blocks, n.index_id, bc)
        new.dim = copy(n.dim)
    end
    for c in children(n)
        child = _copy_node(c, bc)
        child.parent = new
        push!(new.children, child)
        set_changed!(child)
    end
    return new
end
