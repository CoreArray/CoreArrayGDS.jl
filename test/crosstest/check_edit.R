# Rscript check_edit.R edited.gds report.txt: check a file of write.R edited by Julia
source("common.R")
fn <- commandArgs(trailingOnly=TRUE)
f <- openfn.gds(fn[1])
r <- report(fn[2])
r$check("list nodes", length(ls.gdsn(f, include.hidden=TRUE)) > 0)
r$check("diagnosis", { diagnosis.gds(f, log.only=TRUE); TRUE })
for (s in EDIT_STORAGES) for (cp in EDIT_COMPRESS) for (op in EDIT_OPS)
{
    if (!exist.gdsn(f, node_name("keep", s, comp_name(cp)))) next
    editable <- !grepl("^rle", s)        # not yet supported by Julia
    nm <- node_name(op, s, comp_name(cp))
    if (op == "delete") { r$check(nm, !exist.gdsn(f, nm)); next }
    path <- switch(op, rename = node_name("renamed", s, comp_name(cp)),
        move = paste0("folder2/", nm), nm)
    v <- values(s)
    if (editable) v <- switch(op, append = c(v, extra(s)), write = rev(v), v)
    r$check(paste(nm, "all"), same(read.gdsn(index.gdsn(f, path)), v))
    for (st in c(1L, 65530L, length(v)-20L)) r$check(paste(nm, "from", st),
        same(read.gdsn(index.gdsn(f, path), st, 21L), v[st:(st+20L)]))
    r$check(paste(nm, "attribute"), identical(get.attr.gdsn(index.gdsn(f, path)),
        if (op == "attr") list(kept="new", added="yes") else list(kept="old")))
}
r$check("folder", identical(get.attr.gdsn(index.gdsn(f, "folder2")),
    list(list=c("x","y"), added="yes")) &&
    identical(read.gdsn(index.gdsn(f, "folder2/inside")), 1:5))
for (nm in c("file", "file3"))
{
    r$check(paste(nm, "content"), {
        getfile.gdsn(index.gdsn(f, nm), "out.txt"); readLines("out.txt") == "hello file" })
    r$check(paste(nm, "attribute"), get.attr.gdsn(index.gdsn(f, nm))$added == "yes")
}
r$check("virtual folder", identical(read.gdsn(index.gdsn(f, "virtual/x")), 1:3) &&
    get.attr.gdsn(index.gdsn(f, "virtual"))$added == "yes")
r$check("hidden", !("hidden" %in% ls.gdsn(f)) && identical(read.gdsn(index.gdsn(f, "hidden")), 1:3))
r$check("factor", identical(read.gdsn(index.gdsn(f, "factor")), factor(c("a","b","a"))))
r$check("new node", identical(read.gdsn(index.gdsn(f, "new/x")), 1:100000))
r$close()
closefn.gds(f)
