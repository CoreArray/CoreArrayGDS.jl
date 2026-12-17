# API Reference

```@meta
CurrentModule = CoreArrayGDS
```

## Types

The types follow the classes of the CoreArray C++ library, with `GDS` in place of
the `Cd` prefix: `CdGDSFile` is `GDSFile`, `CdGDSFolder` is `GDSFolder`, and
`CdInt32` (`CdArray<C_Int32>`) is `GDSArray{Int32}`. `type_gdsfile` and
`type_gdsnode`, the names of earlier versions, are kept as other names of
`GDSFile` and `AbstractGDSObj`.

```
AbstractGDSObj
├─ AbstractGDSFolder
│  ├─ GDSFolder
│  ├─ GDSRoot
│  └─ GDSVirtualFolder
├─ AbstractGDSObjPipe
│  ├─ GDSStreamContainer
│  └─ AbstractGDSArray
│     ├─ GDSArray{T}
│     ├─ GDSUnsignedBit{N}, GDSSignedBit{N}
│     ├─ GDSPackedReal{T}
│     ├─ GDSSpArray{T}, GDSRLEArray{T}
│     ├─ GDSVLInt, GDSVLUInt
│     └─ GDSFixedStr{T}, GDSCString{T}, GDSString{T}
├─ GDSLabel
└─ GDSUnknown
```

```@docs
GDSFile
AbstractGDSObj
AbstractGDSFolder
GDSFolder
GDSRoot
GDSVirtualFolder
GDSLabel
GDSUnknown
AbstractGDSObjPipe
GDSStreamContainer
AbstractGDSArray
GDSArray
GDSUnsignedBit
GDSSignedBit
GDSPackedReal
GDSSpArray
GDSRLEArray
GDSVLInt
GDSVLUInt
GDSFixedStr
GDSCString
GDSString
type_infogdsn
```

## Errors

```@docs
CoreArrayError
GDSFileError
GDSObjError
GDSArrayError
```

## Opening & closing files

```@docs
open_gds
create_gds
close_gds
sync_gds
cleanup_gds
```

## Navigation

```@docs
root_gdsn
ls_gdsn
index_gdsn
name_gdsn
getfolder_gdsn
objdesp_gdsn
cnt_gdsn
exist_gdsn
is_sparse_gdsn
```

## Reading

```@docs
read_gdsn
readex_gdsn
apply_gdsn
clusterapply_gdsn
get_attr_gdsn
```

## Writing & editing

```@docs
add_gdsn
addfolder_gdsn
addfile_gdsn
getfile_gdsn
put_attr_gdsn
delete_gdsn
delete_attr_gdsn
rename_gdsn
moveto_gdsn
copyto_gdsn
assign_gdsn
write_gdsn
append_gdsn
readmode_gdsn
unload_gdsn
setdim_gdsn
permdim_gdsn
compression_gdsn
```

## Diagnostics & data summaries

```@docs
diagnosis_gds
system_gds
showfile_gds
digest_gdsn
summarize_gdsn
is_element_gdsn
```

## Index

```@index
```
