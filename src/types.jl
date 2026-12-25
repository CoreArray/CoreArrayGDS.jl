# The GDS file and node types.
#
# They follow the classes of the CoreArray C++ library, with `GDS` in place of
# the `Cd` prefix; each docstring names the C++ class. An array type is chosen by
# the class name stored in the file, e.g. "dInt32" is `GDSArray{Int32}` and
# "dBit2" is `GDSUnsignedBit{2}`: see `CLASS_TYPES`.
#
# Reference: gdsfmt/src/CoreArray/dFile.h, dStruct.h, dBitGDS.h, dRealGDS.h,
# dSparse.h, dRleGDS.h, dVLIntGDS.h, dStrGDS.h.

# ---------------------------------------------------------------------------
# Attributes
# ---------------------------------------------------------------------------

"""The attributes of a node, in insertion order; names are unique (C++ `CdObjAttr`)."""
struct ObjAttr
    items::Vector{Pair{String,Any}}
end
ObjAttr() = ObjAttr(Pair{String,Any}[])

_find(a::ObjAttr, name) = findfirst(p -> first(p) == name, a.items)
Base.length(a::ObjAttr) = length(a.items)
Base.copy(a::ObjAttr) = ObjAttr(copy(a.items))
Base.haskey(a::ObjAttr, name::AbstractString) = _find(a, name) !== nothing
function Base.get(a::ObjAttr, name::AbstractString, default)
    i = _find(a, name)
    return i === nothing ? default : last(a.items[i])
end

# An existing attribute keeps its position, as in gdsfmt.
function Base.setindex!(a::ObjAttr, val, name::AbstractString)
    i = _find(a, name)
    i === nothing ? push!(a.items, String(name) => val) : (a.items[i] = String(name) => val)
    return a
end

function Base.delete!(a::ObjAttr, name::AbstractString)
    i = _find(a, name)
    i === nothing || deleteat!(a.items, i)
    return a
end

# ---------------------------------------------------------------------------
# Abstract nodes
# ---------------------------------------------------------------------------

"""Any node of a GDS file: a folder, an array, ... (C++ `CdGDSObj`)."""
abstract type AbstractGDSObj end

"""A node with child nodes (C++ `CdGDSAbsFolder`)."""
abstract type AbstractGDSFolder <: AbstractGDSObj end

"""A node whose data are in a stream of their own, optionally compressed (C++ `CdGDSObjPipe`)."""
abstract type AbstractGDSObjPipe <: AbstractGDSObj end

"""An array node, of any storage type (C++ `CdAbstractArray`)."""
abstract type AbstractGDSArray <: AbstractGDSObjPipe end

"""
Known positions in the data of a node whose elements have no fixed width, so that a
read need not begin at the start of the data (C++ `CdVarLenIndex`, `CdStreamIndex`):
the element `elem[k]`, from 0, is at the byte `pos[k]`. The last read ended at the
element `last_elem` and the byte `last_pos`, where a sequential read goes on with the
data in `window`.
"""
mutable struct StreamIndex
    elem::Vector{Int64}                         # ascending, the first one is 0
    pos::Vector{Int64}
    last_elem::Int64
    last_pos::Int64
    window::DataWindow
end
StreamIndex(window::DataWindow, elem=Int64[], pos=Int64[]) =
    StreamIndex([0; elem], [0; pos], 0, 0, window)

# Julia has no field inheritance: these macros declare the fields that the C++
# base classes hold.

# CdGDSObj
macro objfields()
    esc(quote
        name::String
        flag::UInt32 = UInt32(0)                # FLAG_* constants (nodetree.jl)
        blocks::BlockCollection
        ns_id::UInt32 = reserve_id!(blocks)     # stream of the node's own metadata
        attr::ObjAttr = ObjAttr()
        parent::Union{Nothing,AbstractGDSFolder} = nothing
        changed::Bool = false                   # metadata not yet saved
    end)
end

# CdGDSObjPipe
macro pipefields()
    esc(quote
        pipe::Union{Nothing,AbstractPipeMgrItem} = nothing
        data_id::UInt32 = UInt32(0)             # stream of the data (0 = none)
    end)
end

# CdAllocArray
macro arrayfields()
    esc(quote
        dim::Vector{Int} = Int[]                # Julia/R order: first varies fastest
        index_id::UInt32 = UInt32(0)            # stream of the checkpoints (0 = none)
        index::Union{Nothing,StreamIndex} = nothing # set once variable-length data are read in part
        writer::Union{Nothing,RA_Write} = nothing   # set while appending compressed data
    end)
end

# ---------------------------------------------------------------------------
# Folders and other nodes without an array
# ---------------------------------------------------------------------------

"""A folder (C++ `CdGDSFolder`)."""
Base.@kwdef mutable struct GDSFolder <: AbstractGDSFolder
    @objfields
    children::Vector{AbstractGDSObj} = AbstractGDSObj[]
end

"""The root folder of a file (C++ `CdGDSRoot`)."""
Base.@kwdef mutable struct GDSRoot <: AbstractGDSFolder
    @objfields
    children::Vector{AbstractGDSObj} = AbstractGDSObj[]
end

"""
A folder that stands for the root of another GDS file (C++ `CdGDSVirtualFolder`).
The linked file is not opened: the folder has no children here.
"""
Base.@kwdef mutable struct GDSVirtualFolder <: AbstractGDSFolder
    @objfields
    filename::String = ""
end

"""A node with a name and attributes only (C++ `CdGDSLabel`)."""
Base.@kwdef mutable struct GDSLabel <: AbstractGDSObj
    @objfields
end

"""
A node this package does not know, e.g. written by a newer version of gdsfmt, or a
node whose metadata are damaged (C++ `CdGDSUnknown`). It can be renamed, moved and
deleted, but its data and attributes cannot be read or changed.
"""
Base.@kwdef mutable struct GDSUnknown <: AbstractGDSObj
    @objfields
    classname::String = ""
    data_id::UInt32 = UInt32(0)
    index_id::UInt32 = UInt32(0)
    message::String = ""                        # why the node could not be loaded
end

"""A file stored in a node, see [`addfile_gdsn`](@ref) (C++ `CdGDSStreamContainer`)."""
Base.@kwdef mutable struct GDSStreamContainer <: AbstractGDSObjPipe
    @objfields
    @pipefields
end

# A folder that holds its children itself
const ANY_FOLDER = Union{GDSFolder,GDSRoot}

children(n::ANY_FOLDER) = n.children
children(::AbstractGDSObj) = AbstractGDSObj[]

# ---------------------------------------------------------------------------
# Arrays
# ---------------------------------------------------------------------------

"""The 24-bit integers of `GDSArray{Int24}`, read and written as `Int32`."""
primitive type Int24 <: Signed 24 end
"""The 24-bit integers of `GDSArray{UInt24}`, read and written as `UInt32`."""
primitive type UInt24 <: Unsigned 24 end

"""
    GDSArray{T}

An array of fixed-width numbers (C++ `CdArray`): `T` is an integer of 8 to 64
bits, `Int24`, `UInt24`, `Float32` or `Float64`.
"""
Base.@kwdef mutable struct GDSArray{T} <: AbstractGDSArray
    @objfields
    @pipefields
    @arrayfields
end

"""An array of unsigned integers of `N` bits, e.g. genotypes (C++ `CdUnsignedBit`, `CdBit1`...)."""
Base.@kwdef mutable struct GDSUnsignedBit{N} <: AbstractGDSArray
    @objfields
    @pipefields
    @arrayfields
end

"""An array of signed integers of `N` bits (C++ `CdSignedBit`, `CdSBit2`...)."""
Base.@kwdef mutable struct GDSSignedBit{N} <: AbstractGDSArray
    @objfields
    @pipefields
    @arrayfields
end

"""
    GDSPackedReal{T}

Real numbers stored as integers `T` (C++ `CdPackedReal`): the value is
`integer * scale + offset`, and one integer stands for `NaN`.
"""
Base.@kwdef mutable struct GDSPackedReal{T} <: AbstractGDSArray
    @objfields
    @pipefields
    @arrayfields
    offset::Float64 = 0.0
    scale::Float64 = default_scale(T)
end

"""A sparse array: runs of zeros and the other values of type `T` (C++ `CdSpArray`)."""
Base.@kwdef mutable struct GDSSpArray{T} <: AbstractGDSArray
    @objfields
    @pipefields
    @arrayfields
end

"""
A run-length encoded array (C++ `CdRLEArray`), for data with long runs of the same
value or of values at a constant step: `T` is `UInt8`, `Int32`, `Int64`, `Float32`,
`Float64` or `String`.
"""
Base.@kwdef mutable struct GDSRLEArray{T} <: AbstractGDSArray
    @objfields
    @pipefields
    @arrayfields
end

"""Signed integers of variable length, zig-zag encoded (C++ `CdVL_Int`)."""
Base.@kwdef mutable struct GDSVLInt <: AbstractGDSArray
    @objfields
    @pipefields
    @arrayfields
end

"""Unsigned integers of variable length (C++ `CdVL_UInt`)."""
Base.@kwdef mutable struct GDSVLUInt <: AbstractGDSArray
    @objfields
    @pipefields
    @arrayfields
end

"""Strings of fixed length; `T` is the code unit of UTF-8, -16 or -32 (C++ `CdFixedStr`)."""
Base.@kwdef mutable struct GDSFixedStr{T} <: AbstractGDSArray
    @objfields
    @pipefields
    @arrayfields
    esize::Int = 0                              # bytes per string
end

"""NUL-terminated strings; `T` is the code unit of UTF-8, -16 or -32 (C++ `CdCString`)."""
Base.@kwdef mutable struct GDSCString{T} <: AbstractGDSArray
    @objfields
    @pipefields
    @arrayfields
end

"""Strings stored after their length; `T` is the code unit of UTF-8, -16 or -32 (C++ `CdString`)."""
Base.@kwdef mutable struct GDSString{T} <: AbstractGDSArray
    @objfields
    @pipefields
    @arrayfields
end

const ANY_BIT = Union{GDSUnsignedBit,GDSSignedBit}
const ANY_VLINT = Union{GDSVLInt,GDSVLUInt}
const ANY_VLSTR = Union{GDSString,GDSCString}
const ANY_STRING = Union{GDSFixedStr,GDSCString,GDSString}

# ---------------------------------------------------------------------------
# Class names
# ---------------------------------------------------------------------------

# On-disk class name (C++ `dName()`) of each array type
const CLASS_NAMES = IdDict{DataType,String}(
    GDSVLInt => "dVL_Int", GDSVLUInt => "dVL_UInt",
    GDSRLEArray{UInt8} => "dRleUInt8", GDSRLEArray{Int32} => "dRleInt32",
    GDSRLEArray{Int64} => "dRleInt64", GDSRLEArray{Float32} => "dRleReal32",
    GDSRLEArray{Float64} => "dRleReal64", GDSRLEArray{String} => "dRleStr8")

for T in (Int8, Int16, Int24, Int32, Int64, UInt8, UInt16, UInt24, UInt32, UInt64,
          Float32, Float64)
    CLASS_NAMES[GDSArray{T}] = "d$(nameof(T))"
end
for T in (Int8, Int16, Int32, Int64, UInt8, UInt16, UInt32, UInt64)
    CLASS_NAMES[GDSSpArray{T}] = "dSparse$(nameof(T))"
end
CLASS_NAMES[GDSSpArray{Float32}] = "dSparseReal32"
CLASS_NAMES[GDSSpArray{Float64}] = "dSparseReal64"
for N in (1:7..., 9:15...)
    CLASS_NAMES[GDSUnsignedBit{N}] = "dBit$N"
    N > 1 && (CLASS_NAMES[GDSSignedBit{N}] = "dSBit$N")
end
for (I, U) in ((Int8, UInt8), (Int16, UInt16), (Int24, UInt24), (Int32, UInt32))
    CLASS_NAMES[GDSPackedReal{I}] = "dPackedReal$(8 * sizeof(I))"
    CLASS_NAMES[GDSPackedReal{U}] = "dPackedReal$(8 * sizeof(U))U"
end
for U in (UInt8, UInt16, UInt32)
    CLASS_NAMES[GDSFixedStr{U}] = "dFStr$(8 * sizeof(U))"
    CLASS_NAMES[GDSCString{U}] = "dVStr$(8 * sizeof(U))"
    CLASS_NAMES[GDSString{U}] = "dStr$(8 * sizeof(U))"
end

# Array type of each on-disk class name. As in CoreArray, "dBit8" is another name
# of "dUInt8", "dSBit24" of "dInt24", and so on.
const CLASS_TYPES = Dict{String,DataType}(name => T for (T, name) in CLASS_NAMES)
for b in (8, 16, 24, 32, 64)
    CLASS_TYPES["dBit$b"] = CLASS_TYPES["dUInt$b"]
    CLASS_TYPES["dSBit$b"] = CLASS_TYPES["dInt$b"]
end

"""The on-disk class name of a node, e.g. "dInt32"; empty for nodes without one."""
class_name(n::AbstractGDSArray) = CLASS_NAMES[typeof(n)]
class_name(n::GDSUnknown) = n.classname
class_name(::GDSStreamContainer) = "dStream"
class_name(::AbstractGDSObj) = ""

# R-style storage names -> array type (ClassMap in gdsfmt.cpp)
const STORAGE_TYPES = let d = Dict{String,DataType}()
    for (name, T) in CLASS_TYPES                # "dUInt8" -> "uint8", "dBit2" -> "bit2", ...
        m = match(r"^d((?:U?Int|Float|S?Bit|PackedReal)\d+U?)$", name)
        m !== nothing && (d[lowercase(m.captures[1])] = T)
        m = match(r"^d(?:Sparse|Rle)(U?Int|Real|Str)(\d+)$", name)
        m === nothing && continue
        kind, bits = m.captures
        T <: GDSSpArray && (d["sp.$(lowercase(kind))$bits"] = T)
        T <: GDSRLEArray && kind != "Str" &&
            (d["rle.$(kind == "Real" ? "float" : lowercase(kind))$bits"] = T)
    end
    for (U, suffix) in ((UInt8, ""), (UInt16, "16"), (UInt32, "32"))
        d["string$suffix"] = GDSString{U}
        d["cstring$suffix"] = GDSCString{U}
        d["fstring$suffix"] = GDSFixedStr{U}
    end
    for (name, alias) in ("char" => "int8", "raw" => "int8", "int" => "int32",
            "integer" => "int32", "float" => "float32", "single" => "float32",
            "numeric" => "float64", "double" => "float64", "character" => "string",
            "sp.int" => "sp.int32", "sp.real" => "sp.real64", "rle.int" => "rle.int32",
            "rle.float" => "rle.float32", "rle.real" => "rle.float64",
            "rle.double" => "rle.float64")
        d[name] = d[alias]
    end
    d["vl_int"] = GDSVLInt; d["vl_uint"] = GDSVLUInt
    d["rle.string"] = GDSRLEArray{String}
    d
end

"""
    storage_type(A, storage="") -> array type

The array type for writing `A`: given by `storage`, an R-style name such as
"bit2" (not case-sensitive) or an on-disk class name such as "dBit2", or else by
the element type of `A`.
"""
function storage_type(A::AbstractArray, storage::AbstractString="")
    if isempty(storage)
        T = eltype(A)
        T <: AbstractString && return GDSString{UInt8}
        haskey(CLASS_NAMES, GDSArray{T}) && return GDSArray{T}
        throw(GDSArrayError("Cannot infer the GDS storage of the element type $T; " *
                            "use the argument `storage`"))
    end
    T = get(STORAGE_TYPES, lowercase(storage), get(CLASS_TYPES, storage, nothing))
    T === nothing && throw(GDSArrayError("Unknown storage '$storage'"))
    return T
end

"""Human-readable storage label, as in gdsfmt, e.g. "Int32"."""
storage_label(n::AbstractGDSObj) = String(chopprefix(class_name(n), "d"))

# ---------------------------------------------------------------------------
# File
# ---------------------------------------------------------------------------

"""
A GDS file, see [`open_gds`](@ref) and [`create_gds`](@ref) (C++ `CdGDSFile`).
"""
mutable struct GDSFile
    filename::String
    readonly::Bool
    blocks::BlockCollection
    root::GDSRoot
end

"""
Description of a GDS node, returned by [`objdesp_gdsn`](@ref). The fields have the
same values as those of `objdesp.gdsn` in gdsfmt.
"""
struct type_infogdsn
    name::String
    fullname::String            # path from the root
    storage::String             # class name in the file, e.g. "dInt32"
    trait::String               # storage type, e.g. "Int32"; the linked file of a virtual folder
    gds_type::String            # "Label", "Folder", "VFolder", "Raw", "Integer", "Factor",
                                # "Logical", "Real", "String" or "Unknown"
    dim::Vector{Int64}
    encoder::String             # compression method, e.g. "LZMA_ra"; empty if none
    compress::String            # ... with its options, e.g. "LZMA_RA.def:256K"
    cpratio::Float64            # compression ratio, NaN without compression
    size::Int64                 # bytes of the data in the file, -1 if the node has none
    good::Bool                  # whether the data can be read; if not, see `message`
    hidden::Bool
    message::String
end

# Other names, used by the first versions of this package
const type_gdsfile = GDSFile
const type_gdsnode = AbstractGDSObj
