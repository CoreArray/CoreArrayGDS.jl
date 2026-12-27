# The main public API: files, navigation and description of nodes. The names
# follow the R package gdsfmt, e.g. `open_gds` for `openfn.gds` and `ls_gdsn` for
# `ls.gdsn`.

import Printf: @sprintf

# ---------------------------------------------------------------------------
# Files
# ---------------------------------------------------------------------------

"""
    open_gds(filename, readonly=true; allow_error=false) -> GDSFile

Open a GDS file and load its node tree. The data are accessed through seeks and
never loaded whole, so a single node can be read from a file far larger than
memory. With `readonly=false`, the nodes can be changed: each change is written
to the file at once, without rewriting the rest of the file.

`filename` may also be a URL (`http://`, `https://`, or any scheme registered
with [`register_url_handler`](@ref), e.g. `s3://`, `gs://`, `az://`); the file is
then read over HTTP range requests, fetching only the bytes that are read.
Network files are always read-only.

A file that is damaged, e.g. not copied completely or not closed because of a crash, can
be opened with `allow_error=true` as far as possible. With `readonly=false`, the damaged
block information is corrected in the file, so that new data can be written to it: make a
copy of the file before that.
"""
function open_gds(filename::AbstractString, readonly::Bool=true, allow_dup::Bool=false;
                  allow_error::Bool=false)
    if _url_scheme(filename) === nothing
        bc = open_blocks(filename; readonly, allow_error)
    else
        readonly || throw(GDSFileError("Network GDS files are read-only; open with readonly=true"))
        bc = open_blocks_url(filename; allow_error)
    end
    try
        return GDSFile(String(filename), readonly, bc, load_tree(bc; repair = allow_error))
    catch
        close_blocks(bc)
        rethrow()
    end
end

"""
    create_gds(filename) -> GDSFile

Create a new GDS file; an existing file is overwritten. Data are written to the
file as nodes are added. The folders, dimensions and attributes are written by
[`sync_gds`](@ref) and [`close_gds`](@ref): the file is not complete before.
"""
function create_gds(filename::AbstractString; allow_dup::Bool=false)
    bc = create_blocks(filename)
    root = GDSRoot(; name = "", blocks = bc, ns_id = bc.entry_id, changed = true)
    return GDSFile(String(filename), false, bc, root)
end

"""
    sync_gds(file)

Write pending changes to disk without closing the file. The data of a node in write mode
(see [`append_gdsn`](@ref)) are saved as well, and more data can be appended to it: if
Julia stops unexpectedly later, the node has the data appended before the last call of
`sync_gds`. The file may have to be opened with `allow_error=true` in such a case. Calling
it often makes the compressed data larger, as they are not compressed together.
"""
function sync_gds(f::GDSFile)
    f.readonly || _save_all!(f, sync_writer!)
    return nothing
end

# Call `f!` for each node, which writes the data of a node in write mode, and then save the
# metadata. The first error is given after all nodes have been tried.
function _save_all!(f::GDSFile, f!)
    err1 = try_each_node(f!, f.root)
    err2 = try_each_node(n -> n.changed && save!(n), f.root)
    flush(f.blocks.io)
    err1 === nothing || throw(err1)
    err2 === nothing || throw(err2)
    return nothing
end

"""
    close_gds(file)

Close a GDS file. Pending changes are written, and nodes still in write mode (see
[`append_gdsn`](@ref)) are completed. If a node cannot be saved, e.g. because the disk is
full, the others are still saved, and the error is given after the file is closed. Closing
a file twice is not an error.
"""
function close_gds(f::GDSFile)
    isopen(f.blocks.io) || return nothing
    try
        f.readonly || _save_all!(f, readmode_gdsn)
    finally
        drop_index!(f.root)
        close_blocks(f.blocks)
    end
    return nothing
end

"""
    cleanup_gds(filename)

Defragment a GDS file: rewrite it with every used stream packed into a single
tight block (dropping freed space and multi-block chains). Data are copied in
fixed-size chunks, so this scales to files far larger than RAM. Stream contents
and block IDs are preserved verbatim.
"""
function cleanup_gds(filename::AbstractString; verbose::Bool=true)
    tmp = String(filename) * ".cleanup.tmp"
    bc = open_blocks(filename; readonly=true)
    try
        open(out -> write_packed(bc, out), tmp, "w")
    catch
        rm(tmp; force=true)
        rethrow()
    finally
        close_blocks(bc)
    end
    mv(tmp, String(filename); force=true)
    return nothing
end

# ---------------------------------------------------------------------------
# Navigation
# ---------------------------------------------------------------------------

"""Return the root folder of a GDS file."""
root_gdsn(file::GDSFile) = file.root

"""Return a node's name, or its full path when `full=true`."""
name_gdsn(obj::AbstractGDSObj, full::Bool=false) = full ? full_name(obj) : obj.name

"""List the child node names of a folder (hidden ones only if `inc_hidden`)."""
ls_gdsn(obj::AbstractGDSObj, inc_hidden::Bool=false) =
    String[c.name for c in children(obj) if inc_hidden || !ishidden(c)]
ls_gdsn(file::GDSFile, inc_hidden::Bool=false) = ls_gdsn(file.root, inc_hidden)

# Follow a '/'-separated path: the last node found and the missing name, if any
function _follow(obj::AbstractGDSObj, path::AbstractString)
    for name in split(path, '/'; keepempty=false)
        i = findfirst(c -> c.name == name, children(obj))
        i === nothing && return obj, name
        obj = children(obj)[i]
    end
    return obj, nothing
end

"""
    index_gdsn(obj, path, silent=false) -> node

Locate a node by a '/'-separated path relative to `obj`, a file or a node. If it
is not found, an error is thrown, or with `silent=true` the last node found on
the path is returned.
"""
function index_gdsn(obj::AbstractGDSObj, path::AbstractString, silent::Bool=false)
    node, missing_name = _follow(obj, path)
    missing_name === nothing || silent ||
        throw(GDSObjError("No node '$path' ('$missing_name' not found)"))
    return node
end
index_gdsn(file::GDSFile, path::AbstractString, silent::Bool=false) =
    index_gdsn(file.root, path, silent)

"""Whether a node exists at the given `/`-separated path under `obj`."""
exist_gdsn(obj::AbstractGDSObj, path::AbstractString) = _follow(obj, path)[2] === nothing
exist_gdsn(f::GDSFile, path::AbstractString) = exist_gdsn(f.root, path)

"""
    getfolder_gdsn(obj) -> folder

Return the folder containing `obj`, or `nothing` if `obj` is the root.
"""
getfolder_gdsn(obj::AbstractGDSObj) = obj.parent

"""Number of child nodes of a folder (or file)."""
cnt_gdsn(obj::AbstractGDSObj) = length(children(obj))
cnt_gdsn(f::GDSFile) = cnt_gdsn(f.root)

"""Whether a node uses sparse-array storage."""
is_sparse_gdsn(obj::AbstractGDSObj) = obj isa GDSSpArray

# ---------------------------------------------------------------------------
# Description / attributes
# ---------------------------------------------------------------------------

# The fields `storage`, `trait`, `gds_type`, ... have the same values as those of
# `objdesp.gdsn` in gdsfmt (gdsNodeObjDesp in gdsfmt.cpp).

_trait(n::AbstractGDSObj) = storage_label(n)
_trait(::GDSStreamContainer) = "Stream"
_trait(n::GDSVirtualFolder) = n.filename

_gds_type(::ANY_FOLDER) = "Folder"
_gds_type(::GDSVirtualFolder) = "VFolder"
_gds_type(::GDSLabel) = "Label"
_gds_type(::GDSStreamContainer) = "Raw"
_gds_type(::GDSUnknown) = "Unknown"
function _gds_type(n::AbstractGDSArray)
    T = read_type(n)
    T <: AbstractString && return "String"
    T <: AbstractFloat && return "Real"
    # integers with the attributes that R gives to factors and logical values
    haskey(n.attr, "R.levels") && get(n.attr, "R.class", "") == "factor" && return "Factor"
    return haskey(n.attr, "R.logical") ? "Logical" : "Integer"
end

_pipe(n::AbstractGDSObjPipe) = n.pipe
_pipe(::AbstractGDSObj) = nothing

# Bytes used by the data in the file; bytes of the stored file for a file node
_data_size(::AbstractGDSObj) = Int64(-1)
_stream_size(n, id) = has_stream(n.blocks, id) ? stream_size(n.blocks, id) : Int64(0)
_data_size(n::AbstractGDSArray) =
    n.data_id == 0 ? Int64(-1) : _stream_size(n, n.data_id) + _stream_size(n, n.index_id)
_data_size(n::GDSStreamContainer) =
    n.pipe === nothing ? _stream_size(n, n.data_id) : n.pipe.raw_size

# Why the data of a node cannot be read, empty if they can
_problem(n::GDSUnknown) = isempty(n.message) ? "unknown type '$(n.classname)'" : n.message
_problem(n::AbstractGDSObj) =
    _pipe(n) isa PipeUnknown ? "unknown compression '$(coder_name(_pipe(n)))'" : ""
function _problem(n::GDSVirtualFolder)
    path = joinpath(dirname(n.blocks.path), n.filename)
    if path == n.blocks.path || ispath(path) && samefile(path, n.blocks.path)
        return "the virtual folder links back to the GDS file '$(n.filename)' containing it"
    end
    try
        close_gds(open_gds(path))
        return ""
    catch e
        return sprint(showerror, e)
    end
end

"""
Return a [`type_infogdsn`](@ref) describing a node: its storage type, dimensions,
compression and size.
"""
function objdesp_gdsn(obj::AbstractGDSObj)
    p = _pipe(obj)
    dim = obj isa AbstractGDSArray ? copy(obj.dim) :
          obj isa GDSStreamContainer ? [Int(_data_size(obj))] : Int[]
    ratio = p !== nothing && p.raw_size > 0 ? p.cmp_size / p.raw_size : NaN
    message = _problem(obj)
    return type_infogdsn(obj.name, full_name(obj), class_name(obj), _trait(obj),
        _gds_type(obj), dim, coder_name(p), coder_param(p), ratio, _data_size(obj),
        isempty(message), ishidden(obj), message)
end

"""Return a node's attributes as an ordered `Vector{Pair{String,Any}}`."""
get_attr_gdsn(obj::AbstractGDSObj) = copy(obj.attr.items)

# ---------------------------------------------------------------------------
# Display
# ---------------------------------------------------------------------------

function _size_text(n::Integer)
    for (unit, k) in (("T", 4), ("G", 3), ("M", 2), ("K", 1))
        n >= 1024^k && return @sprintf("%.1f%s", n / 1024^k, unit)
    end
    return string(n, "B")
end

_attr_text(x) = string(x)
_attr_text(x::AbstractVector) = join(x, ", ")

"""
    show(io, file; attr=false, all=false)
    show(io, node; attr=false, all=false, expand=true)

Print the tree of a file, or of one node, in the format of gdsfmt. A `*` marks a
node with attributes, which are printed if `attr=true`. Hidden nodes are included
if `all=true`, and `expand=false` leaves the nodes in a folder out.
"""
function Base.show(io::IO, f::GDSFile; attr::Bool=false, all::Bool=false)
    printstyled(io, "File: ", f.filename; bold=true)
    println(io, " (", _size_text(f.blocks.streamsize), ")")
    _show_node(io, f.root, "", "", true; attr, all, expand=true)
end
Base.show(io::IO, obj::AbstractGDSObj; attr::Bool=false, all::Bool=false, expand::Bool=true) =
    _show_node(io, obj, "", "", true; attr, all, expand)

# `branch` is printed before the node, `indent` before the nodes in it
function _show_node(io::IO, n::AbstractGDSObj, branch::String, indent::String, top::Bool;
                    attr::Bool, all::Bool, expand::Bool)
    d = objdesp_gdsn(n)
    at = get_attr_gdsn(n)
    left, right = d.gds_type == "Label" ? (" ", " ") :
        d.gds_type == "Folder" ? ("[", "]") :
        d.gds_type == "VFolder" ? (d.good ? "[ -->" : "[ -X-", "]") :
        d.gds_type == "Unknown" ? ("--X--", "") : ("{", "}")
    name = !top ? d.name : n isa GDSRoot ? "" : chopprefix(d.fullname, "/")
    print(io, branch, "+ ", name, "   ", left, " ", d.trait)

    r_class = get(n.attr, "R.class", nothing)
    if d.gds_type in ("Logical", "Factor")
        print(io, ",", lowercase(d.gds_type))
    elseif r_class !== nothing
        print(io, isempty(d.trait) ? "" : ",", r_class isa AbstractVector ? join(r_class, ",") : r_class)
    end
    isempty(d.dim) || print(io, " ", join(d.dim, "x"))
    isempty(d.encoder) || print(io, " ", attr ? d.compress : d.encoder)
    isnan(d.cpratio) || print(io, d.cpratio >= 0.1 ? @sprintf("(%.1f%%)", 100 * d.cpratio) :
                                                     @sprintf("(%.2f%%)", 100 * d.cpratio))
    d.size >= 0 && print(io, ", ", _size_text(d.size))
    print(io, " ", right, isempty(at) ? "" : " *")
    attr && !isempty(at) && print(io, "< ", join(("$k: $(_attr_text(v))" for (k, v) in at), "; "))
    println(io)

    expand || return nothing
    nodes = [c for c in children(n) if all || !ishidden(c)]
    for (i, c) in enumerate(nodes)
        last = i == length(nodes)
        _show_node(io, c, indent * (last ? "\\--" : "|--"), indent * (last ? "   " : "|  "),
                   false; attr, all, expand)
    end
end
