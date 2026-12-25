"""
    CoreArrayGDS

Reading and writing CoreArray Genomic Data Structure (GDS) files in pure Julia,
the file format of the R/Bioconductor packages `gdsfmt`, SNPRelate and SeqArray.

A file is opened by [`open_gds`](@ref) or created by [`create_gds`](@ref), which
return a [`GDSFile`](@ref). Its nodes are subtypes of [`AbstractGDSObj`](@ref):
folders such as [`GDSFolder`](@ref) and arrays such as [`GDSArray`](@ref). The
functions are named after those of gdsfmt, e.g. [`read_gdsn`](@ref) for
`read.gdsn`.
"""
module CoreArrayGDS

# types: files and nodes, after the classes of the CoreArray library
export GDSFile, AbstractGDSObj, AbstractGDSObjPipe,
    AbstractGDSFolder, GDSFolder, GDSRoot, GDSVirtualFolder,
    GDSLabel, GDSUnknown, GDSStreamContainer,
    AbstractGDSArray, GDSArray, GDSUnsignedBit, GDSSignedBit, GDSPackedReal,
    GDSSpArray, GDSRLEArray, GDSVLInt, GDSVLUInt, GDSFixedStr, GDSCString, GDSString,
    CoreArrayError, GDSFileError, GDSObjError, GDSArrayError,
    type_gdsfile, type_gdsnode, type_infogdsn,
    # files
    open_gds, create_gds, close_gds, sync_gds, cleanup_gds,
    # navigation and description
    root_gdsn, name_gdsn, ls_gdsn, index_gdsn, getfolder_gdsn, objdesp_gdsn,
    get_attr_gdsn, cnt_gdsn, exist_gdsn, is_sparse_gdsn,
    # reading
    read_gdsn, readex_gdsn, apply_gdsn, clusterapply_gdsn, getfile_gdsn,
    # writing and editing
    add_gdsn, addfolder_gdsn, addfile_gdsn, put_attr_gdsn, delete_attr_gdsn,
    rename_gdsn, delete_gdsn, moveto_gdsn, copyto_gdsn, assign_gdsn,
    write_gdsn, append_gdsn, readmode_gdsn, unload_gdsn,
    compression_gdsn, setdim_gdsn, permdim_gdsn,
    # diagnostics and summaries
    diagnosis_gds, system_gds, showfile_gds,
    digest_gdsn, summarize_gdsn, is_element_gdsn,
    # network / cloud files
    register_url_handler

include("errors.jl")
include("lowio.jl")
include("writeio.jl")
include("blockstream.jl")
include("serialize.jl")
include("pipe.jl")
include("compress.jl")
include("types.jl")
include("nodetree.jl")
include("bitpack.jl")
include("storage.jl")
include("encode.jl")
include("read.jl")
include("rle.jl")
include("api.jl")
include("edit.jl")
include("extra.jl")
include("remote.jl")

end # module
