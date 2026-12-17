# Interoperability with R

CoreArrayGDS.jl implements the same binary format as the R/Bioconductor package
[gdsfmt](https://bioconductor.org/packages/gdsfmt). Files are fully
interchangeable in **both directions** — and this is verified by the test suite,
which writes files with CoreArrayGDS and reads them back with R's `gdsfmt` (and the
reverse).

## Function name mapping

The CoreArrayGDS API deliberately mirrors gdsfmt's R function names (with `.` replaced
by `_`):

| R (gdsfmt) | CoreArrayGDS.jl |
|:--|:--|
| `createfn.gds` | `create_gds` |
| `openfn.gds` | `open_gds` |
| `closefn.gds` | `close_gds` |
| `add.gdsn` | `add_gdsn` |
| `addfolder.gdsn` | `addfolder_gdsn` |
| `index.gdsn` | `index_gdsn` |
| `ls.gdsn` | `ls_gdsn` |
| `name.gdsn` | `name_gdsn` |
| `objdesp.gdsn` | `objdesp_gdsn` |
| `read.gdsn` | `read_gdsn` |
| `put.attr.gdsn` / `get.attr.gdsn` | `put_attr_gdsn` / `get_attr_gdsn` |
| `delete.gdsn` / `rename.gdsn` | `delete_gdsn` / `rename_gdsn` |
| `cleanup.gds` | `cleanup_gds` |

The `storage=` and `compress=` argument values are identical to gdsfmt's.

## Example: write in Julia, read in R

```julia
# Julia
using CoreArrayGDS
f = create_gds("shared.gds")
add_gdsn(f, "x", Int32.(1:100); compress="LZMA_RA")
close_gds(f)
```

```r
# R
library(gdsfmt)
f <- openfn.gds("shared.gds")
read.gdsn(index.gdsn(f, "x"))    # 1:100
closefn.gds(f)
```

## Notes and caveats

- **Integers wider than 32 bits.** R has no native 64-bit integer, so reading an
  `Int64` GDS node in R may truncate to 32 bits (this is a property of R/gdsfmt,
  not of the file). CoreArrayGDS reads the full 64-bit values.
- **1-D sparse arrays.** Older gdsfmt versions had a bug where `read.gdsn` on a
  *1-D* sparse node returned only the first non-zero element. CoreArrayGDS always reads
  1-D sparse data correctly; the bug has been reported and fixed upstream.
- **String encodings.** Generating non-ASCII test files from R requires a UTF-8
  locale (e.g. `LC_ALL=en_US.UTF-8`); otherwise R may escape the bytes before
  gdsfmt stores them. CoreArrayGDS reads exactly what is stored.
