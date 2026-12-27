# Cross-tests with the R package gdsfmt, the reference implementation of the GDS
# format: files written or edited by one side are checked by the other.
#
# They need Rscript and gdsfmt, and are skipped without them unless the
# environment variable COREARRAYGDS_CROSSTEST is "true" (as in CI).

module CrossTest

using CoreArrayGDS, Random, Test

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

isstr(s) = occursin("string", s)

# The same formulas as in common.R
function values(s)
    if startswith(s, "rle")                  # blocks with one value, steps, literals, short runs
        v = map(I0) do i
            k = (i ÷ 1000) % 4
            k == 0 ? 7 : k == 1 ? i % 1000 % 200 : k == 2 ? (i * 7919) % 251 : (i ÷ 3) % 5
        end
        return s == "rle.string" ? [x == 3 ? "" : "r$x" for x in v] :
               occursin("float", s) ? v * 0.1 : v
    end
    isstr(s) && return [i % 13 == 0 ? "" : "s$i" * (i % 7 == 0 ? "é中" : "") for i in I0]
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
            @test same(read_gdsn(n), A)
            @test same(read_gdsn(n, collect(first.(rng)), collect(length.(rng))), A[rng...])
        end
    end
    @test read_gdsn(index_gdsn(f, "factor")) == [1, 2, 1]
    @test Dict(get_attr_gdsn(index_gdsn(f, "factor")))["R.levels"] == ["a", "b"]
    close_gds(f)
end

# Both sides store variable-length data in the same way, with the same checkpoints.
function same_variable_length(ours, theirs)
    ours, theirs = open_gds(ours), open_gds(theirs)
    for s in STORAGES
        occursin(r"^(vl_|sp|c?string)", s) && exist_gdsn(theirs, node_name(s, "none")) || continue
        a, b = index_gdsn(ours, node_name(s, "none")), index_gdsn(theirs, node_name(s, "none"))
        stream(n, id) = CoreArrayGDS.stream_bytes(n.blocks, id)
        @test stream(a, a.data_id) == stream(b, b.data_id)
        b.index_id == 0 && isstr(s) && continue          # gdsfmt before 1.50 has none for strings
        @test stream(a, a.index_id) == stream(b, b.index_id)
        @test startswith(s, "sp") || !isempty(stream(a, a.index_id))  # too few records in "sp"
    end
    close_gds(ours); close_gds(theirs)
end

# Data of all kinds for the run-length encoder: constants, steps and other values,
# in runs of 1 to 300
function rle_data(T, n, rng)
    number(x) = T <: AbstractFloat ? T(x * rand(rng, (0.1, 0.25, 1 / 3))) : x % T
    step_value(x, d, i) = T <: AbstractFloat ? T(x * 0.1 + i * (d * 0.01)) : (x + i * d) % T
    any_value() = T === String ? randstring(rng, rand(rng, (0, 1, 5, 200))) :
        number(rand(rng, T === UInt8 ? (0:255) : T === Int64 ? (-2^60:2^60) : (-2^30:2^30)))
    special = T <: AbstractFloat ? T[NaN, -0.0, 0.0, Inf, -Inf] : T === String ? ["", "é中"] :
        T[typemin(T), typemax(T), 0]
    out = T[]
    while length(out) < n
        len = rand(rng, (1, 2, 3, 4, rand(rng, 5:300)))
        kind = rand(rng, 1:4)
        if kind == 1
            append!(out, fill(any_value(), len))
        elseif kind == 2 && T !== String
            x, d = rand(rng, -20:20), rand(rng, (-3, -1, 1, 2, 7))
            append!(out, [step_value(x, d, i) for i in 0:len-1])
        elseif kind == 3
            append!(out, rand(rng, special, len))
        else
            append!(out, [any_value() for _ in 1:len])
        end
    end
    return out[1:n]
end

# Both sides encode the same data: the bytes have to be the same.
function rle_same_bytes(dir)
    rng = MersenneTwister(20261216)
    types = ["rle.uint8" => UInt8, "rle.int32" => Int32, "rle.int64" => Int64,
             "rle.float32" => Float32, "rle.float64" => Float64, "rle.string" => String]
    plain = create_gds(joinpath(dir, "plain.gds"))
    ours = create_gds(joinpath(dir, "rle_julia.gds"))
    for (s, T) in types, (i, n) in enumerate([0; 1:8; rand(rng, 9:3000, 20); 200000])
        A = rle_data(T, n, rng)
        add_gdsn(plain, node_name(s, i), A)
        add_gdsn(ours, node_name(s, i), A; storage=s)
    end
    close_gds(plain); close_gds(ours)
    rscript(dir, "rle.R", "plain.gds", "rle_r.gds")
    plain, ours, theirs = open_gds.(joinpath.(dir, ("plain.gds", "rle_julia.gds", "rle_r.gds")))
    stream(n, id) = id == 0 ? UInt8[] : CoreArrayGDS.stream_bytes(n.blocks, id)
    for name in ls_gdsn(ours)
        A = read_gdsn(index_gdsn(plain, name))
        a, b = index_gdsn(ours, name), index_gdsn(theirs, name)
        @test stream(a, a.data_id) == stream(b, b.data_id)
        @test stream(a, a.index_id) == stream(b, b.index_id)
        @test isequal(read_gdsn(a), A) && isequal(read_gdsn(b), A)
        for _ in 1:min(length(A), 20)
            start = rand(rng, eachindex(A))
            count = rand(rng, 0:min(1000, length(A) - start + 1))
            @test isequal(read_gdsn(b, [start], [count]), A[start:start+count-1])
        end
    end
    foreach(close_gds, (plain, ours, theirs))
end

const COMPRESS_OPTIONS = [
    ["$c$l" for c in ("ZIP", "ZIP_RA", "LZMA", "LZMA_RA") for l in (".min", ".fast", ".def", ".max")];
    ["$c$l" for c in ("LZ4", "LZ4_RA") for l in (".min", ".fast", ".hc", ".max")];
    ["$c:$s" for c in ("ZIP_RA", "LZ4_RA", "LZMA_RA") for s in ("16K", "64K", "1M")];
    "LZ4:64K"; "LZ4:4M"]

# Both sides compress the same data in the same blocks. The bytes can differ, since
# the versions of the libraries do.
function same_compression(dir)
    rng = MersenneTwister(20261225)
    ours = create_gds(joinpath(dir, "compress_julia.gds"))
    data = ["sum" => Int32.(cumsum(rand(rng, 0:50, 700_000))), "random" => rand(rng, UInt8, 1_000_000),
            "same" => repeat(Int32.(1:1000), 700)]
    for (name, A) in data
        add_gdsn(ours, name, A)
        for o in COMPRESS_OPTIONS
            add_gdsn(ours, node_name(name, o), A; compress=o)
        end
    end
    close_gds(ours)
    rscript(dir, "compress.R", "compress_julia.gds", "compress_r.gds", "compress.txt")
    test_report(joinpath(dir, "compress.txt"))
    ours, theirs = open_gds.(joinpath.(dir, ("compress_julia.gds", "compress_r.gds")))
    nblock(n) = CoreArrayGDS._can_range_read(n) ?
        length(CoreArrayGDS.ra_reader(n.blocks, n.data_id, typeof(n.pipe)).cmplen) : 1
    for (name, A) in data, o in COMPRESS_OPTIONS
        a, b = index_gdsn(ours, node_name(name, o)), index_gdsn(theirs, node_name(name, o))
        @test read_gdsn(b) == A
        a, b = (n -> (objdesp_gdsn(n).compress, objdesp_gdsn(n).size, nblock(n))).((a, b))
        ok = a[1] == b[1] && abs(a[2] - b[2]) <= 0.01 * b[2] && abs(a[3] - b[3]) <= 1
        ok || println(stderr, name, " ", o, ":\nR:     ", b, "\nJulia: ", a)
        @test ok
    end
    close_gds(ours); close_gds(theirs)
end

# The description of every node and the printed tree, compared to those of R
function describe_like_r(dir, fn)
    rscript(dir, "describe.R", fn, "nodes.txt", "tree.txt")
    f = open_gds(joinpath(dir, fn))
    for line in eachline(joinpath(dir, "nodes.txt"))
        path, expected = split(line, '\t'; limit=2)
        n = index_gdsn(f, path)
        d = objdesp_gdsn(n)
        md5 = endswith(expected, '?') ? "?" : n isa CoreArrayGDS.AbstractGDSObjPipe ? digest_gdsn(n) : ""
        ratio = isnan(d.cpratio) ? "NA" : string(round(Int, 1e6 * d.cpratio))
        got = join((d.name, d.storage, d.trait, d.gds_type, join(d.dim, "x"), d.encoder,
            d.compress, ratio, d.size, d.hidden, md5), '\t')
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
            add_gdsn(f, node_name(s, comp_name(cp)), A; storage=s, compress=cp)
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
    compression_gdsn(index_gdsn(f, "file3"), "LZMA_RA")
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
    rle = Int.(values("rle.int32"))
    add_gdsn(f, "rle", rle; storage="rle.int32")
    add_gdsn(f, "rlestr", values("rle.string"); storage="rle.string")
    add_gdsn(addfolder_gdsn(f, "folder"), "a", [1.5, 2.5])
    write(joinpath(dir, "payload.txt"), "from Julia")
    addfile_gdsn(f, "file", joinpath(dir, "payload.txt"); compress="LZMA_RA")
    close_gds(f)

    rscript(dir, "edit.R", fn)
    @test read(joinpath(dir, "from_julia.txt"), String) == "from Julia"
    f = open_gds(fn)
    @test sort(ls_gdsn(f)) == ["file", "folder", "int", "ra", "rle", "rlestr", "str", "vl"]
    @test read_gdsn(index_gdsn(f, "int")) == 1:200010
    @test read_gdsn(index_gdsn(f, "ra")) == 1:200010
    @test read_gdsn(index_gdsn(f, "ra"), [199999], [5]) == 199999:200003
    @test read_gdsn(index_gdsn(f, "str")) == [strs; "q1"; "q2"]
    @test read_gdsn(index_gdsn(f, "str"), [N], [3]) == [strs[N], "q1", "q2"]
    @test read_gdsn(index_gdsn(f, "vl")) == [vl; -1; 70000]
    @test read_gdsn(index_gdsn(f, "vl"), [N], [3]) == [vl[N], -1, 70000]
    @test read_gdsn(index_gdsn(f, "rle")) == [rle; fill(rle[end], 10); 1:70000]
    @test read_gdsn(index_gdsn(f, "rle"), [2N-9], [20]) == 69981:70000
    @test read_gdsn(index_gdsn(f, "rlestr")) == [values("rle.string"); "q1"; "q2"]
    @test read_gdsn(index_gdsn(f, "folder/b")) == [1.5, 2.5]
    @test get_attr_gdsn(index_gdsn(f, "folder")) == ["from" => "R"]
    close_gds(f)
end

# Files copied while compressed nodes are being written: that is what is left if the
# program stops then. The data saved by `sync_gds` or `sync.gds` can be read.
function unfinished(dir)
    value(i) = Int32((i * 7919) % 1009)
    f = create_gds(joinpath(dir, "writing.gds"))
    for c in ("ZIP_RA:16K", "LZ4_RA:16K", "LZ4_RA.min:16K", "LZMA_RA:32K")
        append_gdsn(add_gdsn(f, c, Int32[]; compress=c), value.(1:50_000))
    end
    sync_gds(f)
    foreach(name -> append_gdsn(index_gdsn(f, name), value.(1:100_000)), ls_gdsn(f))
    cp(joinpath(dir, "writing.gds"), joinpath(dir, "sync_julia.gds"))
    close_gds(f)
    rscript(dir, "sync.R", "sync_julia.gds", "sync.txt")
    test_report(joinpath(dir, "sync.txt"))
    for fn in filter(startswith("sync_r_"), readdir(dir))
        f = open_gds(joinpath(dir, fn); allow_error=true)
        for name in ls_gdsn(f)
            x = read_gdsn(index_gdsn(f, name))
            @test x == (name == "string" ? string.(value.(1:80_000)) : value.(1:80_000))
        end
        close_gds(f)
    end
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
        @testset "same run-length encoding as in R" begin
            rle_same_bytes(dir)
        end
        @testset "same compression as in R" begin
            same_compression(dir)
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
            same_variable_length(path("from_julia.gds"), path("all.gds"))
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
        @testset "files not closed" begin
            unfinished(dir)
        end
    end
end

end # module
