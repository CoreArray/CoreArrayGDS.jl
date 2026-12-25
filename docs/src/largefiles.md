# Large Files & Memory

GDS files are often much larger than RAM — whole-genome variant call sets can
reach hundreds of gigabytes. The amount of memory CoreArrayGDS uses depends on how much
data you touch, not on the size of the file.

## Reading

`open_gds` parses only the file's *block table* and *node tree* (small metadata),
seeking past the data — it never loads the file whole. `read_gdsn` reads only the
bytes of the requested node (or sub-block).

```julia
# a 200 MB file with one huge node and one tiny node
f = open_gds("huge.gds")              # allocates only kilobytes
v = read_gdsn(index_gdsn(f, "tiny"))  # reads only the tiny node
close_gds(f)
```

Opening a 200 MB file allocates on the order of kilobytes; reading a small node
allocates a few hundred bytes. The same holds at 200 GB.

To read just part of a large array, use the `start`/`count` arguments of
[`read_gdsn`](@ref). Only that part is read from the file, except for nodes
compressed without random access (`ZIP`, `LZMA`, `LZ4`): the whole node is read and
decompressed first.

Data are best read from front to back. As in gdsfmt, a node that is read in part
keeps the block it decompressed last (random-access compression stores the data in
blocks, usually of 256 KB after compression) and the position where the read ended, and the next read
goes on from there. So a block is decompressed once, however small the parts are and
however many nodes are read in turn. This memory is released by `close_gds`, or for a
node by [`unload_gdsn`](@ref), which is of use if thousands of nodes are read in part.

The position in the file and these blocks belong to the open file: do not read from
one `GDSFile` in several threads at the same time. Open the file once in each thread
instead, as [`clusterapply_gdsn`](@ref) does.

## Incremental editing

`open_gds(file, false)` opens the file for editing without loading data. Adding a
node writes its data and metadata as new block streams — reusing space freed by
deletions, or appending at the end of the file — and rewrites only the parent
folder's directory. Nothing else in the file is read or rewritten.

```julia
f = open_gds("huge.gds", false)
add_gdsn(f, "extra", Int32[1, 2, 3])    # appends ~tens of bytes
delete_gdsn(index_gdsn(f, "old"))       # frees blocks for reuse
close_gds(f)
```

Editing a multi-gigabyte file to add a small node grows it by only the size of
that node's blocks — not a full rewrite.

## Defragmenting

`cleanup_gds` produces a compact copy with freed space removed. It streams each
stream's bytes from the old file to the new one in fixed-size chunks, so it uses
constant memory regardless of file size:

```julia
cleanup_gds("huge.gds")    # memory-flat, even for a 100 GB file
```

## Summary

| Operation | Memory used |
|:--|:--|
| `open_gds` (read or edit) | block table + node tree (metadata only) |
| `read_gdsn` | the requested node / sub-block (exception above), and one decompressed block per node read in part |
| `add_gdsn` / `delete_gdsn` | the affected node + its parent's directory |
| `cleanup_gds` | one fixed-size streaming buffer |

## Closing handles

Call `close_gds` when done. It is required for a file made by `create_gds`: the
folders, dimensions and attributes are written only then, or by `sync_gds`. For
other files, a finalizer will eventually release the file descriptor.
