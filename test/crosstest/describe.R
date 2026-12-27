# Rscript describe.R file.gds nodes.txt tree.txt: the description of each node by
# objdesp.gdsn, the digest of its data ("" if it has none, "?" if it is not known) and the
# tree printed by gdsfmt. Nodes in linked files are left out.
source("common.R")
options(gds.crayon=FALSE)
fn <- commandArgs(trailingOnly=TRUE)
f <- openfn.gds(fn[1])
con <- file(fn[2], "w")
for (path in ls.gdsn(f, include.hidden=TRUE, recursive=TRUE))
{
    if (grepl("^virtual/", path)) next
    n <- index.gdsn(f, path)
    d <- objdesp.gdsn(n)
    md5 <- if (!requireNamespace("digest", quietly=TRUE)) "?" else
        tryCatch(digest.gdsn(n, "md5"), error=function(e) "")
    # older versions of gdsfmt, e.g. 1.50.1, have no digest of a file node
    if (md5 == "" && d$type == "Raw") md5 <- "?"
    num <- function(x) format(x, scientific=FALSE, trim=TRUE)
    txt <- function(x) if (is.null(x)) "" else x
    ratio <- if (is.null(d$cpratio) || is.nan(d$cpratio)) "NA" else num(round(1e6*d$cpratio))
    size <- if (is.nan(d$size)) "-1" else num(d$size)
    writeLines(paste(path, d$name, d$storage, d$trait, d$type, paste(d$dim, collapse="x"),
        txt(d$encoder), txt(d$compress), ratio, size, tolower(d$hidden), md5, sep="\t"), con)
}
close(con)
tree <- capture.output(print(f, all=TRUE))
writeLines(tree[!grepl("+ x   {", tree, fixed=TRUE)], fn[3])    # "x" is in the linked file
closefn.gds(f)
