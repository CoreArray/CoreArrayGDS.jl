# Rscript rle.R plain.gds out.gds: store the nodes of a file again with the run-length
# encoded storage type in their names. The values do not pass through R, which has no
# 64-bit integers.
source("common.R")
fn <- commandArgs(trailingOnly=TRUE)
f <- openfn.gds(fn[1])
g <- createfn.gds(fn[2])
for (nm in ls.gdsn(f))
{
    n <- add.gdsn(g, nm, storage=sub("__.*", "", nm), valdim=0L)
    append.gdsn(n, index.gdsn(f, nm))
}
closefn.gds(g)
closefn.gds(f)
