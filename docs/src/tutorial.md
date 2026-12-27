# Tutorial (Vignette)

This walkthrough covers the full workflow: creating files, navigating and
reading nodes, writing every storage type, compression, and in-place editing.
It mirrors the style of the gdsfmt R vignette so users moving from R will find
familiar function names.

```@contents
Pages = ["tutorial.md"]
Depth = 2
```

## The GDS data model

A GDS file is a tree:

```
/                        (root folder)
├── samples              (a 1-D array node)
├── genotype             (a 2-D array node)
└── annotation           (a sub-folder)
    ├── id
    └── position
```

Each **node** (`gdsn`) is either a *folder* or an *array*. An array node has:

- a **storage type** (e.g. `Int32`, a bit-packed `dBit2`, a fixed-length string),
- **dimensions** (1-D vector, 2-D matrix, …),
- optional **compression**, and
- optional **attributes** (named scalar/vector/string metadata).

## Creating a file

`create_gds` returns a writable file handle. Add nodes with `add_gdsn`, folders
with `addfolder_gdsn`, and finish with `close_gds`, which serialises the file to
disk.

```julia
using CoreArrayGDS

f = create_gds("demo.gds")

add_gdsn(f, "samples", ["NA001", "NA002", "NA003", "NA004"])
add_gdsn(f, "int_vector", Int32[10, 20, 30])
add_gdsn(f, "matrix", reshape(Int32.(1:12), 3, 4))

annot = addfolder_gdsn(f, "annotation")
add_gdsn(annot, "id", Int32[1, 2, 3])

close_gds(f)
```

`add_gdsn(parent, name, value)` accepts any Julia `AbstractArray` (a scalar is
treated as a length-1 vector). The on-disk storage type is inferred from
`eltype(value)` unless you pass `storage=` (see
[Storage Types & Compression](@ref)).

## Opening and navigating

```julia
f = open_gds("demo.gds")

root_gdsn(f)                 # the root folder node
ls_gdsn(f)                   # names of top-level nodes
ls_gdsn(index_gdsn(f, "annotation"))   # names inside a sub-folder
```

Locate a node by a `/`-separated path with `index_gdsn`:

```julia
n = index_gdsn(f, "annotation/id")
name_gdsn(n)                 # "id"
name_gdsn(n, true)           # "/annotation/id"  (full path)
getfolder_gdsn(n)            # the containing folder node
```

## Describing a node

`objdesp_gdsn` returns a description struct ([`type_infogdsn`](@ref)):

```julia
d = objdesp_gdsn(index_gdsn(f, "matrix"))
d.storage     # "dInt32"  (the class name in the file)
d.trait       # "Int32"
d.gds_type    # "Integer"
d.dim         # [3, 4]
d.encoder     # ""        (compression method, e.g. "LZMA_ra", empty if uncompressed)
d.compress    # ""        (... with its options, e.g. "LZMA_RA.def:256K")
d.cpratio     # compression ratio, NaN if uncompressed
d.size        # 48        (bytes used in the file)
d.good        # whether CoreArrayGDS can read this node
```

## Reading data

`read_gdsn` returns the node's data as a Julia array, shaped to its dimensions
and decompressed if necessary:

```julia
read_gdsn(index_gdsn(f, "int_vector"))     # Int32[10, 20, 30]
read_gdsn(index_gdsn(f, "matrix"))         # 3×4 Matrix{Int32}
read_gdsn(index_gdsn(f, "samples"))        # 4-element Vector{String}
```

### Reading a sub-block

Pass `start` and `count` (1-based, in dimension order; a `count` of `-1` means
"to the end") to read only part of a large array:

```julia
m = index_gdsn(f, "matrix")
read_gdsn(m, [1, 2], [2, 2])     # rows 1:2, columns 2:3
read_gdsn(m, [2, 1], [-1, -1])   # from (2,1) to the end
```

### Selection read (`readex_gdsn`)

`readex_gdsn` (the equivalent of R's `readex.gdsn`) reads a *per-dimension
selection* — one selector per dimension, each a `Bool` mask, a vector of indices,
or `nothing` for "all". For fixed-width or run-length encoded elements
(uncompressed or `*_ra`) it reads only the *selected* parts and skips large unselected ones, like
gdsfmt's `IterRDataEx`; for other nodes it reads the bounding region and selects in
memory:

```julia
readex_gdsn(m, ([true,false,true], [false,true,true,false]))  # rows 1,3 × cols 2,3
readex_gdsn(m, ([1,3], [2,3]))                                # same, by index
readex_gdsn(m, ([false,true,false], nothing))                # all of row 2
```

### Applying a function over a margin

`apply_gdsn` iterates a margin (R's `apply.gdsn`). Over the last dimension of an
array with fixed-width or run-length encoded elements, it reads a few slices at a
time, so the whole array is never held in memory.
`clusterapply_gdsn` is the parallel version (R's `clusterApply.gdsn`), using
Julia threads — start Julia with `-t N`:

```julia
apply_gdsn(m, 2, sum; as_is="double")          # column sums, streaming
clusterapply_gdsn(m, 2, sum; as_is="double")   # same, across threads
```

## Attributes

Attributes are named metadata attached to a node. Write them with
`put_attr_gdsn`, read them with `get_attr_gdsn`:

```julia
f = create_gds("attr.gds")
n = add_gdsn(f, "x", Int32[1, 2, 3])
put_attr_gdsn(n, "label", "a measurement")
put_attr_gdsn(n, "scale", 2.5)
put_attr_gdsn(n, "codes", Int32[10, 20, 30])
close_gds(f)

f = open_gds("attr.gds")
get_attr_gdsn(index_gdsn(f, "x"))
# ["label" => "a measurement", "scale" => 2.5, "codes" => Any[10, 20, 30]]
close_gds(f)
```

Attribute values may be integers, floats, booleans, strings, or vectors of
these.

## Compression

Pass `compress=` to `add_gdsn`. The random-access (`*_RA`) variants compress in
independent blocks so the data can still be read in slices:

```julia
f = create_gds("comp.gds")
add_gdsn(f, "a", Int32.(1:100_000); compress="ZIP_RA")
add_gdsn(f, "b", Float64.(1:50_000); compress="LZMA_RA")
add_gdsn(f, "c", Int32.(1:100_000); compress="LZ4_RA")
close_gds(f)
```

A level and a block size can be given too, e.g. `compress="LZMA_RA.max:1M"`. See
[Storage Types & Compression](@ref) for the full list.

## In-place editing

Open a file with `readonly=false` to edit it incrementally. Adding a node
appends new blocks (reusing freed space) and updates only the parent folder's
directory — the rest of the file is untouched, so this is cheap even for
multi-gigabyte files.

```julia
f = open_gds("demo.gds", false)            # read-write

add_gdsn(f, "new_node", Int32[7, 8, 9])    # append a node
delete_gdsn(index_gdsn(f, "int_vector"))   # remove a node (frees its blocks)
rename_gdsn(index_gdsn(f, "matrix"), "mat")
n = index_gdsn(f, "mat")
put_attr_gdsn(n, "note", "renamed")        # add an attribute
delete_attr_gdsn(n, "note")                # remove it again

close_gds(f)
```

`delete_gdsn` on a folder also removes its descendants. Freed space is reused by
later `add_gdsn` calls in the same or a future session.

### More editing operations

Other gdsfmt-style operations work on an open (read-write) file:

```julia
write_gdsn(n, newvalues)              # overwrite a node's data
append_gdsn(n, more)                  # append along the last dimension
setdim_gdsn(n, [4, 3])                # reshape (same element count)
permdim_gdsn(n, [2, 1])              # transpose / permute dimensions
compression_gdsn(n, "LZMA_RA")        # change a node's compression
assign_gdsn(dest, src)                # copy one node's data into another
moveto_gdsn(n, target; relpos="into") # relocate a node
copyto_gdsn(n, other_file)            # copy a node (subtree) to another file
addfile_gdsn(f, "log", "run.log")     # store a file as a stream-container node
getfile_gdsn(index_gdsn(f, "log"), "out.log")   # extract it again
```

Introspection helpers: `cnt_gdsn` (child count), `exist_gdsn` (path exists?),
`is_sparse_gdsn`, and `diagnosis_gds` / `system_gds` / `showfile_gds`.

### Building a compressed node incrementally

A compressed node can be built with `append_gdsn` without holding all the data in
memory — each block is compressed and written as it fills. The node is not
readable until `readmode_gdsn` finalizes the compression:

```julia
# create the (empty) compressed node, then build it on an editable handle
w = create_gds("out.gds"); add_gdsn(w, "geno", Int32[]; compress="LZMA_RA"); close_gds(w)

f = open_gds("out.gds", false)
n = index_gdsn(f, "geno")
for chunk in data_chunks            # e.g. one chunk per file read
    append_gdsn(n, chunk)
end
readmode_gdsn(n)                    # flush + finalize the compressed blocks
close_gds(f)
```

If this takes long, `sync_gds(f)` can be called from time to time: the data appended so
far can then be read from the file even if Julia stops before it is closed.


## Defragmenting

Repeated edits can leave unused gaps. `cleanup_gds` rewrites the file compactly,
streaming the data so it stays memory-bounded even for huge files:

```julia
cleanup_gds("demo.gds")
```

## Closing files

Always `close_gds` to flush writes and release the file handle. For read handles
this releases the underlying file descriptor; for editors it flushes pending
writes.

```julia
f = open_gds("demo.gds")
# ... work ...
close_gds(f)
```
