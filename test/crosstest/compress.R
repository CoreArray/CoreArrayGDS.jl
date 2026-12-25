# Rscript compress.R from_julia.gds out.gds report.txt: read the nodes "data__option"
# that Julia compressed, and compress the node "data" with the same option.
suppressMessages(library(gdsfmt))
fn <- commandArgs(trailingOnly=TRUE)

f <- openfn.gds(fn[1]); g <- createfn.gds(fn[2]); out <- character()
for (nm in grep("__", ls.gdsn(f), value=TRUE))
{
    s <- strsplit(nm, "__")[[1L]]
    n <- index.gdsn(f, s[1L])
    v <- read.gdsn(n)
    ok <- identical(tryCatch(read.gdsn(index.gdsn(f, nm)), error=conditionMessage), v)
    out <- c(out, paste0(nm, "\t", if (ok) "ok" else "different data"))
    add.gdsn(g, nm, v, storage=objdesp.gdsn(n)$storage, compress=s[2L], closezip=TRUE)
}
closefn.gds(f); closefn.gds(g)
writeLines(out, fn[3])
