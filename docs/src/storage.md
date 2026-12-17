# Storage Types & Compression

## Storage types

The on-disk *storage class* of an array node determines how its elements are
encoded. By default CoreArrayGDS infers it from the Julia `eltype`, but you can request
a specific class with the `storage=` argument to [`add_gdsn`](@ref). The
`storage=` value is the gdsfmt-style alias (left column).

### Dense numeric

| `storage=` | on-disk class | Julia type |
|:--|:--|:--|
| `"int8"`  / `"uint8"`  | `dInt8` / `dUInt8`   | `Int8` / `UInt8` |
| `"int16"` / `"uint16"` | `dInt16` / `dUInt16` | `Int16` / `UInt16` |
| `"int24"` / `"uint24"` | `dInt24` / `dUInt24` | `Int32` / `UInt32` |
| `"int32"` / `"uint32"` | `dInt32` / `dUInt32` | `Int32` / `UInt32` |
| `"int64"` / `"uint64"` | `dInt64` / `dUInt64` | `Int64` / `UInt64` |
| `"float32"` | `dFloat32` | `Float32` |
| `"float64"` / `"double"` | `dFloat64` | `Float64` |

### Strings (UTF-8 / UTF-16 / UTF-32)

| `storage=` | on-disk class | description |
|:--|:--|:--|
| `"string"`  / `"string16"`  / `"string32"`  | `dStr8/16/32`  | variable length, indexed |
| `"cstring"` / `"cstring16"` / `"cstring32"` | `dVStr8/16/32` | variable length, NUL-terminated |
| `"fstring"` / `"fstring16"` / `"fstring32"` | `dFStr8/16/32` | fixed length (padded) |

All variants accept arbitrary Unicode (UTF-16 surrogate pairs are handled).

### Bit-packed integers

Sub-byte integers, packed contiguously — ideal for genotypes (a diploid SNP fits
in 2 bits):

| `storage=` | on-disk class | bits |
|:--|:--|:--|
| `"bit1"` … `"bit15"`   | `dBit1` … `dBit15`   | 1–15, unsigned |
| `"sbit2"` … `"sbit15"` | `dSBit2` … `dSBit15` | 2–15, signed |

As in gdsfmt, `"bit8"`, `"bit16"`, `"bit24"`, `"bit32"` and `"bit64"` are other names
of `"uint8"` … `"uint64"`, and the same for `"sbit8"` … and `"int8"` …; there are no
other widths.

```julia
add_gdsn(f, "genotype", UInt8.(rand(0:3, 1000)); storage="bit2")
```

### Quantized reals

Floating-point values stored as scaled integers (lossy), with `NaN` for missing:

| `storage=` | on-disk class | int width |
|:--|:--|:--|
| `"packedreal8"`  (+`"u"`) | `dPackedReal8` (+`U`)  | 8-bit |
| `"packedreal16"` (+`"u"`) | `dPackedReal16` (+`U`) | 16-bit |
| `"packedreal24"` (+`"u"`) | `dPackedReal24` (+`U`) | 24-bit |
| `"packedreal32"` (+`"u"`) | `dPackedReal32` (+`U`) | 32-bit |

### Sparse arrays

Run-length-encoded zeros with explicit non-zeros — efficient for mostly-zero
matrices:

| `storage=` | on-disk class |
|:--|:--|
| `"sp.int8"` … `"sp.int64"`, `"sp.uint8"` … | `dSparseInt8` … |
| `"sp.real32"` / `"sp.real64"` | `dSparseReal32` / `dSparseReal64` |

### Variable-length integers

| `storage=` | on-disk class | encoding |
|:--|:--|:--|
| `"vl_int"`  | `dVL_Int`  | zig-zag varint (signed) |
| `"vl_uint"` | `dVL_UInt` | varint (unsigned) |

## Compression

Pass `compress=` to [`add_gdsn`](@ref). Compression composes with any storage
type (e.g. compressed bit-packed genotypes).

| `compress=` | algorithm | random access |
|:--|:--|:--|
| `"ZIP"`     | DEFLATE (zlib) | no |
| `"ZIP_RA"`  | DEFLATE, block-indexed | yes |
| `"LZMA"`    | xz / LZMA | no |
| `"LZMA_RA"` | LZMA, block-indexed | yes |
| `"LZ4_RA"`  | LZ4, block-indexed | yes |

The `*_RA` ("random access") variants compress in independent blocks, allowing
slice reads of compressed arrays. They are the recommended choice for large
data. (Non-RA `"LZ4"` is not supported — use `"LZ4_RA"`.)

```julia
# typical genomics layout: 2-bit genotypes, LZMA random-access compression
add_gdsn(f, "genotype", geno; storage="bit2", compress="LZMA_RA")
```

## Not yet supported

- Run-length encoded arrays (`"rle.int32"`, ..., added in gdsfmt 1.49.12): such
  nodes are shown, but their data cannot be read or written.
- Non-RA `"LZ4"` compression.
