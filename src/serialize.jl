# CoreArray serialization (CdReader and CdWriter of dSerial.cpp).
#
# An object is serialized as a "name space": [length:6][varcount:2] followed by
# `varcount` named properties. Each property is [typeid:1][name:6-bit][value].
# Records (osRecord) and nested name spaces (osNameSpace) embed sub-blocks that
# are descended on demand. We parse a name space into a property table keyed by
# name, storing byte offsets for sub-blocks so they can be re-read lazily. The
# write side emits the same framing with back-patched lengths.
#
# Reference: gdsfmt/src/CoreArray/dSerial.cpp (_BeginNameSpace, _InitNameSpace,
# TdVar::BeginStruct/BeginNameSpace) and dAny.cpp (CdAny deserialization).

# --- serialized type IDs (TdSerialTypeID, dSerial.h) ---
const osRecord    = 0x01
const osShortRec  = 0x02
const osNameSpace = 0x03
const osInt8      = 0x04
const osUInt8     = 0x05
const osInt16     = 0x06
const osUInt16    = 0x07
const osInt32     = 0x08
const osUInt32    = 0x09
const osInt64     = 0x0a
const osUInt64    = 0x0b
const os16Packed  = 0x0e
const os32Packed  = 0x0f
const os64Packed  = 0x10
const osFloat32   = 0x12
const osFloat64   = 0x13
const osStrUTF8   = 0x15
const osStrUTF16  = 0x16
const osStrUTF32  = 0x17
const osGDSPos    = 0x18

"""
A parsed property (C++ `CdSerialization::TVariable`). For scalar/string types,
`value` holds the decoded value and `offset`/`len` are unused. For
`osRecord`/`osNameSpace`, `offset` is the byte offset (0-based) of the sub-block
within the owning buffer and `len` its length; `value` is `nothing`. For
`osShortRec`, `value` holds the raw bytes.
"""
struct Variable
    typeid::UInt8
    value::Any
    offset::Int
    len::Int
end

"""
A parsed name space: the property table plus a reference to the buffer the
properties were parsed from, so sub-blocks can be descended (C++ `CVarList`).
"""
struct VarList
    buf::Vector{UInt8}
    props::Dict{String,Variable}
end

has_prop(ns::VarList, name::AbstractString) = haskey(ns.props, name)

"""
    read_namespace(buf, pos=0) -> VarList

Parse the name space located at byte offset `pos` (0-based) in `buf`.
"""
function read_namespace(buf::Vector{UInt8}, pos::Integer=0)
    io = IOBuffer(buf)
    seek(io, pos)
    total_len = read_gdspos(io)
    total_len < (GDS_POS_SIZE + 2) && throw(SerialError("Invalid name-space length $total_len"))
    varcount = Int(read_u16(io))
    return VarList(buf, _read_properties(io, varcount))
end

function _read_properties(io::IOBuffer, varcount::Int)
    props = Dict{String,Variable}()
    for _ in 1:varcount
        typeid = read_u8(io)
        name = read_propname(io)
        props[name] = _read_property(io, typeid)
    end
    return props
end

function _read_property(io::IOBuffer, typeid::UInt8)
    if typeid == osRecord
        pi = read_gdspos(io)
        cstart = position(io)
        clen = pi - GDS_POS_SIZE
        seek(io, cstart + clen)
        return Variable(typeid, nothing, Int(cstart), Int(clen))
    elseif typeid == osNameSpace
        nstart = position(io)
        pi = read_gdspos(io)
        seek(io, nstart + pi)
        return Variable(typeid, nothing, Int(nstart), Int(pi))
    elseif typeid == osShortRec
        sz = Int(read_u8(io))
        cstart = position(io)
        bytes = read!(io, Vector{UInt8}(undef, sz))
        return Variable(typeid, bytes, Int(cstart), sz)
    elseif typeid == osInt8;    return Variable(typeid, read_i8(io), 0, 0)
    elseif typeid == osUInt8;   return Variable(typeid, read_u8(io), 0, 0)
    elseif typeid == osInt16;   return Variable(typeid, read_i16(io), 0, 0)
    elseif typeid == osUInt16;  return Variable(typeid, read_u16(io), 0, 0)
    elseif typeid == osInt32;   return Variable(typeid, read_i32(io), 0, 0)
    elseif typeid == osUInt32;  return Variable(typeid, read_u32(io), 0, 0)
    elseif typeid == osInt64;   return Variable(typeid, read_i64(io), 0, 0)
    elseif typeid == osUInt64;  return Variable(typeid, read_u64(io), 0, 0)
    elseif typeid == os16Packed; return Variable(typeid, read_packed_u16(io), 0, 0)
    elseif typeid == os32Packed; return Variable(typeid, read_packed_u32(io), 0, 0)
    elseif typeid == os64Packed; return Variable(typeid, read_packed_u64(io), 0, 0)
    elseif typeid == osFloat32; return Variable(typeid, read_f32(io), 0, 0)
    elseif typeid == osFloat64; return Variable(typeid, read_f64(io), 0, 0)
    elseif typeid == osStrUTF8;  return Variable(typeid, read_str_utf8(io), 0, 0)
    elseif typeid == osStrUTF16; return Variable(typeid, read_str_utf16(io), 0, 0)
    elseif typeid == osStrUTF32; return Variable(typeid, read_str_utf32(io), 0, 0)
    elseif typeid == osGDSPos;   return Variable(typeid, read_gdspos(io), 0, 0)
    else
        throw(SerialError("Unknown serialized type id $(Int(typeid))"))
    end
end

# --- typed accessors ---

# Without a default, it is an error if there is no such property: the metadata are damaged.
function get_prop(ns::VarList, name::AbstractString)
    p = get(ns.props, name, nothing)
    p === nothing && throw(SerialError("No property named '$name'"))
    return p
end

prop_int(ns::VarList, name::AbstractString) = Int64(get_prop(ns, name).value)
prop_int(ns::VarList, name::AbstractString, default) = has_prop(ns, name) ? prop_int(ns, name) : default
prop_id(ns::VarList, name::AbstractString) = UInt32(get_prop(ns, name).value)
prop_id(ns::VarList, name::AbstractString, default) = has_prop(ns, name) ? prop_id(ns, name) : default
prop_float(ns::VarList, name::AbstractString) = Float64(get_prop(ns, name).value)
prop_str(ns::VarList, name::AbstractString) = String(get_prop(ns, name).value)::String

"""
    record_io(ns, name) -> IOBuffer

Return an `IOBuffer` over the owning buffer, positioned at the start of an
`osRecord` property's content.
"""
function record_io(ns::VarList, name::AbstractString)
    p = get_prop(ns, name)
    p.typeid == osRecord || throw(SerialError("Property '$name' is not a record"))
    io = IOBuffer(ns.buf)
    seek(io, p.offset)
    return io
end

"""Return an `osShortRec` property's raw bytes."""
shortrec_bytes(ns::VarList, name::AbstractString) = get_prop(ns, name).value::Vector{UInt8}

# --- named-object framing (ToObj in dSerial.cpp) -------------------------
# A class object stream is [length:6][varcount:2][version:2][classname][props].
# Returns (classname, version, namespace). The name space's property table is
# the object body (properties only); version+classname precede it.

"""
    read_named_object(buf, pos=0) -> (classname, version, VarList)

Parse a class-object stream: read the name-space header, the 2-byte version and
the class name, then the property table. Mirrors `CdObjClassMgr::ToObj`.
"""
function read_named_object(buf::Vector{UInt8}, pos::Integer=0)
    io = IOBuffer(buf)
    seek(io, pos)
    read_gdspos(io)                      # total length
    varcount = Int(read_u16(io))
    version = read_u16(io)
    classname = read_classname(io)
    return classname, version, VarList(buf, _read_properties(io, varcount))
end

# --- CdAny (attribute value) deserialization (dAny.cpp) ------------------
# dvt type byte, then a type-specific payload.
const dvtNULL     = 0x00
const dvtInt8     = 0x01
const dvtUInt8    = 0x02
const dvtInt16    = 0x03
const dvtUInt16   = 0x04
const dvtInt32    = 0x05
const dvtUInt32   = 0x06
const dvtInt64    = 0x07
const dvtUInt64   = 0x08
const dvtFloat32  = 0x0b
const dvtFloat64  = 0x0c
const dvtSString8  = 0x0e
const dvtSString16 = 0x0f
const dvtSString32 = 0x10
const dvtStr8     = 0x11
const dvtStr16    = 0x12
const dvtStr32    = 0x13
const dvtBoolean  = 0x14
const dvtArray    = 0x21
const dvtObjRef   = 0x22

const CDANY_ARRAY_MAX = 1 << 24   # guard against crafted huge lengths (bug #3)

"""
    read_cdany(io) -> value

Read one serialized `CdAny` (attribute value): a type byte followed by a
type-specific payload. Returns a native Julia value. `dvtArray` becomes a
`Vector{Any}`; `dvtObjRef`/`dvtPointer` return `nothing` (not materialized).
"""
function read_cdany(io::IO)
    t = read(io, UInt8)
    if t == dvtNULL;     return nothing
    elseif t == dvtInt8;    return read_i8(io)
    elseif t == dvtUInt8;   return read_u8(io)
    elseif t == dvtInt16;   return read_i16(io)
    elseif t == dvtUInt16;  return read_u16(io)
    elseif t == dvtInt32;   return read_i32(io)
    elseif t == dvtUInt32;  return read_u32(io)
    elseif t == dvtInt64;   return read_i64(io)
    elseif t == dvtUInt64;  return read_u64(io)
    elseif t == dvtFloat32; return read_f32(io)
    elseif t == dvtFloat64; return read_f64(io)
    elseif t == dvtBoolean; return read_u8(io) != 0x00
    elseif t == dvtSString8
        n = Int(read_u8(io)); n > 22 && throw(SerialError("Invalid dvtSString8 length $n"))
        return String(read!(io, Vector{UInt8}(undef, n)))
    elseif t == dvtSString16
        n = Int(read_u8(io)); n > 11 && throw(SerialError("Invalid dvtSString16 length $n"))
        return utf16_to_string([read_u16(io) for _ in 1:n])
    elseif t == dvtSString32
        n = Int(read_u8(io)); n > 5 && throw(SerialError("Invalid dvtSString32 length $n"))
        return String(Char.(UInt32[read_u32(io) for _ in 1:n]))
    elseif t == dvtStr8;  return read_str_utf8(io)
    elseif t == dvtStr16; return read_str_utf16(io)
    elseif t == dvtStr32; return read_str_utf32(io)
    elseif t == dvtArray
        n = Int(read_u32(io))
        (n < 0 || n > CDANY_ARRAY_MAX) && throw(SerialError("Refusing dvtArray of length $n"))
        return Any[read_cdany(io) for _ in 1:n]
    elseif t == dvtObjRef
        read_u8(io)                      # flag
        # object references inside attributes are not materialized in v1
        return nothing
    else
        throw(SerialError("Unknown CdAny type byte $(Int(t))"))
    end
end

# ---------------------------------------------------------------------------
# Name-space / record framing helpers (back-patched lengths)
# ---------------------------------------------------------------------------

function _begin_namespace(io::IO)
    start = position(io)
    write_gdspos(io, 0); write_u16(io, 0)
    return start
end
function _end_namespace(io::IO, start::Integer, varcount::Integer)
    stop = position(io)
    seek(io, start); write_gdspos(io, stop - start); write_u16(io, varcount)
    seek(io, stop)
end

function _begin_record(io::IO)
    start = position(io)
    write_gdspos(io, 0)
    return start
end
function _end_record(io::IO, start::Integer)
    stop = position(io)
    seek(io, start); write_gdspos(io, stop - start)    # length incl the 6-byte field
    seek(io, stop)
end

# property primitives (each writes [typeid][propname][value])
_prop_head(io, typeid, name) = (write_u8(io, typeid); write_propname(io, name))
_prop_u8(io, name, v)      = (_prop_head(io, osUInt8, name);  write_u8(io, v))
_prop_i32(io, name, v)     = (_prop_head(io, osInt32, name);  write_i32(io, v))
_prop_u16(io, name, v)     = (_prop_head(io, osUInt16, name); write_u16(io, v))
_prop_u32(io, name, v)     = (_prop_head(io, osUInt32, name); write_u32(io, v))
_prop_blockid(io, name, v) = (_prop_head(io, osUInt32, name); write_u32(io, v))
_prop_utf8(io, name, s)    = (_prop_head(io, osStrUTF8, name); write_str_utf8(io, s))
_prop_f64(io, name, v)     = (_prop_head(io, osFloat64, name); write_f64(io, v))
_prop_record_begin(io, name) = _prop_head(io, osRecord, name)

# PIPE_SIZE: a short record of two little-endian Int64 values [raw, compressed].
function _prop_shortrec_i64(io::IO, name::AbstractString, vals::Tuple{Integer,Integer})
    _prop_head(io, osShortRec, name)
    write_u8(io, 16)
    write_i64(io, vals[1]); write_i64(io, vals[2])
end

# DIM as a short record (or long record) of little-endian Int32 dimensions.
function _prop_dim(io::IO, name::AbstractString, dims_core::AbstractVector{<:Integer})
    nbytes = 4 * length(dims_core)
    if nbytes < 256
        _prop_head(io, osShortRec, name)
        write_u8(io, nbytes)
        for d in dims_core; write_i32(io, d); end
    else
        _prop_head(io, osRecord, name)
        rstart = _begin_record(io)
        for d in dims_core; write_i32(io, d); end
        _end_record(io, rstart)
    end
end

# ---------------------------------------------------------------------------
# CdAny (attribute value) writer — inverse of read_cdany
# ---------------------------------------------------------------------------

function write_cdany(io::IO, v)
    if v === nothing
        write_u8(io, dvtNULL)            # NULL attribute (e.g. R's `R.invisible`)
    elseif v isa Bool
        write_u8(io, dvtBoolean); write_u8(io, v ? 0x01 : 0x00)
    elseif v isa Int8;    write_u8(io, dvtInt8);    write_i8(io, v)
    elseif v isa UInt8;   write_u8(io, dvtUInt8);   write_u8(io, v)
    elseif v isa Int16;   write_u8(io, dvtInt16);   write_i16(io, v)
    elseif v isa UInt16;  write_u8(io, dvtUInt16);  write_u16(io, v)
    elseif v isa Int32;   write_u8(io, dvtInt32);   write_i32(io, v)
    elseif v isa UInt32;  write_u8(io, dvtUInt32);  write_u32(io, v)
    elseif v isa Integer
        # default integer -> 32-bit if it fits (R-friendly), else 64-bit
        if typemin(Int32) <= v <= typemax(Int32)
            write_u8(io, dvtInt32); write_i32(io, v)
        else
            write_u8(io, dvtInt64); write_i64(io, v)
        end
    elseif v isa Float32; write_u8(io, dvtFloat32); write_f32(io, v)
    elseif v isa Real;    write_u8(io, dvtFloat64); write_f64(io, Float64(v))
    elseif v isa AbstractString
        write_u8(io, dvtStr8); write_str_utf8(io, v)
    elseif v isa AbstractVector
        write_u8(io, dvtArray); write_u32(io, length(v))
        for e in v; write_cdany(io, e); end
    else
        throw(SerialError("Cannot serialize attribute value of type $(typeof(v))"))
    end
    return nothing
end
