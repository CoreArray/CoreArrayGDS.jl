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

It reads and writes dense numeric arrays, all UTF-8/16/32 string variants,
sub-byte bit-packed integers, quantized reals, sparse and run-length encoded arrays
and variable-length integers, supports `ZIP`/`LZMA`/`LZ4` compression including the
random-access `*_ra` block format, and edits files in place. Data are read by seeking, so it
works on GDS files of hundreds of gigabytes. The tests exchange files with R's
`gdsfmt` in both directions. See [below](#not-yet-supported) for what is missing.

📖 **Documentation**: build locally with `julia --project=docs docs/make.jl`
(see `docs/`), or read the [Tutorial / Vignette](docs/src/tutorial.md) and
[API reference](docs/src/api.md) directly.

## Install

```julia
import Pkg
Pkg.add(url="https://github.com/CoreArray/CoreArrayGDS.jl.git")
```

It requires Julia >= 1.10, and no C/C++ compiler.

## Usage

```julia
using CoreArrayGDS

f = open_gds("data.gds")

ls_gdsn(f)                       # names of top-level nodes
n = index_gdsn(f, "geno/data")   # locate a node by path
objdesp_gdsn(n)                  # storage type, dimensions, compression, ...

x = read_gdsn(n)                 # read the full array (decompressing if needed)
x = read_gdsn(n, [1,1], [10,5])  # read a sub-block: start + count (1-based)

get_attr_gdsn(n)                 # node attributes as ordered name => value pairs
name_gdsn(n, true)               # full path

close_gds(f)
```

The functions are named after those of the R package gdsfmt, e.g. `read_gdsn` for
`read.gdsn`. A file is a `GDSFile`, and its nodes are subtypes of `AbstractGDSObj`,
e.g. `GDSFolder`, `GDSArray{Int32}` or `GDSUnsignedBit{2}`. They follow the classes
of the CoreArray C++ library, with `GDS` in place of the `Cd` prefix.

A file is displayed as in R:

```julia
f = open_gds(joinpath(pkgdir(CoreArrayGDS), "demo", "data", "ceu_exon.gds"))
```

```
File: CoreArrayGDS/demo/data/ceu_exon.gds (32.5K)
+    [  ] *
|--+ description   [  ] *
|--+ sample.id   { Str8 90 LZMA_ra(35.8%), 258B } *
|--+ variant.id   { Int32 1348 LZMA_ra(16.8%), 906B } *
|--+ position   { Int32 1348 LZMA_ra(64.6%), 3.4K } *
|--+ chromosome   { Str8 1348 LZMA_ra(4.63%), 158B } *
|--+ allele   { Str8 1348 LZMA_ra(16.7%), 902B } *
|--+ genotype   [  ] *
|  |--+ data   { Bit2 2x90x1348 LZMA_ra(26.3%), 15.6K } *
|  |--+ extra.index   { Int32 3x0 LZMA_ra, 19B } *
|  \--+ extra   { Int16 0 LZMA_ra, 19B }
|--+ phase   [  ]
|  |--+ data   { Bit1 90x1348 LZMA_ra(0.91%), 138B } *
|  |--+ extra.index   { Int32 3x0 LZMA_ra, 19B } *
|  \--+ extra   { Bit1 0 LZMA_ra, 19B }
|--+ annotation   [  ]
|  |--+ id   { Str8 1348 LZMA_ra(38.4%), 5.5K } *
|  |--+ qual   { Float32 1348 LZMA_ra(2.26%), 122B } *
|  \--+ filter   { Int32,factor 1348 LZMA_ra(2.26%), 122B } *
\--+ sample.annotation   [  ]
   \--+ family   { Str8 90 LZMA_ra(57.1%), 222B }
```

Reads are **seek-based**: `open_gds` parses only the block table and node tree,
and `read_gdsn` reads just the requested node's bytes — the file is never loaded
whole, so a single node can be read from a file far larger than memory (opening a
200 MB file allocates ~10 KB; reading a small node, a few hundred bytes). Call
`close_gds` to release the file handle.

### Writing

```julia
w = create_gds("out.gds")
add_gdsn(w, "geno", reshape(Int32.(1:12), 3, 4))   # dense numeric array
n = add_gdsn(w, "x", Int32[10,20,30])
put_attr_gdsn(n, "label", "hi"); put_attr_gdsn(n, "scale", 2.5)
g = addfolder_gdsn(w, "grp")
add_gdsn(g, "inside", Int32[7,8,9])
close_gds(w)                                        # required to complete the file
```

Data are written to the file as nodes are added; `close_gds` (or `sync_gds`) writes
the folders, dimensions and attributes. Pass `storage=` to pick a storage type
(e.g. `"bit2"`, `"sp.int32"`, `"packedreal16"`, `"fstring16"`) and `compress=` for
compression (`"ZIP"`, `"ZIP_RA"`, `"LZMA"`, `"LZMA_RA"`, `"LZ4"`, `"LZ4_RA"`), in any
combination (e.g. `add_gdsn(w, "geno", g; storage="bit2", compress="LZMA_RA")`).

### In-place editing

```julia
f = open_gds("data.gds", false)            # readonly=false -> editable
delete_gdsn(index_gdsn(f, "old"))
rename_gdsn(index_gdsn(f, "a"), "a2")
add_gdsn(f, "new", Int32[1,2,3]; compress="ZIP_RA")
close_gds(f)

cleanup_gds("data.gds")                    # defragment
```

Editing is **incremental and seek-based** — `open_gds(fn, false)` parses only the
folder/metadata tree (never loading data), so it scales to files far larger than
memory (>100 GB). Adding a node writes its data and namespace as new block
streams (reusing freed space or appending at EOF) and rewrites only the parent
folder's directory; the rest of the file is untouched. `delete_gdsn` frees a
node's blocks for reuse. Files round-trip in both directions — R `gdsfmt` reads
CoreArrayGDS edits and vice versa. `cleanup_gds` defragments the file (dropping freed
space), streaming each stream old→new in 1 MiB chunks so it too stays
memory-flat regardless of file size.

## Supported in this version

- File container: magic header, block streams (chained/non-contiguous blocks).
- Serialization: name spaces, records, attributes, packed integers/strings, the
  6-bit property-name and 7-bit class-name encodings.
- Node tree: folders, labels, data (array) nodes, hidden flags.
- Attributes: scalar/string/array (`CdAny`) values.
- Storage classes, all that gdsfmt 1.50 has:
  - Dense numeric: `dInt8/dUInt8/…/dInt64/dUInt64` (also 24-bit), `dFloat32/dFloat64`.
  - Strings (UTF-8/16/32): fixed `dFStr8/16/32`, indexed-variable `dStr8/16/32`,
    NUL-terminated `dVStr8/16/32` (UTF-16 surrogate pairs handled).
  - Sub-byte bit-packed integers: `dBit1`..`dBit15` and signed `dSBit2`..`dSBit15`
    (`dBit1`/`dBit2`/`dBit4` have optimized unpackers for genotype-scale data).
  - Quantized reals: `dPackedReal8/16/24/32` and their unsigned `…U` variants
    (sentinel → `NaN`).
  - Sparse arrays: `dSparseInt8/16/32/64`, `dSparseUInt*`, `dSparseReal32/64`.
  - Run-length encoded arrays: `dRleUInt8`, `dRleInt32/64`, `dRleReal32/64`, `dRleStr8`.
  - Variable-length integers: `dVL_Int` (zig-zag), `dVL_UInt`.
- Compression: `ZIP`, `LZ4`, `LZMA` and the random-access `ZIP_ra`, `LZ4_ra`, `LZMA_ra`.

Verified against `gdsfmt` 1.50.1: `test/crosstest.jl` writes every storage type with
every compression in R and reads it in Julia, the other way round, and edits the
files of one side with the other. These tests run if R and gdsfmt are installed.

> Note: while validating, a genuine **gdsfmt bug** surfaced — reading a *1-D*
> sparse node (`sp.int32`/`sp.real64`) via R's `read.gdsn` returns only the
> first non-zero element (2-D sparse is fine). CoreArrayGDS reads 1-D sparse correctly.

## Not yet supported

- Reading a part of a compressed string, sparse or variable-length integer node
  without decompressing all of it.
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

[JSeqArray.jl](https://github.com/CoreArray/JSeqArray.jl): data manipulation of whole-genome sequencing variants in Julia
