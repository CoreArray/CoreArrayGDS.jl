# Rscript read.R from_julia.gds report.txt: check all nodes of a file written by Julia
source("common.R")
fn <- commandArgs(trailingOnly=TRUE)
f <- openfn.gds(fn[1])
r <- report(fn[2])
for (s in STORAGES)
{
    v <- values(s)
    m <- if (is_str(s)) NULL else matrix(v, 100)
    for (cp in COMPRESS)
    {
        nm <- node_name(s, comp_name(cp))
        if (!exist.gdsn(f, nm)) next
        n <- index.gdsn(f, nm)
        r$check(paste(nm, "all"), same(read.gdsn(n), v))
        r$check(paste(nm, "block"), if (is.null(m))
            same(read.gdsn(n, 66011, 300), v[66011:66310]) else
            same(read.gdsn(n, c(11,601), c(50,90)), m[11:60, 601:690]))
    }
}
r$check("attributes", identical(get.attr.gdsn(index.gdsn(f, "attr")),
    list(int=5L, real=2.5, str="中", lgl=TRUE, ints=1:3, strs=c("a","b"))))
r$check("diagnosis", { diagnosis.gds(f, log.only=TRUE); TRUE })
r$close()
closefn.gds(f)
