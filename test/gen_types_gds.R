#!/usr/bin/env Rscript
# Generate test/types.gds covering the extended storage classes (bit-packed,
# packed-real, sparse, variable-length int, cstring). Used by runtests.jl.
# Usage: Rscript gen_types_gds.R [output.gds]
suppressMessages(library(gdsfmt))
args <- commandArgs(trailingOnly = TRUE)
fn <- if (length(args) >= 1) args[1] else "types.gds"
if (file.exists(fn)) file.remove(fn)
f <- createfn.gds(fn)

# bit-packed unsigned
add.gdsn(f, "b1",  as.integer(c(0,1,1,0,1,0,0,1,1)),    storage="bit1")
add.gdsn(f, "b2",  as.integer(c(0,1,2,3,0,1,2,3,2)),    storage="bit2")
add.gdsn(f, "b3",  as.integer(c(0,1,5,7,3,2)),          storage="bit3")
add.gdsn(f, "b12", as.integer(c(0,100,2000,4095,1)),    storage="bit12")
add.gdsn(f, "b16", as.integer(c(0,1,65535,32768,255)),  storage="bit16")
# bit-packed signed
add.gdsn(f, "sb2",  as.integer(c(-2,-1,0,1,-2,1)),      storage="sbit2")
add.gdsn(f, "sb7",  as.integer(c(-64,-1,0,63,10)),      storage="sbit7")
add.gdsn(f, "sb12", as.integer(c(-2048,-1,0,2047,5)),   storage="sbit12")
add.gdsn(f, "sb16", as.integer(c(-32768,-1,0,32767,7)), storage="sbit16")
# packed reals (scale-quantized; NA -> NaN)
add.gdsn(f, "pr8",  c(0.1,0.5,-1.2,NA,1.27),   storage="packedreal8")
add.gdsn(f, "pr16", c(0.1234,-3.2,NA,2.0),     storage="packedreal16")
add.gdsn(f, "pr24", c(0.001,-0.5,NA,0.123),    storage="packedreal24")
add.gdsn(f, "pr32", c(0.123456,-7.5,NA),       storage="packedreal32")
# sparse: 2-D matrix (gdsfmt round-trips 2-D correctly)
spm <- matrix(0L, 3, 4); spm[1,3] <- 3L; spm[2,2] <- 5L; spm[3,1] <- 7L
add.gdsn(f, "spmat", spm, storage="sp.int32")
add.gdsn(f, "spr",   matrix(c(0,0,1.5,0,2.25,0),2,3), storage="sp.real64")
# variable-length integers
add.gdsn(f, "vl",  as.integer(c(-5,0,127,-300,100000)), storage="vl_int")
add.gdsn(f, "vlu", as.integer(c(5,0,127,300,100000)),   storage="vl_uint")
# variable (NUL-terminated) UTF-8 strings
add.gdsn(f, "vs",  c("foo","","barbaz","x"),            storage="cstring")
closefn.gds(f)
cat("wrote", fn, "\n")
