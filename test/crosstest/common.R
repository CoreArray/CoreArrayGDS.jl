# Test data of the cross-tests: the same formulas as in crosstest.jl.
suppressMessages(library(gdsfmt))

N <- 70000L                       # over 65536 (checkpoints) and several blocks
i <- 0:(N-1L)
bits <- c(2:16, 24, 32, 64)

STORAGES <- c(
    paste0("int", c(8,16,24,32,64)), paste0("uint", c(8,16,24,32,64)),
    paste0("sbit", bits), "bit1", paste0("bit", bits), "vl_int", "vl_uint",
    "float32", "float64",
    paste0("packedreal", c(8,16,24,32)), paste0("packedreal", c(8,16,24,32), "u"),
    paste0("sp.", c("int8","int16","int32","int64","uint8","uint16","uint32","uint64",
        "real32","real64")),
    paste0("rle.", c("uint8","int32","int64","float32","float64","string")),
    "string", "string16", "string32", "cstring", "cstring16", "cstring32",
    "fstring", "fstring16", "fstring32")
COMPRESS <- c("", "ZIP", "ZIP_RA", "LZMA", "LZMA_RA", "LZ4", "LZ4_RA")

# storage types and compression of the nodes to be edited
EDIT_STORAGES <- c("string", "cstring", "string16", "fstring", "int32", "int24", "bit2",
    "sbit7", "sp.int32", "vl_int", "vl_uint", "packedreal16", "rle.int32", "rle.string")
EDIT_COMPRESS <- c("", "LZMA_RA", "ZIP")
EDIT_OPS <- c("keep", "attr", "rename", "append", "write", "recompress", "move", "delete")

is_str <- function(s) grepl("string", s)

values <- function(s)
{
    if (grepl("^rle", s))    # blocks with one value, steps, literals, short runs
    {
        k <- (i %/% 1000L) %% 4L
        v <- ifelse(k == 0L, 7, ifelse(k == 1L, i %% 1000L %% 200L,
            ifelse(k == 2L, (i*7919) %% 251, (i %/% 3L) %% 5L)))
        if (s == "rle.string") return(ifelse(v == 3, "", paste0("r", v)))
        return(if (grepl("float", s)) v * 0.1 else v)
    }
    if (is_str(s))
    {
        v <- paste0("s", i, ifelse(i %% 7L == 0L, "é中", ""))
        v[i %% 13L == 0L] <- ""
        return(v)
    }
    if (grepl("^sp", s)) return(ifelse(i %% 3L == 0L, (i %/% 3L) %% 100L + 1, 0))
    if (s == "float32") return((i %% 1000L) / 8)
    if (s == "float64") return(((i*7919) %% 100003) / 7)
    if (s == "vl_int") return((i*7919) %% 100000 - 50000)
    if (s == "vl_uint") return((i*7919) %% 100000)
    b <- as.integer(gsub("[a-z]", "", s))
    if (grepl("^packedreal", s))
    {
        v <- (if (grepl("u$", s)) i %% 200L else (i %% 200L) - 100L) * 0.01
        if (b == 16L && !grepl("u$", s)) v <- v * 2
        v[i %% 97L == 0L] <- NaN
        return(v)
    }
    b <- min(b, 30L)
    v <- (i*7919) %% 2^b
    if (grepl("^(int|sbit)", s)) v <- v - 2^(b-1)
    v
}

# the three values appended to a node
extra <- function(s) if (is_str(s)) c("zz1", "", "zz3") else c(1, 0, 1)

node_name <- function(...) paste(..., sep="__")
comp_name <- function(cp) if (cp == "") "none" else cp

same <- function(a, b)
{
    a <- as.vector(a); b <- as.vector(b)
    if (length(a) != length(b)) return(FALSE)
    if (is.character(b)) return(identical(enc2utf8(a), enc2utf8(b)))
    a <- as.double(a); b <- as.double(b)
    all(is.na(a) == is.na(b)) && all(abs(a-b) <= 1e-6*pmax(1, abs(b)), na.rm=TRUE)
}

# One line per check, read by crosstest.jl: name <tab> "ok" or the problem
report <- function(fn)
{
    con <- file(fn, "w")
    list(
        check = function(name, expr)
        {
            r <- tryCatch(if (isTRUE(expr)) "ok" else "wrong value",
                error = function(e) gsub("[\t\n]", " ", conditionMessage(e)))
            writeLines(paste(name, r, sep="\t"), con)
        },
        close = function() close(con))
}
