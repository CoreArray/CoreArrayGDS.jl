# Rscript sync.R sync_julia.gds report.txt: check a file that was copied while Julia was
# writing compressed nodes, and make such files (sync_r_*.gds) for Julia
source("common.R")
fn <- commandArgs(trailingOnly=TRUE)
value <- function(i) (i*7919L) %% 1009L
r <- report(fn[2])
f <- openfn.gds(fn[1], allow.error=TRUE)
for (nm in ls.gdsn(f))
{
    n <- index.gdsn(f, nm)
    r$check(paste(nm, "all"), same(read.gdsn(n), value(1:50000)))
    r$check(paste(nm, "block"), same(read.gdsn(n, 40001, 100), value(40001:40100)))
}
closefn.gds(f)
r$close()

# older versions do not save the data of a node in writing mode
if (packageVersion("gdsfmt") >= "1.50.3")
{
    for (cp in c("ZIP", "ZIP_RA:16K", "LZ4", "LZ4_RA:16K", "LZMA", "LZMA_RA:32K"))
    {
        f <- createfn.gds("writing.gds")
        for (s in c("int32", "bit12", "string", "sp.int32", "rle.int32", "vl_int"))
            add.gdsn(f, s, value(1:80000), storage=s, compress=cp)
        sync.gds(f)
        for (nm in ls.gdsn(f)) append.gdsn(index.gdsn(f, nm), value(1:60000))
        file.copy("writing.gds", paste0("sync_r_", sub(":.*", "", cp), ".gds"))
        closefn.gds(f)
    }
}
