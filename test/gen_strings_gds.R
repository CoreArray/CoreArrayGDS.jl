#!/usr/bin/env Rscript
# Generate test/strings.gds covering all 9 UTF-8/16/32 string storage variants
# with non-ASCII content (Latin-1, CJK, an astral-plane emoji that needs a
# UTF-16 surrogate pair). Locale-independent: strings built via \u/\U escapes.
# Usage: Rscript gen_strings_gds.R [output.gds]
suppressMessages(library(gdsfmt))
args <- commandArgs(trailingOnly = TRUE)
fn <- if (length(args) >= 1) args[1] else "strings.gds"
if (file.exists(fn)) file.remove(fn)
f <- createfn.gds(fn)
v <- enc2utf8(c("apple", "héllo", "中文字", "emoji\U0001f600x", ""))
for (sm in c("string","string16","string32",       # dStr8/16/32  (indexed)
             "cstring","cstring16","cstring32",     # dVStr8/16/32 (NUL-terminated)
             "fstring","fstring16","fstring32"))     # dFStr8/16/32 (fixed)
    add.gdsn(f, sm, v, storage=sm)
closefn.gds(f)
cat("wrote", fn, "\n")
