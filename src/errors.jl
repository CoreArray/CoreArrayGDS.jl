# Exceptions. One type per error family of the CoreArray library (the `Err*`
# classes), all below `CoreArrayError`, so callers can catch either one family
# or everything this package throws.

"""Root of the exceptions thrown by this package (C++ `ErrCoreArray`)."""
abstract type CoreArrayError <: Exception end

"""Opening, creating or closing a GDS file failed (C++ `ErrGDSFile`)."""
struct GDSFileError <: CoreArrayError
    msg::String
end

"""An operation on a GDS node is invalid (C++ `ErrGDSObj`)."""
struct GDSObjError <: CoreArrayError
    msg::String
end

"""Reading or writing the data of an array node failed (C++ `ErrArray`)."""
struct GDSArrayError <: CoreArrayError
    msg::String
end

"""The block structure of a GDS file is invalid (C++ `ErrStream`)."""
struct StreamError <: CoreArrayError
    msg::String
end

"""Serialized metadata of a GDS file is invalid (C++ `ErrSerial`)."""
struct SerialError <: CoreArrayError
    msg::String
end

"""Compressed data are invalid or cannot be decoded (C++ `ErrRecodeStream`)."""
struct RecodeStreamError <: CoreArrayError
    msg::String
end

Base.showerror(io::IO, e::CoreArrayError) = print(io, nameof(typeof(e)), ": ", e.msg)
