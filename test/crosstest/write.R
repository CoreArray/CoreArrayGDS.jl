# Rscript write.R all.gds edit.gds: files for Julia to read and to edit. The second
# one has a virtual folder linked to linked.gds in the same directory.
source("common.R")
fn <- commandArgs(trailingOnly=TRUE)

f <- createfn.gds(fn[1])
for (s in STORAGES)
{
    v <- values(s)
    if (!is_str(s)) v <- matrix(v, 100)
    for (cp in COMPRESS)
    {
        # storage types unknown to older versions of gdsfmt are left out
        try(add.gdsn(f, node_name(s, comp_name(cp)), v, storage=s, compress=cp,
            closezip=TRUE), silent=TRUE)
    }
}
add.gdsn(f, "factor", factor(c("a", "b", "a")))
closefn.gds(f)

f <- createfn.gds("linked.gds"); add.gdsn(f, "x", 1:3); closefn.gds(f)

f <- createfn.gds(fn[2])
for (s in EDIT_STORAGES) for (cp in EDIT_COMPRESS) for (op in EDIT_OPS)
{
    n <- try(add.gdsn(f, node_name(op, s, comp_name(cp)), values(s), storage=s,
        compress=cp, closezip=TRUE), silent=TRUE)
    if (!inherits(n, "try-error")) put.attr.gdsn(n, "kept", "old")
}
folder <- addfolder.gdsn(f, "folder")
put.attr.gdsn(folder, "list", c("x", "y"))
add.gdsn(folder, "inside", 1:5)
writeLines("hello file", "file.txt")
for (nm in c("file", "file2")) addfile.gdsn(f, nm, "file.txt", compress="ZIP")
addfolder.gdsn(f, "virtual", type="virtual", gds.fn="linked.gds")
add.gdsn(f, "hidden", 1:3, visible=FALSE)
add.gdsn(f, "factor", factor(c("a", "b", "a")))
closefn.gds(f)
