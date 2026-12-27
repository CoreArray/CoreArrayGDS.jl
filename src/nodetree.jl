# Loading and saving the metadata of GDS nodes.
#
# Each node has a block stream of its own with a serialized name space: the
# entries of a folder, the dimensions of an array, the attributes, ... Loading
# builds the whole tree of nodes; `namespace_bytes` is the inverse, with one
# method per node type, so a node is always saved in the layout of its own type.
#
# Reference: gdsfmt/src/CoreArray/dFile.cpp and dStruct.cpp (the `Loading` and
# `Saving` functions of each class).

# FLAG type codes (low 4 bits), dFile.h
const FLAG_TYPE_CLASS          = 0x0
const FLAG_TYPE_LABEL          = 0x1
const FLAG_TYPE_FOLDER         = 0x2
const FLAG_TYPE_VIRTUAL_FOLDER = 0x3
const FLAG_TYPE_STREAM         = 0x4
const FLAG_TYPE_MASK           = 0x000f
const FLAG_ATTR_HIDDEN         = 0x0010

type_flag(::AbstractGDSArray)     = UInt32(FLAG_TYPE_CLASS)
type_flag(::GDSLabel)             = UInt32(FLAG_TYPE_LABEL)
type_flag(::GDSFolder)            = UInt32(FLAG_TYPE_FOLDER)
type_flag(::GDSVirtualFolder)     = UInt32(FLAG_TYPE_VIRTUAL_FOLDER)
type_flag(::GDSStreamContainer)   = UInt32(FLAG_TYPE_STREAM)

ishidden(n::AbstractGDSObj) =
    (n.flag & FLAG_ATTR_HIDDEN) != 0 || haskey(n.attr, "R.invisible")

"""Full path of a node; the root is "/"."""
function full_name(n::AbstractGDSObj)
    n.parent === nothing && return n isa GDSRoot ? "/" : n.name
    p = full_name(n.parent)
    return p == "/" ? p * n.name : p * "/" * n.name
end

# ---------------------------------------------------------------------------
# Loading
# ---------------------------------------------------------------------------

"""
Load the whole node tree of a file and return its root folder. With `repair`, a damaged
file is made ready for writing.
"""
function load_tree(bc::BlockCollection; repair::Bool=false)
    root = GDSRoot(; name = "", blocks = bc, ns_id = bc.entry_id)
    load!(root, read_namespace(stream_bytes(bc, bc.entry_id)))
    load_children!(root)
    if !bc.readonly
        claimed = find_shared!(bc, root)
        # a new stream does not get the id of a lost one, whose node would have its data then
        bc.next_id = max(bc.next_id, maximum(claimed; init=UInt32(0)) + UInt32(1))
        repair && repair_blocks!(bc, claimed)
    end
    return root
end

# Note the streams that are claimed more than once by the nodes below and including `n`,
# and return the ids of all their streams. In a damaged file, a node can have the data or
# the metadata of another one.
function find_shared!(bc::BlockCollection, n::AbstractGDSObj, claimed=Set{UInt32}())
    for id in _streams(n)
        id == 0 || (id in claimed ? push!(bc.shared, id) : push!(claimed, id))
    end
    foreach(c -> find_shared!(bc, c, claimed), children(n))
    return claimed
end

load_children!(::AbstractGDSObj) = nothing
load_children!(n::ANY_FOLDER) = (map!(load_node, n.children, n.children); nothing)

# Load the node that `u`, made from a directory entry, stands for. If its metadata are
# damaged, it stays an unknown node: the other nodes in the file are not affected.
function load_node(u::GDSUnknown)
    if !has_stream(u.blocks, u.ns_id)
        u.message = "the node has no stream in the file"
        return u
    end
    folder = u.parent
    while folder !== nothing                    # otherwise the folders have no end
        if folder.ns_id == u.ns_id
            u.message = "it is a folder containing itself"
            return u
        end
        folder = folder.parent
    end
    bytes = stream_bytes(u.blocks, u.ns_id)     # failing to read the file is still an error
    n = try
        _load_node(u, bytes)
    catch e
        e isa InterruptException && rethrow()
        u.message = "damaged metadata, " * sprint(showerror, e)
        return u
    end
    load_children!(n)
    return n
end

function _load_node(u::GDSUnknown, bytes::Vector{UInt8})
    base = (; u.name, u.flag, u.blocks, u.ns_id, u.parent)
    t = u.flag & FLAG_TYPE_MASK
    if t == FLAG_TYPE_CLASS
        classname, version, ns = read_named_object(bytes)
        version <= GDS_FILE_VERSION || throw(SerialError(
            "the version v$(version >> 8).$(version & 0xff) of '$classname' is not supported"))
        T = get(CLASS_TYPES, classname, nothing)
        T === nothing && return load!(GDSUnknown(; base..., classname), ns)
        return load!(T(; base...), ns)
    end
    T = t == FLAG_TYPE_FOLDER         ? GDSFolder :
        t == FLAG_TYPE_STREAM         ? GDSStreamContainer :
        t == FLAG_TYPE_LABEL          ? GDSLabel :
        t == FLAG_TYPE_VIRTUAL_FOLDER ? GDSVirtualFolder : nothing
    T === nothing && return u
    return load!(T(; base...), read_namespace(bytes))
end

# The nodes in the folder are not loaded yet, see `load_children!`
function load!(n::ANY_FOLDER, ns::VarList)
    load_attr!(n, ns)
    count = Int(prop_int(ns, "DIRCNT"))
    count <= 0 && return n
    io = record_io(ns, "DIRLIST")
    for _ in 1:count
        # each entry is a nested name space with ID, FLAG and NAME
        pos = position(io)
        entry = read_namespace(ns.buf, pos)
        push!(n.children, GDSUnknown(; name = prop_str(entry, "NAME"),
            flag = prop_id(entry, "FLAG"), blocks = n.blocks, ns_id = prop_id(entry, "ID"),
            parent = n))
        seek(io, pos)
        seek(io, pos + read_gdspos(io))             # skip by its leading length
    end
    return n
end

load!(n::GDSLabel, ns::VarList) = load_attr!(n, ns)

function load!(n::GDSVirtualFolder, ns::VarList)
    n.filename = prop_str(ns, "FILENAME")
    return load_attr!(n, ns)
end

function load!(n::GDSUnknown, ns::VarList)
    n.data_id = prop_id(ns, "DATA", 0)
    n.index_id = prop_id(ns, "INDEX", 0)
    return load_attr!(n, ns)
end

load!(n::GDSStreamContainer, ns::VarList) = load_pipe!(load_attr!(n, ns), ns)

function load!(n::AbstractGDSArray, ns::VarList)
    load_pipe!(load_attr!(n, ns), ns)
    n.dim = load_dim(ns)
    load_extra!(n, ns)
    return n
end

# properties of some array types only
load_extra!(::AbstractGDSArray, ::VarList) = nothing
load_extra!(n::Union{ANY_VLINT,GDSSpArray}, ns::VarList) =
    (n.index_id = prop_id(ns, "INDEX"); nothing)
load_extra!(n::Union{ANY_VLSTR,GDSRLEArray}, ns::VarList) =     # strings had none in older versions
    (n.index_id = prop_id(ns, "INDEX", 0); nothing)
load_extra!(n::GDSFixedStr, ns::VarList) = (n.esize = Int(prop_int(ns, "ESIZE")); nothing)
function load_extra!(n::GDSPackedReal, ns::VarList)
    n.offset = prop_float(ns, "OFFSET")
    n.scale = prop_float(ns, "SCALE")
    return nothing
end

# ATTRCNT/ATTRLIST: each attribute is a UTF-16 name + a CdAny value. If one is damaged,
# those before it are kept, and the data of the node can still be read.
function load_attr!(n::AbstractGDSObj, ns::VarList)
    count = Int(prop_int(ns, "ATTRCNT", 0))
    count > 0 || return n
    try
        io = record_io(ns, "ATTRLIST")
        for _ in 1:count
            name = read_str_utf16(io)
            n.attr[name] = read_cdany(io)
        end
    catch e
        e isa InterruptException && rethrow()
        @warn "Only $(length(n.attr)) of $count attributes of '$(full_name(n))' could be loaded" exception=e
    end
    return n
end

function load_pipe!(n::AbstractGDSObjPipe, ns::VarList)
    n.data_id = prop_id(ns, "DATA")
    has_prop(ns, "PIPE") || return n
    raw_size = cmp_size = Int64(-1)
    if has_prop(ns, "PIPE_SIZE")
        b = shortrec_bytes(ns, "PIPE_SIZE")
        if length(b) >= 16
            io = IOBuffer(b)
            raw_size = read_i64(io)
            cmp_size = read_i64(io)
        end
    end
    n.pipe = pipe_for(prop_str(ns, "PIPE"), raw_size, cmp_size,
                      Int(prop_int(ns, "PIPE_LEVEL", -1)), Int(prop_int(ns, "PIPE_BKSIZE", -1)))
    return n
end

# DIM is a short record (or record) of DCNT little-endian Int32 values.
function load_dim(ns::VarList)
    count = Int(prop_int(ns, "DCNT"))
    p = get_prop(ns, "DIM")
    p.len == 4 * count || throw(SerialError("The property 'DIM' has an invalid size"))
    io = p.typeid == osShortRec ? IOBuffer(shortrec_bytes(ns, "DIM")) : record_io(ns, "DIM")
    # CoreArray stores dimensions outermost-first (row-major); reverse to the
    # column-major (R/Julia) orientation so the linear data reshapes correctly.
    return reverse!(Int[read_i32(io) for _ in 1:count])
end

# ---------------------------------------------------------------------------
# Saving
# ---------------------------------------------------------------------------

"""The serialized name space of a node, as stored in its own stream."""
function namespace_bytes end

function namespace_bytes(n::ANY_FOLDER)
    io = IOBuffer()
    start = _begin_namespace(io)
    _prop_i32(io, "DIRCNT", length(n.children)); count = 1
    if !isempty(n.children)
        _prop_record_begin(io, "DIRLIST"); count += 1
        rstart = _begin_record(io)
        for c in n.children
            cstart = _begin_namespace(io)
            _prop_blockid(io, "ID", c.ns_id)
            _prop_u32(io, "FLAG", c.flag)
            _prop_utf8(io, "NAME", c.name)
            _end_namespace(io, cstart, 3)
        end
        _end_record(io, rstart)
    end
    count += _write_attr(io, n.attr)
    _end_namespace(io, start, count)
    return take!(io)
end

function namespace_bytes(n::GDSVirtualFolder)
    io = IOBuffer()
    start = _begin_namespace(io)
    _prop_utf8(io, "FILENAME", n.filename)
    count = 1 + _write_attr(io, n.attr)
    _end_namespace(io, start, count)
    return take!(io)
end

function namespace_bytes(n::GDSLabel)
    io = IOBuffer()
    start = _begin_namespace(io)
    _end_namespace(io, start, _write_attr(io, n.attr))
    return take!(io)
end

function namespace_bytes(n::GDSStreamContainer)
    io = IOBuffer()
    start = _begin_namespace(io)
    count = _write_attr(io, n.attr) + _write_pipe(io, n.pipe)
    _prop_blockid(io, "DATA", n.data_id); count += 1
    _end_namespace(io, start, count)
    return take!(io)
end

function namespace_bytes(n::AbstractGDSArray)
    io = IOBuffer()
    start = _begin_namespace(io)
    write_u16(io, GDS_FILE_VERSION)                    # object version
    write_classname(io, class_name(n))
    count = _write_attr(io, n.attr) + _write_pipe(io, n.pipe)
    if n isa GDSFixedStr                               # must precede DIM
        _prop_u32(io, "ESIZE", n.esize); count += 1
    end
    _prop_u16(io, "DCNT", length(n.dim))
    _prop_dim(io, "DIM", reverse(n.dim))               # CoreArray (row-major) order
    _prop_blockid(io, "DATA", n.data_id); count += 3
    if n isa GDSPackedReal
        _prop_f64(io, "OFFSET", n.offset)
        _prop_f64(io, "SCALE", n.scale); count += 2
    end
    if n.index_id != 0
        _prop_blockid(io, "INDEX", n.index_id); count += 1
    end
    _end_namespace(io, start, count)
    return take!(io)
end

namespace_bytes(n::GDSUnknown) =
    throw(GDSObjError("'$(full_name(n))' cannot be changed or copied: $(_problem(n))"))

# ATTRCNT[, ATTRLIST]; returns the number of properties written.
function _write_attr(io::IO, attr::ObjAttr)
    _prop_i32(io, "ATTRCNT", length(attr))
    length(attr) == 0 && return 1
    _prop_record_begin(io, "ATTRLIST")
    rstart = _begin_record(io)
    for (name, val) in attr.items
        write_str_utf16(io, name)                      # written raw, not a property
        write_cdany(io, val)
    end
    _end_record(io, rstart)
    return 2
end

# PIPE[, PIPE_SIZE, PIPE_LEVEL, PIPE_BKSIZE]: what is unknown is left out. Returns
# the number of properties written.
_write_pipe(::IO, ::Nothing) = 0
function _write_pipe(io::IO, p::AbstractPipeMgrItem)
    _prop_utf8(io, "PIPE", coder_name(p)); count = 1
    if p.raw_size >= 0 && p.cmp_size >= 0
        _prop_shortrec_i64(io, "PIPE_SIZE", (p.raw_size, p.cmp_size)); count += 1
    end
    p.level >= 0 && (_prop_u8(io, "PIPE_LEVEL", p.level); count += 1)
    p.block_size >= 0 && (_prop_u8(io, "PIPE_BKSIZE", p.block_size); count += 1)
    return count
end

"""Write the metadata of `n` to its stream."""
function save!(n::AbstractGDSObj)
    write_stream!(n.blocks, n.ns_id, namespace_bytes(n))
    n.changed = false
    return nothing
end

"""Note that the metadata of `n` have changed: save them now or, for a new file, later."""
function set_changed!(n::AbstractGDSObj)
    n.blocks.deferred ? (n.changed = true) : save!(n)
    return nothing
end

"""Save all changed nodes in the tree below and including `n`, children first."""
function save_changed!(n::AbstractGDSObj)
    foreach(save_changed!, children(n))
    n.changed && save!(n)
    return nothing
end

"""
Call `f(node)` for each node in the tree below and including `n`, children first. After an
error it goes on with the other nodes; the first error is returned, or `nothing`.
"""
function try_each_node(f, n::AbstractGDSObj)
    err = nothing
    for c in children(n)
        e = try_each_node(f, c)
        err === nothing && (err = e)
    end
    try
        f(n)
    catch e
        e isa InterruptException && rethrow()
        err === nothing && (err = e)
    end
    return err
end
