# CoreArrayGDS.jl

*Pure-Julia reader and writer for CoreArray Genomic Data Structure (GDS) files.*

CoreArrayGDS.jl is a pure-Julia port of the CoreArray C++ library. It reads and writes
the [CoreArray GDS](https://github.com/zhengxwen/gdsfmt) file format, the storage
format behind the R/Bioconductor packages **gdsfmt**, **SNPRelate** and **SeqArray**.
It **does not need the C++ library** itself: the binary format is implemented in
Julia, and compression uses the Julia codec packages (CodecZlib, CodecLz4, CodecXz).

## What is GDS?

A GDS file is a portable, hierarchical container — like a lightweight HDF5
specialised for genomics. It stores a tree of *folders* and *array nodes*
(*"gdsn"* nodes), each holding an N-dimensional array with optional per-node
attributes and compression. GDS is designed for datasets far larger than RAM:
arrays can be read in slices, sub-byte integer packing keeps genotypes compact,
and data is compressed with random access.

## Features

- **Read** dense numeric arrays, the nine UTF-8/16/32 string
  variants, sub-byte bit-packed integers, quantized reals, sparse and run-length
  encoded arrays and variable-length integers — see [Storage Types & Compression](@ref).
- **Write** GDS files with the same storage classes and compression
  (`ZIP`, `LZMA`, `LZ4` and the random-access `ZIP_RA`, `LZMA_RA`, `LZ4_RA`).
- **Edit in place**: add, delete, rename nodes and attributes incrementally.
- **Memory-bounded** for reading, editing and defragmenting — works on files of
  hundreds of gigabytes (see [Large Files & Memory](@ref)).
- **Round-trips with R**: files written or edited by CoreArrayGDS are read by R's
  `gdsfmt`, and vice versa (see [Interoperability with R](@ref)).

## Installation

```julia
import Pkg
Pkg.add(url="https://github.com/CoreArray/CoreArrayGDS.jl.git")
```

## Quick start

```julia
using CoreArrayGDS

# write a file
f = create_gds("example.gds")
add_gdsn(f, "samples", ["S1", "S2", "S3"])
add_gdsn(f, "geno", reshape(Int32.(1:12), 3, 4); compress="LZMA_RA")
g = addfolder_gdsn(f, "annotation")
add_gdsn(g, "id", Int32[101, 102, 103])
close_gds(f)

# read it back
f = open_gds("example.gds")
ls_gdsn(f)                         # ["samples", "geno", "annotation"]
read_gdsn(index_gdsn(f, "geno"))   # 3×4 Matrix{Int32}
close_gds(f)
```

Continue with the [Tutorial (Vignette)](@ref).

## License

LGPL-3, matching the upstream gdsfmt / CoreArray sources.
