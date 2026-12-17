# Cross-tests with the R package gdsfmt, the reference implementation of the GDS
# format: files written or edited by one side are checked by the other.
#
# They need Rscript and gdsfmt, and are skipped without them unless the
# environment variable COREARRAYGDS_CROSSTEST is "true" (as in CI).

module CrossTest

using CoreArrayGDS, Test

const DIR = joinpath(@__DIR__, "crosstest")
const N = 70000
const I0 = 0:N-1
const BITS = [2:16; 24; 32; 64]

const STORAGES = [
    ["int$b" for b in (8, 16, 24, 32, 64)]; ["uint$b" for b in (8, 16, 24, 32, 64)];
    ["sbit$b" for b in BITS]; "bit1"; ["bit$b" for b in BITS]; "vl_int"; "vl_uint";
    "float32"; "float64";
    ["packedreal$b" for b in (8, 16, 24, 32)]; ["packedreal$(b)u" for b in (8, 16, 24, 32)];
    "sp." .* ["int8", "int16", "int32", "int64", "uint8", "uint16", "uint32", "uint64",
              "real32", "real64"];
    "rle." .* ["uint8", "int32", "int64", "float32", "float64", "string"];
    "string"; "string16"; "string32"; "cstring"; "cstring16"; "cstring32";
    "fstring"; "fstring16"; "fstring32"]
const COMPRESS = ["", "ZIP", "ZIP_RA", "LZMA", "LZMA_RA", "LZ4", "LZ4_RA"]

# Not yet supported: remove these when they are
read_broken(s, cp) = startswith(s, "rle") || cp == "LZ4"
write_broken(s, cp) = startswith(s, "rle") || cp == "LZ4"

isstr(s) = occursin("string", s)

# The same formulas as in common.R
function values(s)
    s == "rle.string" && return ["r$(i÷1000)" for i in I0]
    isstr(s) && return [i % 13 == 0 ? "" : "s$i" * (i % 7 == 0 ? "é中" : "") for i in I0]
    startswith(s, "rle") && return [(i ÷ 1000) / (occursin("float", s) ? 8 : 1) for i in I0]
    startswith(s, "sp") && return [i % 3 == 0 ? (i ÷ 3) % 100 + 1 : 0 for i in I0]
    s == "float32" && return [(i % 1000) / 8 for i in I0]
    s == "float64" && return [((i * 7919) % 100003) / 7 for i in I0]
    s == "vl_int" && return [(i * 7919) % 100000 - 50000 for i in I0]
    s == "vl_uint" && return [(i * 7919) % 100000 for i in I0]
    b = parse(Int, filter(isdigit, s))
    if startswith(s, "packedreal")
        unsigned = endswith(s, "u")
        mul = b == 16 && !unsigned ? 2 : 1
        return [i % 97 == 0 ? NaN : (unsigned ? i % 200 : i % 200 - 100) * 0.01 * mul for i in I0]
    end
    b = min(b, 30)
    offset = startswith(s, "int") || startswith(s, "sbit") ? 2^(b - 1) : 0
    return [(i * 7919) % 2^b - offset for i in I0]
end
extra(s) = isstr(s) ? ["zz1", "", "zz3"] : startswith(s, "packed") ? [1.0, 0.0, 1.0] : [1, 0, 1]

node_name(parts...) = join(parts, "__")
comp_name(cp) = isempty(cp) ? "none" : cp

same(a, b::AbstractArray{<:AbstractString}) = size(a) == size(b) && a == b
same(a, b) = size(a) == size(b) &&
    all(((x, y),) -> isequal(Float64(x), Float64(y)) || abs(x - y) <= 1e-6 * max(1, abs(y)), zip(a, b))

function have_gdsfmt()
    Sys.which("Rscript") !== nothing &&
        success(`Rscript -e "stopifnot(requireNamespace('gdsfmt', quietly=TRUE))"`)
end

# Run an R script in a UTF-8 locale and, if it writes a report, test each line
rscript(dir, script, args...) = cd(dir) do
    cmd = addenv(`Rscript $script $args`, "LC_ALL" => "en_US.UTF-8", "LANG" => "en_US.UTF-8")
    out = IOBuffer()
    ok = success(pipeline(ignorestatus(cmd); stdout=out, stderr=out))
    ok || println(stderr, "Rscript $script:\n", String(take!(out)))
    @test ok
end

function test_report(fn)
    results = [split(line, '\t') for line in eachline(fn)]
    @test !isempty(results)
    for (name, result) in results
        result == "ok" || println(stderr, "R: ", name, ": ", result)
        @test result == "ok"
    end
end

function read_from_r(fn)
    f = open_gds(fn)
    for s in STORAGES
        v = values(s)
        A = isstr(s) ? v : reshape(v, 100, :)
        rng = isstr(s) ? (66011:66310,) : (11:60, 601:690)
        for cp in COMPRESS
            name = node_name(s, comp_name(cp))
            exist_gdsn(f, name) || continue
            n = index_gdsn(f, name)
            if read_broken(s, cp)
                @test_broken same(read_gdsn(n), A)
            else
                @test same(read_gdsn(n), A)
                @test same(read_gdsn(n, collect(first.(rng)), collect(length.(rng))), A[rng...])
            end
        end
    end
    @test read_gdsn(index_gdsn(f, "factor")) == [1, 2, 1]
    @test Dict(get_attr_gdsn(index_gdsn(f, "factor")))["R.levels"] == ["a", "b"]
    close_gds(f)
end

# The description of every node and the printed tree, compared to those of R
function describe_like_r(dir, fn)
    rscript(dir, "describe.R", fn, "nodes.txt", "tree.txt")
    f = open_gds(joinpath(dir, fn))
    for line in eachline(joinpath(dir, "nodes.txt"))
        path, expected = split(line, '\t'; limit=2)
        d = objdesp_gdsn(index_gdsn(f, path))
        ratio = isnan(d.cpratio) ? "NA" : string(round(Int, 1e6 * d.cpratio))
        got = join((d.name, d.storage, d.trait, d.gds_type, join(d.dim, "x"), d.encoder,
            d.compress, ratio, d.size, d.hidden), '\t')
        got == expected || println(stderr, "R:     ", expected, "\nJulia: ", got)
        @test got == expected
    end
    r = readlines(joinpath(dir, "tree.txt"))
    @test readlines(IOBuffer(sprint(io -> show(io, f; all=true))))[2:end] == r[2:end]
    @test endswith(r[1], string(basename(fn), " (", CoreArrayGDS._size_text(filesize(joinpath(dir, fn))), ")"))
    close_gds(f)
end

function write_for_r(fn)
    f = create_gds(fn)
    for s in STORAGES
        v = values(s)
        A = isstr(s) ? v : reshape(v, 100, :)
        for cp in COMPRESS
            name = node_name(s, comp_name(cp))
            if write_broken(s, cp)
                @test_broken add_gdsn(f, name, A; storage=s, compress=cp) isa AbstractGDSArray
            else
                add_gdsn(f, name, A; storage=s, compress=cp)
            end
        end
    end
    n = add_gdsn(f, "attr", 1)
    for (name, val) in ("int" => 5, "real" => 2.5, "str" => "中", "lgl" => true,
                        "ints" => [1, 2, 3], "strs" => ["a", "b"])
        put_attr_gdsn(n, name, val)
    end
    close_gds(f)
end

function edit_from_r(fn)
    f = open_gds(fn, false)
    for name in ls_gdsn(f)
        occursin("__", name) || continue
        n = index_gdsn(f, name)
        op, s, _ = split(name, "__")
        if op == "attr"
            put_attr_gdsn(n, "kept", "new")
            put_attr_gdsn(n, "added", "yes")
        elseif op == "rename"
            rename_gdsn(n, replace(name, "rename" => "renamed"))
        elseif op == "move"
            moveto_gdsn(n, index_gdsn(f, "folder"); relpos="into")
        elseif op == "delete"
            delete_gdsn(n)
        elseif startswith(s, "rle") && op != "keep"
            # cannot be changed yet: an error, and the data stay as they are
            @test_throws CoreArrayError append_gdsn(n, extra(s))
            @test_throws CoreArrayError write_gdsn(n, values(s))
        elseif op == "append"
            append_gdsn(n, extra(s))
        elseif op == "write"
            write_gdsn(n, reverse(values(s)))
        elseif op == "recompress"
            compression_gdsn(n, "ZIP_RA")
        end
    end
    rename_gdsn(index_gdsn(f, "folder"), "folder2")
    rename_gdsn(index_gdsn(f, "file2"), "file3")
    for name in ("folder2", "file", "file3", "virtual")
        put_attr_gdsn(index_gdsn(f, name), "added", "yes")
    end
    add_gdsn(addfolder_gdsn(f, "new"), "x", Int32.(1:100000); compress="LZMA_RA")
    close_gds(f)
end

function edited_by_r(dir)
    fn = joinpath(dir, "julia.gds")
    f = create_gds(fn)
    add_gdsn(f, "gone", rand(1000))
    add_gdsn(f, "int", Int32.(1:200000))
    add_gdsn(f, "ra", Int32.(1:200000); compress="LZMA_RA")
    strs = ["a$i" for i in 1:N]
    add_gdsn(f, "str", strs)
    vl = [(-1)^i * i for i in 1:N]
    add_gdsn(f, "vl", vl; storage="vl_int")
    add_gdsn(addfolder_gdsn(f, "folder"), "a", [1.5, 2.5])
    write(joinpath(dir, "payload.txt"), "from Julia")
    addfile_gdsn(f, "file", joinpath(dir, "payload.txt"); compress="LZMA_RA")
    close_gds(f)

    rscript(dir, "edit.R", fn)
    @test read(joinpath(dir, "from_julia.txt"), String) == "from Julia"
    f = open_gds(fn)
    @test sort(ls_gdsn(f)) == ["file", "folder", "int", "ra", "str", "vl"]
    @test read_gdsn(index_gdsn(f, "int")) == 1:200010
    @test read_gdsn(index_gdsn(f, "ra")) == 1:200010
    @test read_gdsn(index_gdsn(f, "ra"), [199999], [5]) == 199999:200003
    @test read_gdsn(index_gdsn(f, "str")) == [strs; "q1"; "q2"]
    @test read_gdsn(index_gdsn(f, "str"), [N], [3]) == [strs[N], "q1", "q2"]
    @test read_gdsn(index_gdsn(f, "vl")) == [vl; -1; 70000]
    @test read_gdsn(index_gdsn(f, "vl"), [N], [3]) == [vl[N], -1, 70000]
    @test read_gdsn(index_gdsn(f, "folder/b")) == [1.5, 2.5]
    @test get_attr_gdsn(index_gdsn(f, "folder")) == ["from" => "R"]
    close_gds(f)
end

function run()
    if !have_gdsfmt()
        get(ENV, "COREARRAYGDS_CROSSTEST", "") == "true" &&
            error("The cross-tests need Rscript and the R package gdsfmt")
        @info "Cross-tests skipped: Rscript or the R package gdsfmt is not installed"
        return
    end
    mktempdir() do dir
        for script in readdir(DIR)
            cp(joinpath(DIR, script), joinpath(dir, script))
        end
        path = name -> joinpath(dir, name)
        rscript(dir, "write.R", path("all.gds"), path("edit.gds"))
        @testset "R writes, Julia reads" begin
            read_from_r(path("all.gds"))
        end
        @testset "same description as in R" begin
            describe_like_r(dir, "all.gds")
            describe_like_r(dir, "edit.gds")
        end
        @testset "Julia writes, R reads" begin
            write_for_r(path("from_julia.gds"))
            rscript(dir, "read.R", path("from_julia.gds"), path("read.txt"))
            test_report(path("read.txt"))
            describe_like_r(dir, "from_julia.gds")
        end
        @testset "Julia edits a file of R" begin
            edit_from_r(path("edit.gds"))
            rscript(dir, "check_edit.R", path("edit.gds"), path("edit.txt"))
            test_report(path("edit.txt"))
        end
        @testset "the same after cleanup_gds" begin
            cleanup_gds(path("edit.gds"))
            rscript(dir, "check_edit.R", path("edit.gds"), path("clean.txt"))
            test_report(path("clean.txt"))
        end
        @testset "R edits a file of Julia" begin
            edited_by_r(dir)
        end
    end
end

end # module
