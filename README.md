# CoreArrayGDS.jl

[![CI](https://github.com/CoreArray/CoreArrayGDS.jl/actions/workflows/CI.yml/badge.svg)](https://github.com/CoreArray/CoreArrayGDS.jl/actions/workflows/CI.yml)
[![Docs](https://img.shields.io/badge/docs-stable-blue.svg)](https://CoreArray.github.io/CoreArrayGDS.jl)

Pure-Julia **reader and writer** for **CoreArray Genomic Data Structure (GDS)**
files, the file format behind the R/Bioconductor
[`gdsfmt`](https://github.com/zhengxwen/gdsfmt) / SNPRelate / SeqArray packages.
It is a port of the CoreArray C++ library to Julia, and **does not need the C++
library** itself.

v0.2, renamed from `jugds` in Dec 2026 (v0.1 was `jugds`, an interface to the
CoreArray C++ library)

It reads and writes dense numeric arrays, UTF-8 strings, sub-byte bit-packed integers,
quantized reals, sparse and run-length encoded arrays and variable-length integers,
with `ZIP`, `LZMA` or `LZ4` compression, and edits files in place. Data are read by
seeking, so it works on GDS files of hundreds of gigabytes.

**Documentation**: https://corearray.github.io/CoreArrayGDS.jl, e.g. the
[tutorial](https://corearray.github.io/CoreArrayGDS.jl/dev/tutorial/), the
[storage types and compression](https://corearray.github.io/CoreArrayGDS.jl/dev/storage/) and the
[API reference](https://corearray.github.io/CoreArrayGDS.jl/dev/api/).

## Install

```julia
import Pkg
Pkg.add(url="https://github.com/CoreArray/CoreArrayGDS.jl.git")
```

It requires Julia >= 1.10, and no C/C++ compiler.

## Usage

```julia
using CoreArrayGDS

# create a file
f = create_gds("data.gds")
add_gdsn(f, "sample", ["S1", "S2", "S3"])
n = add_gdsn(f, "geno", rand(0:2, 3, 1000); storage="bit2", compress="LZMA_RA")
put_attr_gdsn(n, "label", "genotypes")
close_gds(f)                     # required to complete the file

# read it
f = open_gds("data.gds")
ls_gdsn(f)                       # names of top-level nodes
n = index_gdsn(f, "geno")        # locate a node by path
x = read_gdsn(n)                 # read the full array
x = read_gdsn(n, [1,1], [3,5])   # read a sub-block: start + count (1-based)
close_gds(f)

# edit it in place
f = open_gds("data.gds", false)  # readonly=false
rename_gdsn(index_gdsn(f, "sample"), "sample.id")
add_gdsn(f, "position", Int32.(1:1000); compress="ZIP_RA")
close_gds(f)
```

The functions are named after those of the R package gdsfmt, e.g. `read_gdsn` for
`read.gdsn`. A file is a `GDSFile`, and its nodes are subtypes of `AbstractGDSObj`,
e.g. `GDSFolder`, `GDSArray{Int32}` or `GDSUnsignedBit{2}`. They follow the classes
of the CoreArray C++ library, with `GDS` in place of the `Cd` prefix.

## Compatibility with gdsfmt

All storage types and compression methods of gdsfmt 1.50 are supported. The tests write
each of them in R and read it in Julia, and the reverse, and edit the files of one side
with the other (`test/crosstest.jl`, run if R and gdsfmt are installed).

## Not yet supported

- Opening the file linked by a virtual folder.

## Citation

#### Original papers (implemented in R/Bioconductor):

Zheng X, Levine D, Shen J, Gogarten SM, Laurie C, Weir BS (2012). A High-performance Computing Toolset for Relatedness and Principal Component Analysis of SNP Data. *Bioinformatics*. [DOI: 10.1093/bioinformatics/bts606](http://dx.doi.org/10.1093/bioinformatics/bts606).

Zheng X, Gogarten S, Lawrence M, Stilp A, Conomos M, Weir BS, Laurie C, Levine D (2017). SeqArray -- A storage-efficient high-performance data format for WGS variant calls. *Bioinformatics*. [DOI: 10.1093/bioinformatics/btx145](http://dx.doi.org/10.1093/bioinformatics/btx145).

## Use of AI

The Julia code was ported from the author's CoreArray C++ library, the engine of
gdsfmt, with the help of an AI model (Claude Opus). The tests compare it with gdsfmt
in both directions.

## License

GNU **LGPL-3** — see [`LICENSE`](LICENSE) (LGPL-3 text + attribution) and
[`COPYING`](COPYING) (the GPL-3 text it builds on).

Copyright © 2015–2026 Xiuwen Zheng. CoreArrayGDS.jl is a pure-Julia port, by the
original author, of the GDS file-format layer of the
[`gdsfmt`](https://github.com/zhengxwen/gdsfmt) / CoreArray C++ library, released
under the same license as that work.

## Also See

[SeqArrayGDS.jl](https://github.com/CoreArray/SeqArrayGDS.jl): data manipulation of whole-genome sequencing variants in Julia
