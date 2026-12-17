# Network & Cloud Files

CoreArrayGDS can open a GDS file directly from a URL, reading it over **HTTP range
requests** so that only the bytes actually accessed are fetched — the whole file
is never downloaded. This is the CoreArrayGDS equivalent of gdsfmt's `gdscloud`
extension (the `CdCallbackStream` / `GDS_File_Open_Callback` backend), and it
falls out naturally from CoreArrayGDS's seek-based architecture: a network file is just
a seekable stream whose `seek`+`read` are served by HTTP `Range` requests.

```@contents
Pages = ["network.md"]
Depth = 2
```

## Opening a file from a URL

Pass an `http://` or `https://` URL to [`open_gds`](@ref) exactly as you would a
local path. Network files are always **read-only**.

```julia
using CoreArrayGDS

f = open_gds("https://example.org/data/study.gds")

ls_gdsn(f)
read_gdsn(index_gdsn(f, "sample.id"))

# a sub-block read fetches only the bytes spanning the selection
geno = index_gdsn(f, "genotype")
read_gdsn(geno, [1, 1], [-1, 100])     # first 100 samples, all SNPs

close_gds(f)
```

The same presigned-URL form works for the major object stores, since S3, Google
Cloud Storage, and Azure Blob all serve range-capable HTTPS URLs:

```julia
open_gds("https://my-bucket.s3.amazonaws.com/study.gds?X-Amz-Signature=...")
```

The server must support byte ranges (respond `206 Partial Content` to a `Range`
request and report `Content-Length` on `HEAD`). If a server ignores the range
and returns the whole body (`200 OK`) for an offset read, CoreArrayGDS raises an error
rather than silently downloading everything.

## How much is transferred

Reads are served from an aligned, fixed-size **chunk cache** (256 KB chunks, an
8 MB LRU by default). Two access patterns dominate when opening a GDS file, and
the cache is tuned for both:

- **the tree scan** when the file is opened bounces between the block headers at
  the start of the file and the directory near the end — both regions stay
  resident in the cache, so the scan costs a couple of requests, not one per
  block;
- **sub-block reads** ([`read_gdsn`](@ref) with `start`/`count`,
  [`readex_gdsn`](@ref), and [`apply_gdsn`](@ref) over the last margin) fetch
  only the byte span covering the selection.

For fixed-per-element nodes — dense numeric (`dInt*`, `dUInt*`, `dFloat32/64`),
bit-packed (`dBit*`, `dSBit*`), packed reals (`dPackedReal*`) and fixed-length
strings (`dFStr*`) — that are uncompressed or random-access compressed (`*_ra`), a
[`read_gdsn`](@ref) sub-block reads only the relevant bytes: when the requested
hyper-rectangle is contiguous on disk it is one span (e.g. a 5×5 corner of a
16 MB matrix → a single chunk, not the whole array); when it is *not* contiguous —
a thin row-slice of a wide column-major matrix, whose bounding span would cover
almost the entire array — only the selected first-dimension spans are read, so
peak memory and I/O stay proportional to the result, not to the bounding box.
Bit-packed spans need not begin on a byte boundary: the covering byte range is
read and decoding resumes at the in-byte bit offset, so a single-sample column of
a `dBit2` genotype matrix is read without touching the rest of the matrix.

[`readex_gdsn`](@ref) (a per-dimension Cartesian selection) goes further on these
fixed-per-element nodes: it reads only the **selected** parts of the array, the
equivalent of gdsfmt's `IterRDataEx` (select-while-reading). Parts that are at most
about 1000 elements apart are read at once, as a read of their own would take longer
than decoding what is between them. Selecting columns 1 and 5000 of a 100 MB matrix transfers
only those two columns plus the directory (a few hundred KB), not the
column-1-to-5000 bounding span. For `*_ra`-compressed nodes the selected slices
are served by a block reader that keeps decoded blocks (LRU) until the file is
closed, so a block spanning several selected slices, or several calls, is
decompressed only once (which gdsfmt's forward-only RA reader cannot do).

### Variable-length types

The *variable-length* storage types — variable-length integers (`dVL_Int`,
`dVL_UInt`), sparse arrays (`dSparse*`) and variable strings (`dStr*`, `dVStr*`)
— have no fixed per-element stride, so they cannot be byte-ranged directly.
Following gdsfmt, CoreArrayGDS gives them *coarse* random access, uncompressed or
`*_ra`-compressed: varint and sparse carry an on-disk checkpoint index (one entry
per 65536 records, the byte position of that boundary), and a
`read_gdsn(start, count)` seeks to the nearest checkpoint and forward-decodes only
the requested range rather than the whole stream. Of an array with several
dimensions, whole slices of the last dimension are decoded. The on-disk indexes are
written into files CoreArrayGDS creates, so gdsfmt/R can random-access large
CoreArrayGDS-written variable-length arrays too.

Variable strings have no index on disk. The positions of the strings passed by a
read are kept in memory (the analogue of gdsfmt's `CdStreamIndex`), so reading a
node from front to back is cheap, but the first read near the end has to scan the
data before it.

Run-length encoded arrays (`dRle*`) have such an index as well, and are read in part
whatever their dimensions, uncompressed or `*_ra`-compressed, by `read_gdsn`,
`readex_gdsn` and `apply_gdsn`.

!!! note "Use the random-access codecs"
    Non-`_ra` compression (e.g. `ZIP`, `LZMA`, `LZ4`) stores the data as one
    stream that can only be decoded from the beginning, so a sub-block read of a
    such a node must fetch and decode the whole stream. For files you intend to
    read remotely, prefer the `*_RA` variants (`ZIP_RA`, `LZMA_RA`, `LZ4_RA`),
    which compress in independent blocks and keep sub-block reads cheap.

## Custom URL schemes (`s3://`, `gs://`, `az://`)

To open files by a cloud-native URL scheme — for instance to inject credentials,
presign on the fly, or go through a cloud SDK — register a handler with
[`register_url_handler`](@ref). A handler maps a URL to any read-only, seekable
`IO`; the simplest handlers presign to an HTTPS URL and return a `CoreArrayGDS.CloudStream`.

```julia
using CoreArrayGDS

# Resolve s3://bucket/key by presigning to an HTTPS URL (pseudo-code).
register_url_handler("s3", url -> begin
    m = match(r"^s3://([^/]+)/(.+)$", url)
    bucket, key = m.captures[1], m.captures[2]
    https = presign(bucket, key)          # your presigning logic / SDK call
    CoreArrayGDS.CloudStream(https)
end)

f = open_gds("s3://my-bucket/study.gds")
read_gdsn(index_gdsn(f, "genotype"), [1, 1], [-1, 100])
close_gds(f)
```

A handler may also return a fully custom `IO` (one backed by a cloud SDK's
ranged-download API, say) as long as it implements `seek`, `position`, `read`,
`eof`, and `close`. http/https are built in; registering a handler for them
overrides the built-in behaviour.

If extra HTTP headers are needed (an `Authorization` bearer token, for example),
construct the stream with them directly:

```julia
register_url_handler("myapi", url ->
    CoreArrayGDS.CloudStream(replace(url, "myapi://" => "https://api.example.org/");
                       headers = ["Authorization" => "Bearer $(ENV["TOKEN"])"]))
```

## API

```@docs
register_url_handler
```
