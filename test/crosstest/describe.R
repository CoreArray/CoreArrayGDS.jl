# Rscript describe.R file.gds nodes.txt tree.txt: the description of each node by
# objdesp.gdsn and the tree printed by gdsfmt. Nodes in linked files are left out.
source("common.R")
options(gds.crayon=FALSE)
fn <- commandArgs(trailingOnly=TRUE)
f <- openfn.gds(fn[1])
con <- file(fn[2], "w")
for (path in ls.gdsn(f, include.hidden=TRUE, recursive=TRUE))
{
    if (grepl("^virtual/", path)) next
    d <- objdesp.gdsn(index.gdsn(f, path))
    num <- function(x) format(x, scientific=FALSE, trim=TRUE)
    txt <- function(x) if (is.null(x)) "" else x
    ratio <- if (is.null(d$cpratio) || is.nan(d$cpratio)) "NA" else num(round(1e6*d$cpratio))
    size <- if (is.nan(d$size)) "-1" else num(d$size)
    writeLines(paste(path, d$name, d$storage, d$trait, d$type, paste(d$dim, collapse="x"),
        txt(d$encoder), txt(d$compress), ratio, size, tolower(d$hidden), sep="\t"), con)
}
close(con)
tree <- capture.output(print(f, all=TRUE))
writeLines(tree[!grepl("+ x   {", tree, fixed=TRUE)], fn[3])    # "x" is in the linked file
closefn.gds(f)
