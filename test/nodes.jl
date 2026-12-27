# Node types, and cases where a file could be damaged or misread. No R needed.

with_gds(f) = mktempdir(dir -> f(joinpath(dir, "test.gds")))
function reopen(g, fn, readonly=true)
    f = open_gds(fn, readonly)
    try g(f) finally close_gds(f) end
end

@testset "class names" begin
    # every class name that gdsfmt 1.50 registers, except "dStream" (a file node)
    classes = ["dInt8", "dInt16", "dInt24", "dInt32", "dInt64",
        "dUInt8", "dUInt16", "dUInt24", "dUInt32", "dUInt64",
        ["dSBit$b" for b in [2:16; 24; 32; 64]]..., ["dBit$b" for b in [1:16; 24; 32; 64]]...,
        "dVL_Int", "dVL_UInt", "dFloat32", "dFloat64",
        ["dPackedReal$b$u" for b in (8, 16, 24, 32) for u in ("", "U")]...,
        ["dSparse$t$b" for t in ("Int", "UInt") for b in (8, 16, 32, 64)]...,
        "dSparseReal32", "dSparseReal64", "dRleUInt8", "dRleInt32", "dRleInt64",
        "dRleReal32", "dRleReal64", "dRleStr8",
        ["d$(k)Str$b" for k in ("F", "V", "") for b in (8, 16, 32)]...]
    @test length(classes) == 84
    @test Set(classes) == Set(keys(CoreArrayGDS.CLASS_TYPES))
    @test all(T -> T <: AbstractGDSArray && isconcretetype(T), values(CoreArrayGDS.CLASS_TYPES))
    @test CoreArrayGDS.CLASS_TYPES["dBit2"] === GDSUnsignedBit{2}
    @test CoreArrayGDS.CLASS_TYPES["dBit8"] === GDSArray{UInt8}
    @test CoreArrayGDS.CLASS_TYPES["dSBit24"] === CoreArrayGDS.CLASS_TYPES["dInt24"] === GDSArray{CoreArrayGDS.Int24}
    @test CoreArrayGDS.CLASS_TYPES["dPackedReal16U"] === GDSPackedReal{UInt16}
    st(s) = CoreArrayGDS.storage_type(Int[], s)
    @test st("") === GDSArray{Int64}
    @test st("Float") === GDSArray{Float32}                  # as in gdsfmt
    @test st("sp.real") === GDSSpArray{Float64}
    @test st("cstring16") === GDSCString{UInt16}
    @test st("dVStr16") === GDSCString{UInt16}
    @test st("rle.string") === GDSRLEArray{String}
end

@testset "node types" begin
    with_gds() do fn
        f = create_gds(fn)
        @test f isa GDSFile && root_gdsn(f) isa GDSRoot
        @test add_gdsn(f, "a", Int32[1 2; 3 4]) isa GDSArray{Int32}
        @test add_gdsn(f, "b", [0, 1, 2]; storage="bit2") isa GDSUnsignedBit{2}
        @test addfolder_gdsn(f, "d") isa GDSFolder
        # a new file can be read before it is closed
        @test read_gdsn(index_gdsn(f, "a")) == [1 2; 3 4]
        close_gds(f)
        @test close_gds(f) === nothing                       # twice is fine
        reopen(fn) do f
            @test index_gdsn(f, "a") isa GDSArray{Int32}
            @test index_gdsn(f, "b") isa AbstractGDSArray
            @test index_gdsn(f, "d") isa AbstractGDSFolder
            @test index_gdsn(f, "a") isa type_gdsnode && f isa type_gdsfile
            @test objdesp_gdsn(index_gdsn(f, "b")).trait == "Bit2"
            @test occursin("|--+ a   { Int32 2x2, 16B }\n", sprint(show, f))
        end
    end
end

@testset "storage types unknown to gdsfmt are rejected" begin
    # such a node would make the whole file unreadable in R
    with_gds() do fn
        f = create_gds(fn)
        for s in ("sbit40", "bit17", "bit0", "dSBit40", "nope")
            @test_throws GDSArrayError add_gdsn(f, "x", [1]; storage=s)
        end
        @test isempty(ls_gdsn(f))
        close_gds(f)
    end
end

@testset "attributes of file nodes and virtual folders" begin
    # their data pointer or link was lost when an attribute was set
    with_gds() do fn
        payload = fn * ".txt"
        write(payload, "some text")
        f = create_gds(fn)
        addfile_gdsn(f, "file", payload; compress="ZIP")
        root = root_gdsn(f)
        CoreArrayGDS._insert!(root, GDSVirtualFolder(; name="link", filename="other.gds",
            flag=CoreArrayGDS.FLAG_TYPE_VIRTUAL_FOLDER, blocks=f.blocks))
        CoreArrayGDS._insert!(root, GDSLabel(; name="label", flag=CoreArrayGDS.FLAG_TYPE_LABEL, blocks=f.blocks))
        close_gds(f)
        reopen(fn, false) do f
            for name in ("file", "link", "label")
                put_attr_gdsn(index_gdsn(f, name), "a", [1, 2])
                put_attr_gdsn(index_gdsn(f, name), "b", "x")
                delete_attr_gdsn(index_gdsn(f, name), "a")
            end
        end
        reopen(fn) do f
            for name in ("file", "link", "label")
                @test get_attr_gdsn(index_gdsn(f, name)) == ["b" => "x"]
            end
            @test index_gdsn(f, "link").filename == "other.gds"
            @test read(getfile_gdsn(index_gdsn(f, "file"), fn * ".out"), String) == "some text"

            # copied to another file, also inside a folder
            g = create_gds(fn * "2")
            for name in ("file", "link", "label")
                copyto_gdsn(index_gdsn(f, name), g)
            end
            @test index_gdsn(g, "link").filename == "other.gds"
            @test read(getfile_gdsn(index_gdsn(g, "file"), fn * ".out"), String) == "some text"
            close_gds(g)
        end
    end
end

@testset "compression of file nodes" begin
    with_gds() do fn
        payload, out = fn * ".in", fn * ".out"
        for content in (repeat("some text", 100_000), "")
            write(payload, content)
            methods = ["", "ZIP", "ZIP_RA", "LZ4", "LZ4_RA", "LZMA", "LZMA_RA"]
            f = create_gds(fn)
            for from in methods, to in methods
                addfile_gdsn(f, "$from-$to", payload; compress=from)
            end
            close_gds(f)
            reopen(fn, false) do f
                for from in methods, to in methods
                    compression_gdsn(index_gdsn(f, "$from-$to"), to)
                end
            end
            reopen(fn) do f
                for from in methods, to in methods
                    n = index_gdsn(f, "$from-$to")
                    @test uppercase(objdesp_gdsn(n).encoder) == to
                    @test read(getfile_gdsn(n, out), String) == content
                end
                @test_throws GDSFileError compression_gdsn(index_gdsn(f, "ZIP-ZIP"), "")
            end
        end
    end
end

@testset "checkpoints follow the data" begin
    # they were left as they were by write_gdsn: partial reads returned wrong values
    with_gds() do fn
        N = 200_000
        a = ones(Int, N)
        b = [i % 100_000 for i in 1:N]
        f = create_gds(fn)
        for s in ("vl_int", "vl_uint", "sp.int32", "string")
            add_gdsn(f, s, s == "string" ? string.(a) : a; storage=s)
        end
        close_gds(f)
        reopen(fn, false) do f
            for s in ("vl_int", "vl_uint", "sp.int32", "string")
                n = index_gdsn(f, s)
                new = s == "string" ? string.(b) : b
                read_gdsn(n, [N], [1])                       # builds the table of strings
                write_gdsn(n, new)
                @test read_gdsn(n, [150_001], [5]) == new[150_001:150_005]
                append_gdsn(n, new[1:3])
                @test read_gdsn(n, [N], [4]) == [new[N]; new[1:3]]
            end
        end
        reopen(fn) do f
            for s in ("vl_int", "vl_uint", "sp.int32")
                @test read_gdsn(index_gdsn(f, s), [150_001], [5]) == b[150_001:150_005]
            end
        end
    end
end

@testset "gaps in the checkpoints" begin
    # gdsfmt before 1.50.2 could leave zeros in place of the first offsets
    with_gds() do fn
        strs = ["s$i" for i in 1:200_000]
        data = ["string" => strs, "cstring" => strs, "string16" => strs,
                "vl_int" => collect(1:200_000), "vl_uint" => collect(1:200_000)]
        f = create_gds(fn)
        for (s, A) in data
            n = add_gdsn(f, s, A; storage=s)
            @test length(CoreArrayGDS.stream_index!(n).elem) == 4          # with element 0
            CoreArrayGDS.patch_stream!(n.blocks, n.index_id, 0, zeros(UInt8, 12))
        end
        close_gds(f)
        for (s, A) in data, i in (65_537, 70_000, 140_000, 199_998)
            reopen(fn) do f                                  # no position known from before
                n = index_gdsn(f, s)
                @test read_gdsn(n, [i], [3]) == A[i:i+2]
                @test CoreArrayGDS.stream_index!(n).elem[2] >= 196_608
            end
        end
    end
end

@testset "an attribute is replaced, not repeated" begin
    with_gds() do fn
        f = create_gds(fn)
        n = add_gdsn(f, "x", [1])
        put_attr_gdsn(n, "a", 1); put_attr_gdsn(n, "b", 2); put_attr_gdsn(n, "a", 3)
        @test get_attr_gdsn(n) == ["a" => 3, "b" => 2]
        @test_throws CoreArrayError put_attr_gdsn(n, "c", 1 + 2im)
        @test length(get_attr_gdsn(n)) == 2
        close_gds(f)
    end
end

@testset "names are unique in a folder" begin
    with_gds() do fn
        f = create_gds(fn)
        x = add_gdsn(f, "x", [1]); d = addfolder_gdsn(f, "d"); add_gdsn(d, "x", [2])
        @test_throws GDSObjError add_gdsn(f, "x", [1])
        @test_throws GDSObjError addfolder_gdsn(f, "x")
        @test_throws GDSObjError rename_gdsn(d, "x")
        @test_throws GDSObjError moveto_gdsn(x, d; relpos="into")
        @test_throws GDSObjError add_gdsn(f, "", [1])
        @test ls_gdsn(f) == ["x", "d"]
        close_gds(f)
    end
end

@testset "invalid changes" begin
    with_gds() do fn
        f = create_gds(fn)
        d = addfolder_gdsn(f, "d"); e = addfolder_gdsn(d, "e"); x = add_gdsn(e, "x", [1])
        @test_throws GDSObjError moveto_gdsn(d, e; relpos="into")     # into itself
        @test_throws GDSObjError add_gdsn(x, "y", [1])                 # not a folder
        @test name_gdsn(x, true) == "/d/e/x"
        rename_gdsn(d, "dd")
        @test name_gdsn(x, true) == "/dd/e/x"
        delete_gdsn(d)
        @test_throws GDSObjError write_gdsn(x, [2])                    # deleted with its folder
        close_gds(f)
        reopen(fn) do f
            @test_throws GDSFileError add_gdsn(f, "y", [1])
            @test_throws GDSFileError put_attr_gdsn(root_gdsn(f), "a", 1)
        end
        write(fn, "this is not a GDS file")
        @test_throws GDSFileError open_gds(fn)
        @test !(fn in showfile_gds())
    end
end

@testset "dimensions that do not fit in the file" begin
    # saving the node failed after its data were written, and a new file was lost
    with_gds() do fn
        too_long = 1:2^31                                    # takes no memory
        for readonly in (nothing, false)                     # a new file, an existing one
            f = readonly === nothing ? create_gds(fn) : open_gds(fn, readonly)
            readonly === nothing && add_gdsn(f, "x", [1, 2, 3])
            x = index_gdsn(f, "x")
            @test_throws GDSArrayError add_gdsn(f, "y", too_long)
            @test_throws GDSArrayError write_gdsn(x, too_long)
            @test_throws GDSArrayError append_gdsn(x, 1:2^31-3)
            @test_throws GDSArrayError setdim_gdsn(x, [-1, -3])
            @test_throws GDSArrayError setdim_gdsn(x, Int[])
            @test_throws GDSArrayError add_gdsn(f, "y", fill(5))         # no dimension
            e = add_gdsn(f, "empty$readonly", zeros(UInt8, 2, 0); compress="ZIP_RA")
            @test_throws GDSArrayError setdim_gdsn(e, [2^31, 0])
            @test_throws GDSArrayError setdim_gdsn(e, [2^31 - 2, 2^31 - 2, 4, 0, 2^33])
            @test_throws GDSArrayError setdim_gdsn(x, fill(2^16, 4))     # 2^64 elements
            append_gdsn(e, 1:6)                              # in write mode
            @test_throws GDSArrayError append_gdsn(e, 1:2^32-4)
            append_gdsn(e, 7:8)
            close_gds(f)
        end
        reopen(fn) do f
            @test ls_gdsn(f) == ["x", "emptynothing", "emptyfalse"]
            @test read_gdsn(index_gdsn(f, "x")) == [1, 2, 3]
            @test read_gdsn(index_gdsn(f, "emptynothing")) == reshape(1:8, 2, 4)
            @test read_gdsn(index_gdsn(f, "emptyfalse")) == reshape(1:8, 2, 4)
        end
    end
end

@testset "wide integers" begin
    with_gds() do fn
        f = create_gds(fn)
        a = [2^40 + 1, 5, typemax(Int64)]
        add_gdsn(f, "bit64", a; storage="bit64")
        add_gdsn(f, "sbit64", -a; storage="sbit64")
        b = [0, 1, -1, 2^23 - 1, -2^23]
        add_gdsn(f, "int24", b; storage="int24")
        add_gdsn(f, "uint24", [0, 2^24 - 1, 7]; storage="uint24", compress="ZIP_RA")
        close_gds(f)
        reopen(fn) do f
            @test read_gdsn(index_gdsn(f, "bit64")) == a
            @test read_gdsn(index_gdsn(f, "sbit64")) == -a
            @test read_gdsn(index_gdsn(f, "int24")) == b
            @test read_gdsn(index_gdsn(f, "int24"), [3], [2]) == b[3:4]
            @test read_gdsn(index_gdsn(f, "uint24"), [2], [2]) == [2^24 - 1, 7]
        end
    end
end

@testset "packed reals are rounded as in gdsfmt" begin
    with_gds() do fn
        f = create_gds(fn)
        for b in (8, 16, 24, 32), u in ("", "u")
            lo, hi = u == "" ? (-2.0^(b - 1) + 1, 2.0^(b - 1) - 1) : (0.0, 2.0^b - 2)
            n = add_gdsn(f, "p$b$u", Float64[]; storage="packedreal$b$u")
            n.scale = 1.0
            # ties away from zero, and NaN for what cannot be stored
            x = [0.5, 1.5, 2.5, 0.49, lo, lo - 0.4, hi, hi + 0.4]
            y = [1.0, 2.0, 3.0, 0.0, lo, lo, hi, hi]
            write_gdsn(n, x)
            @test read_gdsn(n) == y
            write_gdsn(n, [lo - 0.5 - (u == "u"), hi + 0.5, lo - 1, hi + 1, 1e300, -1e300, Inf, -Inf, NaN])
            @test all(isnan, read_gdsn(n))
            write_gdsn(n, [-0.5, -1.5, -2.5])
            @test isequal(read_gdsn(n), u == "" ? [-1.0, -2.0, -3.0] : fill(NaN, 3))
        end
        n = add_gdsn(f, "scaled", [0.005, 2.55, 300]; storage="packedreal8u")
        @test isequal(read_gdsn(n), [0.01, NaN, NaN])                  # 255 stands for NaN
        close_gds(f)
    end
end

@testset "closing completes appended data" begin
    with_gds() do fn
        f = create_gds(fn)
        add_gdsn(f, "x", zeros(Int32, 2, 0); compress="LZMA_RA")
        close_gds(f)
        reopen(f -> append_gdsn(index_gdsn(f, "x"), Int32.(1:200_000)), fn, false)
        reopen(fn) do f
            @test read_gdsn(index_gdsn(f, "x")) == reshape(1:200_000, 2, :)
        end
    end
end

@testset "random access to long strings" begin
    with_gds() do fn
        s = [repeat(string(i % 10), i % 100 == 0 ? 300_000 : i) for i in 1:700]
        f = create_gds(fn)
        for storage in ("string", "cstring", "string16", "cstring32")
            n = add_gdsn(f, storage, s; storage)
            @test read_gdsn(n, [511], [4]) == s[511:514]
            @test read_gdsn(n, [700], [1]) == s[700:700]
        end
        add_gdsn(f, "empty", ["", ""]; storage="fstring")
        @test read_gdsn(index_gdsn(f, "empty")) == ["", ""]
        close_gds(f)
    end
end

@testset "parts of variable-length data" begin
    with_gds() do fn
        N = 180_000                                          # several checkpoints and blocks
        ints = [(i * 7919) % 100_000 - 50_000 for i in 1:N]
        data = ["vl_int" => ints, "vl_uint" => abs.(ints),
                "sp.int32" => [i % 5 == 0 || 70_000 < i < 140_000 ? 0 : i for i in 1:N],
                "sp.real64" => [i % 3 == 0 ? i / 7 : 0.0 for i in 1:N],
                "string" => ["s$i" * "é中"^(i % 3) for i in 1:N],
                "cstring" => [i % 4 == 0 ? "" : "c$i" for i in 1:N],
                "string16" => ["u$(i)中" for i in 1:N]]
        compress = ("", "ZIP", "ZIP_RA:16K", "LZMA_RA:16K", "LZ4_RA:16K")
        dims = [(N,), (300, N ÷ 300), (2, 90, N ÷ 180)]
        f = create_gds(fn)
        for (s, v) in data, c in compress, d in dims
            add_gdsn(f, join((s, c, length(d)), "_"), reshape(v, d); storage=s, compress=c)
        end
        close_gds(f)
        rng = MersenneTwister(1)
        reopen(fn) do f
            for (s, v) in data, c in compress, d in dims
                n = index_gdsn(f, join((s, c, length(d)), "_"))
                A = reshape(v, d)
                # the end first, as the positions before it are not known yet
                last_dim = fill(:, length(d) - 1)
                @test read_gdsn(n, [ones(Int, length(d) - 1); d[end]], [d[1:end-1]...; 1]) ==
                    A[last_dim..., d[end]:d[end]]
                for k in 1:6
                    r = map(x -> (a = rand(rng, 1:x); a:rand(rng, a:min(x, a + 500))), d)
                    k <= 3 && (r = (axes(A)[1:end-1]..., r[end]))        # whole slices
                    @test read_gdsn(n, collect(first.(r)), collect(length.(r))) == A[r...]
                end
                sel = map(x -> sort(rand(rng, 1:x, 3)), d)
                @test readex_gdsn(n, sel) == A[sel...]
                @test read_gdsn(n, ones(Int, length(d)), fill(-1, length(d))) == A
            end
            # without checkpoints in the file: decoded from the start
            for s in ("vl_int", "sp.int32", "string", "cstring")
                n = index_gdsn(f, s * "_ZIP_RA:16K_1")
                @test n.index_id != 0
                n.index_id = 0
                unload_gdsn(n)
                @test read_gdsn(n, [150_001], [9]) == Dict(data)[s][150_001:150_009]
                @test read_gdsn(n, [70_001], [9]) == Dict(data)[s][70_001:70_009]
                @test read_gdsn(n, [150_006], [9]) == Dict(data)[s][150_006:150_014]
            end
        end
    end
end

@testset "selections" begin
    with_gds() do fn
        f = create_gds(fn)
        rng = MersenneTwister(2)
        dims = [(600_000,), (3, 200_000), (200_000, 3), (2, 700, 400), (2, 9000, 5, 4)]
        for d in dims, (s, c) in (("bit2", "LZMA_RA:16K"), ("int32", ""), ("int24", "LZ4_RA:16K"),
                                  ("rle.int32", "ZIP_RA:16K"), ("fstring", ""), ("int16", "ZIP"))
            v = reshape([(i * 7919) % 1009 % (s == "bit2" ? 4 : 1009) for i in 1:prod(d)], d)
            s == "fstring" && (v = string.(v))
            n = add_gdsn(f, join((s, d...), "_"), v; storage=s, compress=c)
            all_of(x) = 1:x
            some(x) = sort(rand(rng, 1:x, min(x, 50)))       # far from each other if x is large
            dense(x) = [i for i in 1:x if rand(rng, 1:3) > 1 || i == x]
            near(x) = sort(rand(rng, max(1, x - 2000):x, 30))
            any_order(x) = rand(rng, 1:x, min(x, 40))
            back(x) = x:-1:max(1, x - 3000)
            for k in 1:12
                sel = k == 1 ? map(some, d) : k == 2 ? map(any_order, d) : k == 3 ? map(near, d) :
                    map(x -> rand(rng, (all_of, some, dense, near, any_order, back))(x), d)
                prod(length, sel) > 2_000_000 && (sel = map(some, d))
                @test readex_gdsn(n, sel) == v[sel...]
            end
            @test readex_gdsn(n, map(x -> trues(x), d)) == v
            @test size(readex_gdsn(n, map(x -> falses(x), d))) == map(x -> 0, d)
        end

        # the ranges read for a selection
        n = index_gdsn(f, "bit2_2_700_400")
        function ranges(n, idx...)
            got = UnitRange{Int}[]
            span = CoreArrayGDS.span_reader(n)
            x = CoreArrayGDS.read_selected(n, [collect(Int, i) for i in idx],
                (e0, m) -> (push!(got, e0+1:e0+m); span(e0, m)))
            return x == read_gdsn(n)[idx...] ? got : nothing
        end
        r = ranges(n, 1:2, 1:10:700, 1:400)                  # samples: several variants at once
        @test length(r) <= 4 && maximum(length, r) <= CoreArrayGDS.READ_SPAN
        @test ranges(n, 1:2, [5], [1, 400]) == [9:10, 9+399*1400:10+399*1400]
        @test ranges(n, 1:2, 1:700, [3, 4, 7]) == [2801:5600, 8401:9800]
        @test ranges(n, 1:2, 1:700, [7, 4, 3]) == [8401:9800, 2801:5600]
        n = index_gdsn(f, "int32_600000")
        @test ranges(n, [1, 600_000, 2, 599_000]) == [1:1, 600_000:600_000, 2:2, 599_000:599_000]
        @test ranges(n, [10, 5, 900]) == [5:900]
        @test ranges(n, 1:2:600_000) |> x -> length(x) == 3 && sum(length, x) <= 600_000
        close_gds(f)
    end
end

@testset "sequential reading" begin
    # As in gdsfmt, each node goes on from where its last read ended: however small
    # the parts are, a block is decompressed once, also if other nodes are read too.
    with_gds() do fn
        N = 300_000
        x = [(i * 7919) % 100_003 for i in 1:N]
        data = ["int32" => x, "vl_int" => x, "sp.int32" => [i % 2 == 0 ? x[i] : 0 for i in 1:N],
                "rle.int32" => x, "string" => string.(x), "cstring" => string.(x),
                "string16" => string.(x), "rle.string" => string.(x), "bit12" => x .% 4096]
        f = create_gds(fn)
        for (s, v) in data, (c, d) in (("ZIP_RA:16K", (N,)), ("LZ4_RA:16K", (3, N ÷ 3)))
            add_gdsn(f, s * c, reshape(v, d); storage=s, compress=c)
        end
        close_gds(f)
        reopen(fn) do f
            nodes = [index_gdsn(f, s * c) for (s, _) in data, c in ("ZIP_RA:16K", "LZ4_RA:16K")]
            count = Dict(n => Int[] for n in nodes)          # the blocks decompressed
            for n in nodes
                T = typeof(n.pipe)
                raw = CoreArrayGDS.stream_bytes(n.blocks, n.data_id)
                blocks = CoreArrayGDS.ra_open((off, len) -> raw[off+1:off+len], T, length(raw))
                f.blocks.readers[n.data_id] = CoreArrayGDS.ra_open(T, length(raw)) do off, len
                    k = findfirst(==(off), blocks.cmpstart)
                    k === nothing || push!(count[n], k)
                    raw[off+1:off+len]
                end
            end
            bad = 0
            for start in 1:999:N
                stop = min(start + 998, N)
                for n in nodes
                    v = Dict(data)[first(split(name_gdsn(n), r"ZIP|LZ4"))]
                    y = length(n.dim) == 1 ? read_gdsn(n, [start], [stop - start + 1]) :
                        read_gdsn(n, [1, (start + 2) ÷ 3], [3, (stop - start + 1) ÷ 3])
                    bad += vec(y) != v[start:stop]
                end
            end
            @test bad == 0
            for n in nodes
                blocks = length(f.blocks.readers[n.data_id].cmplen)
                @test blocks > 2 && count[n] == 1:blocks
                @test n.index === nothing || length(n.index.window.buf) < 200_000
            end
        end
    end
end

@testset "data kept for reading" begin
    with_gds() do fn
        a = rand(Int32, 300_000)                             # 5 blocks
        f = create_gds(fn)
        add_gdsn(f, "a", a; compress="LZMA_RA")
        add_gdsn(f, "b", a; compress="ZIP_RA")
        add_gdsn(f, "s", string.(eachindex(a)))
        close_gds(f)
        f = open_gds(fn)
        n, s, readers = index_gdsn(f, "a"), index_gdsn(f, "s"), f.blocks.readers
        @test read_gdsn(n) == a && isempty(readers)          # not needed for all data
        part = 100_001:100_010
        @test read_gdsn(n, [100_001], [10]) == a[part]
        kept = readers[n.data_id].block
        x = read_gdsn(n, [100_001], [10]); x .= 0            # the caller has a copy
        @test read_gdsn(n, [100_001], [10]) == a[part]
        @test read_gdsn(index_gdsn(f, "b"), [1], [10]) == a[1:10]
        @test readers[n.data_id].current == 2 && readers[n.data_id].block === kept
        @test read_gdsn(n, [1], [5]) == a[1:5] && readers[n.data_id].current == 1
        @test read_gdsn(s, [99_999], [2]) == ["99999", "100000"]
        @test s.index.last_elem == 100_000 && length(readers) == 2

        unload_gdsn(n)
        @test !haskey(readers, n.data_id) && length(readers) == 1 && s.index !== nothing
        unload_gdsn(root_gdsn(f))
        @test isempty(readers) && s.index === nothing
        @test read_gdsn(n, [100_001], [10]) == a[part]
        @test read_gdsn(s, [2], [2]) == ["2", "3"]
        close_gds(f)
        @test isempty(readers) && s.index === nothing
        @test_throws Exception read_gdsn(n, [70_001], [5])
        @test_throws Exception read_gdsn(s, [2], [2])
    end
end

@testset "kept blocks follow the data" begin
    with_gds() do fn
        a = Int32.((1:200_000) .* 7919 .% 200_003)           # several blocks
        b = reverse(a)                                       # the same size
        part(n, s=150_001) = read_gdsn(n, [s], [5])
        for c in ("ZIP_RA:64K", "LZMA_RA:64K", "LZ4_RA:64K")
            f = create_gds(fn)
            for x in ("x", "y"), (s, v) in ("int" => a, "string" => string.(a))
                add_gdsn(f, x * s, v; storage=s, compress=c)
            end
            close_gds(f)
            reopen(fn, false) do f
                for (s, v, w) in (("int", a, b), ("string", string.(a), string.(b)))
                    n = index_gdsn(f, "x" * s)
                    @test part(n) == v[150_001:150_005]
                    write_gdsn(n, w)
                    @test part(n) == w[150_001:150_005]
                    append_gdsn(n, v[1:5])
                    @test part(n, 200_001) == v[1:5]
                    for c2 in ("LZ4_RA:16K", "", "ZIP", "LZMA_RA:16K")
                        compression_gdsn(n, c2)
                        @test part(n, 199_999) == [w[199_999:200_000]; v[1:3]]
                    end
                    setdim_gdsn(n, [5, 40_001])
                    @test read_gdsn(n, [1, 40_001], [5, 1]) == reshape(v[1:5], 5, 1)
                    permdim_gdsn(n, [2, 1])
                    @test read_gdsn(n, [40_001, 1], [1, 5]) == reshape(v[1:5], 1, 5)
                    delete_gdsn(n)
                    @test_throws Exception part(n)
                    m = add_gdsn(f, "x" * s, v; storage=s, compress=c)     # in the freed space
                    @test part(m) == v[150_001:150_005]
                    assign_gdsn(index_gdsn(f, "y" * s), m)
                    @test part(index_gdsn(f, "y" * s)) == v[150_001:150_005]
                end
            end
            # a node in write mode is completed and read
            reopen(fn, false) do f
                n = add_gdsn(f, "w", Int32[]; compress=c)
                append_gdsn(n, a); readmode_gdsn(n)
                @test part(n) == a[150_001:150_005]
                n = add_gdsn(f, "v", Int32[]; compress=c)
                append_gdsn(n, a); unload_gdsn(n)
                @test part(n) == a[150_001:150_005]
                write_gdsn(n, Int32[]); append_gdsn(n, b); unload_gdsn(root_gdsn(f))
                @test part(n) == b[150_001:150_005]
            end
        end
    end
end

@testset "random-access streams of version 1.0" begin
    # written by old versions of gdsfmt: the index is in front of each block
    raw = rand(UInt8, 1000)
    io = IOBuffer()
    write(io, CoreArrayGDS._ra_magic(CoreArrayGDS.PipeZRA), 0x10, Int8(4), htol(Int32(3)))
    for r in (1:400, 401:800, 801:1000)
        block = transcode(CoreArrayGDS.CodecZlib.DeflateCompressor, raw[r])
        CoreArrayGDS.write_u16(io, length(block) + 7); write(io, 0x00, htol(UInt32(length(r))), block)
    end
    bytes = take!(io)
    r = CoreArrayGDS.ra_open((off, len) -> bytes[off+1:off+len], CoreArrayGDS.PipeZRA, length(bytes))
    @test CoreArrayGDS.ra_read_range!(r, 350, 500) == raw[351:850]
    @test CoreArrayGDS.decompress(CoreArrayGDS.PipeZRA(1000, length(bytes), 2, 4), bytes) == raw
end

@testset "nodes of unknown type" begin
    with_gds() do fn
        f = create_gds(fn)
        add_gdsn(f, "x", [1, 2]); add_gdsn(f, "y", [3])
        close_gds(f)
        # pretend that the class of "x" comes from a newer version
        bytes = read(fn)
        name = take!((io = IOBuffer(); CoreArrayGDS.write_classname(io, "dInt64"); io))
        other = take!((io = IOBuffer(); CoreArrayGDS.write_classname(io, "dNew64"); io))
        i = first(findfirst(name, bytes))
        bytes[i:i+length(name)-1] = other
        write(fn, bytes)
        reopen(fn, false) do f
            x = index_gdsn(f, "x")
            @test x isa GDSUnknown && !objdesp_gdsn(x).good
            @test_throws CoreArrayError read_gdsn(x)
            @test_throws CoreArrayError put_attr_gdsn(x, "a", 1)
            rename_gdsn(x, "z")
            @test read_gdsn(index_gdsn(f, "y")) == [3]
            streams = diagnosis_gds(f).num_stream
            delete_gdsn(x)
            @test diagnosis_gds(f).num_stream == streams - 2
        end
    end
end

@testset "damaged nodes" begin
    # one damaged node made the whole file unreadable
    with_gds() do fn
        f = create_gds(fn)
        d = addfolder_gdsn(f, "d")
        x = add_gdsn(d, "x", Int32.(1:100_000); compress="ZIP_RA")
        add_gdsn(d, "y", [1, 2])
        put_attr_gdsn(x, "a", 1)
        e = addfolder_gdsn(f, "e"); add_gdsn(e, "z", [3])
        close_gds(f)
        good = read(fn)
        f = open_gds(fn)
        pos(id) = CoreArrayGDS._data_start(f.blocks.streams[id].blocks[1])
        x = index_gdsn(f, "d/x")
        x_meta, x_data, e_meta = pos(x.ns_id), pos(x.data_id), pos(index_gdsn(f, "e").ns_id)
        size_x = CoreArrayGDS.stream_size(f.blocks, x.ns_id)
        close_gds(f)
        damage(at) = (b = copy(good); b[at] .= 0xff; write(fn, b))

        # any part of the metadata of "d/x"
        for i in 0:4:size_x-1
            damage(x_meta .+ (i+1:min(i + 4, size_x)))
            reopen(fn) do f
                @test ls_gdsn(f) == ["d", "e"] && ls_gdsn(index_gdsn(f, "d")) == ["x", "y"]
                @test read_gdsn(index_gdsn(f, "d/y")) == [1, 2]
                @test read_gdsn(index_gdsn(f, "e/z")) == [3]
                @test sprint(show, f) isa String
            end
        end
        damage(x_meta+9:x_meta+30)
        reopen(fn, false) do f
            x = index_gdsn(f, "d/x")
            @test x isa GDSUnknown && !objdesp_gdsn(x).good
            @test startswith(objdesp_gdsn(x).message, "damaged metadata")
            @test_throws "damaged metadata" read_gdsn(x)
            @test_throws "damaged metadata" put_attr_gdsn(x, "a", 1)
            g = create_gds(fn * "2")
            @test_throws "damaged metadata" copyto_gdsn(index_gdsn(f, "d"), g)
            close_gds(g)
            rename_gdsn(x, "w")
            delete_gdsn(x)
        end
        reopen(f -> (@test ls_gdsn(index_gdsn(f, "d")) == ["y"]), fn)

        # a damaged folder
        damage(e_meta+9:e_meta+20)
        reopen(fn) do f
            @test index_gdsn(f, "e") isa GDSUnknown
            @test read_gdsn(index_gdsn(f, "d/x")) == 1:100_000
        end

        # damaged data: only reading them is an error, and they are deleted with the node
        damage(x_data+1:x_data+2)
        reopen(fn, false) do f
            x = index_gdsn(f, "d/x")
            @test x isa GDSArray{Int32} && x.dim == [100_000]
            @test_throws CoreArrayError read_gdsn(x)
            @test_throws CoreArrayError read_gdsn(x, [1], [2])
            @test read_gdsn(index_gdsn(f, "d/y")) == [1, 2]
            delete_gdsn(x)
        end
        cleanup_gds(fn)
        @test filesize(fn) < 1000
    end
end

# Call `f` while writing to a file beyond `limit` bytes fails, as on a full disk
function with_file_limit(f, limit)
    RLIMIT_FSIZE, SIGXFSZ, SIG_IGN = 1, 25, Ptr{Cvoid}(1)       # on Linux and macOS
    old = zeros(UInt64, 2)
    set(v) = @test ccall(:setrlimit, Cint, (Cint, Ptr{UInt64}), RLIMIT_FSIZE, v) == 0
    @test ccall(:getrlimit, Cint, (Cint, Ptr{UInt64}), RLIMIT_FSIZE, old) == 0
    handler = ccall(:signal, Ptr{Cvoid}, (Cint, Ptr{Cvoid}), SIGXFSZ, SIG_IGN)
    set(UInt64[limit, old[2]])
    try
        return f()
    finally
        set(old)
        ccall(:signal, Ptr{Cvoid}, (Cint, Ptr{Cvoid}), SIGXFSZ, handler)
    end
end

Sys.iswindows() || @testset "a full disk" begin
    # most of these errors were ignored, and `getfile_gdsn` wrote a part of the file
    with_gds() do fn
        x = rand(UInt8, 300_000)
        write(fn * ".in", x)
        f = create_gds(fn)
        add_gdsn(f, "small", 1:10)
        n1 = add_gdsn(f, "n1", UInt8[]; compress="ZIP_RA:16K")
        n2 = add_gdsn(f, "n2", UInt8[]; compress="ZIP_RA:16K")
        n3 = add_gdsn(f, "n3", UInt8[]; compress="ZIP_RA:16K")
        append_gdsn(n3, x[1:20_000]); sync_gds(f)
        append_gdsn(n1, x[1:20_000]); append_gdsn(n2, x[1:100])
        with_file_limit(150_000) do
            @test_throws SystemError add_gdsn(f, "x", x)
            @test_throws SystemError addfile_gdsn(f, "file", fn * ".in")
            @test_throws SystemError append_gdsn(n3, x)
            @test_throws SystemError append_gdsn(n1, x)
            @test_throws "incomplete" append_gdsn(n1, x[1:10])
            @test_throws "incomplete" unload_gdsn(n1)
            @test ls_gdsn(f) == ["small", "n1", "n2", "n3"]
            add_gdsn(f, "last", ["a", "b"])                 # there is some space left
            @test_throws "incomplete" close_gds(f)          # "n1" cannot be completed
        end
        @test !(fn in showfile_gds())
        reopen(fn) do f                                     # the other nodes are saved
            @test ls_gdsn(f) == ["small", "n1", "n2", "n3", "last"]
            @test read_gdsn(index_gdsn(f, "n3")) == x[1:20_000]     # saved by `sync_gds`
            @test read_gdsn(index_gdsn(f, "small")) == 1:10
            @test isempty(read_gdsn(index_gdsn(f, "n1")))
            @test read_gdsn(index_gdsn(f, "n2")) == x[1:100]
            @test read_gdsn(index_gdsn(f, "last")) == ["a", "b"]
        end

        f = create_gds(fn)
        addfile_gdsn(f, "file", fn * ".in"); add_gdsn(f, "small", 1:10)
        close_gds(f)
        good = read(fn)
        with_file_limit(150_000) do
            reopen(f -> (@test_throws CoreArrayError getfile_gdsn(index_gdsn(f, "file"), fn * ".out")), fn)
            @test_throws Exception cleanup_gds(fn)
        end
        @test read(fn) == good && !isfile(fn * ".cleanup.tmp")
        reopen(f -> getfile_gdsn(index_gdsn(f, "file"), fn * ".out"), fn)
        @test read(fn * ".out") == x
    end
end

@testset "sync_gds saves compressed data that are being written" begin
    # a copy of the file is what is left if Julia stops then
    with_gds() do fn
        function saved()
            copy = fn * ".copy"
            write(copy, read(fn))
            return reopen(f -> Dict(name => read_gdsn(index_gdsn(f, name)) for name in ls_gdsn(f)), copy)
        end
        for compress in ("ZIP_RA:16K", "LZ4_RA:16K", "LZ4_RA.min:16K", "LZMA_RA:32K"), new in (true, false)
            f = create_gds(fn)
            x = Dict("i" => Int32[], "m" => zeros(3, 0), "e" => Int32[])
            for (name, v) in x
                add_gdsn(f, name, v; compress)
            end
            new || (close_gds(f); f = open_gds(fn, false))
            function add(n)
                v = Dict("i" => rand(Int32, n), "m" => randn(3, n))
                for name in ("i", "m")
                    append_gdsn(index_gdsn(f, name), v[name])
                    x[name] = cat(x[name], v[name]; dims=ndims(v[name]))
                end
            end
            add(2000)
            sync_gds(f)
            y = copy(x)
            @test saved() == y
            for n in (1, 100, 20_000, 50_000)               # does not change what is saved
                add(n)
                @test saved() == y
            end
            put_attr_gdsn(index_gdsn(f, "i"), "a", 1)
            @test saved() == y
            sync_gds(f); sync_gds(f)
            @test saved() == x
            for _ in 1:20
                add(3); sync_gds(f)
            end
            @test saved() == x
            @test_throws "write mode" read_gdsn(index_gdsn(f, "i"))
            add(10)
            close_gds(f)
            @test saved() == x
            f = open_gds(fn)
            n = index_gdsn(f, "m")
            @test read_gdsn(n, [2, 1000], [1, 50_000]) == x["m"][2:2, 1000:50_999]
            @test (n.pipe.raw_size, n.pipe.cmp_size) == (8 * length(x["m"]), objdesp_gdsn(n).size)
            close_gds(f)
            cleanup_gds(fn)
            @test saved() == x
        end
    end
end

@testset "changing the compression of a node in write mode" begin
    # it was an error, and `unload_gdsn` discarded the data
    with_gds() do fn
        x = rand(1:9, 3, 10_000)
        for compress in ("", "ZIP", "LZMA_RA"), sync in (true, false)
            f = create_gds(fn)
            n = add_gdsn(f, "x", x[:, 1:0]; compress="ZIP_RA")
            append_gdsn(n, x[:, 1:5000]); sync && sync_gds(f)
            append_gdsn(n, x[:, 5001:end])
            @test_throws CoreArrayError compression_gdsn(n, "INVALID")
            compression_gdsn(n, compress)
            @test read_gdsn(n) == x
            m = add_gdsn(f, "y", x[:, 1:0]; compress="ZIP_RA")
            append_gdsn(m, x); sync && sync_gds(f)
            unload_gdsn(m)
            @test read_gdsn(m) == x
            append_gdsn(m, x[:, 1:7])
            close_gds(f)
            reopen(fn) do f
                @test read_gdsn(index_gdsn(f, "x")) == x && read_gdsn(index_gdsn(f, "y")) == [x x[:, 1:7]]
            end
        end
    end
end

@testset "compressed data without an end" begin
    # gdsfmt can leave them, see "files not closed" in crosstest.jl; other errors are given
    P = CoreArrayGDS
    x = rand(UInt8(0):UInt8(9), 50_000)
    n = UInt16(length(x))
    bytes(v) = collect(reinterpret(UInt8, [htol(v)]))
    zip = [0x78; 0x9c; 0x00; bytes(n); bytes(~n); x; 0x00; 0x00; 0x00; 0xff; 0xff]     # not compressed
    lz4 = P.compress_data(P.PipeLZ4(-1, -1, 2, 1), x)[1][1:end-8]           # no end mark and checksum
    for (T, data, mark) in ((P.PipeZIP, zip, UInt8[]), (P.PipeLZ4, lz4, zeros(UInt8, 4)))
        p = T(length(x), length(data), 2, 1)
        for more in (mark, rand(UInt8, 100), rand(UInt8, 100_000))
            @test P.decompress(p, [data; more]) == x
        end
        @test_throws Exception P.decompress(T(length(x) + 1, length(data), 2, 1), [data; mark])
    end
    # finished, but damaged
    result(f) = try f() catch; "error" end
    for (T, Codec) in (P.PipeZIP => P.CodecZlib.ZlibDecompressor, P.PipeXZ => P.CodecXz.XzDecompressor,
                       P.PipeLZ4 => P.CodecLz4.LZ4FrameDecompressor)
        data, p = P.compress_data(T(-1, -1, 2, 1), x)
        @test P.decompress(p, data) == x
        for bad in (data[1:end-1], data[1:end-1000], [data[1:end-1]; ~data[end]])
            @test_throws Exception P.decompress(p, bad)
        end
        for k in 1:37:length(data)
            bad = copy(data); bad[k] ⊻= 0x55
            @test result(() -> P.decompress(p, bad)) == result(() -> transcode(Codec, bad))
        end
    end
end

@testset "damaged files" begin
    with_gds() do fn
        f = create_gds(fn)
        n = add_gdsn(f, "x", Int32.(1:10)); add_gdsn(f, "y", ["a", "b"])
        append_gdsn(n, Int32.(11:1000))                     # in a second block
        add_gdsn(f, "last", Int32.(1:1000))
        add_gdsn(f, "z", [1.5, 2.5])
        close_gds(f)
        reopen(fn, false) do f                              # the data of "last" are at the end
            write_gdsn(index_gdsn(f, "last"), Int32.(1:2000))
        end
        good = read(fn)
        f = open_gds(fn)
        blocks(name) = f.blocks.streams[index_gdsn(f, name).data_id].blocks
        x1, x2 = blocks("x")
        y, last = only(blocks("y")), blocks("last")[end]
        close_gds(f)
        @test last.abs_start + last.total_span == length(good)
        gdspos(v) = take!((io = IOBuffer(); CoreArrayGDS.write_gdspos(io, v); io))
        link(b, v) = (d = copy(good); d[b.abs_start+7:b.abs_start+12] = gdspos(v); d)
        all_good = ["x", "y", "last", "z"]
        for (damaged, readable) in [
                [good; zeros(UInt8, 100)] => all_good,      # after a crash, the first one
                [good; zeros(UInt8, 5)] => all_good,
                [good; fill(0xff, 100)] => all_good,
                good[1:end-1000] => ["x", "y", "z"],        # not copied completely
                link(x1, 2^40) => ["y", "last", "z"],
                link(x1, x2.abs_start + 1) => ["y", "last", "z"],
                link(x1, y.abs_start) => ["y", "last", "z"],        # in another stream
                link(x2, x2.abs_start) => all_good,         # opening such a file did not end
                link(x2, x1.abs_start) => all_good]
            write(fn, damaged)
            for readonly in (true, false)
                @test_throws CoreArrayGDS.StreamError open_gds(fn, readonly)
            end
            @test_throws CoreArrayGDS.StreamError cleanup_gds(fn)
            @test read(fn) == damaged                       # nothing is changed
            f = open_gds(fn; allow_error=true)
            @test ls_gdsn(f) == all_good
            for name in all_good
                n = index_gdsn(f, name)
                x = Dict("x" => 1:1000, "y" => ["a", "b"], "last" => 1:2000, "z" => [1.5, 2.5])[name]
                if name in readable
                    @test read_gdsn(n) == x
                else
                    @test_throws CoreArrayError read_gdsn(n)
                    @test read_gdsn(n, [1], [10]) == 1:10   # before the damaged part
                end
            end
            close_gds(f)

            # for writing, the block information is corrected in the file if this is possible
            if damaged == [good; zeros(UInt8, 100)]
                @test_throws "readonly=true" open_gds(fn, false; allow_error=true)
                @test read(fn) == damaged
                continue
            end
            f = open_gds(fn, false; allow_error=true)
            add_gdsn(f, "new", 1:10)
            put_attr_gdsn(index_gdsn(f, "z"), "attr", "a"^500)
            close_gds(f)
            f = open_gds(fn, false)
            append_gdsn(index_gdsn(f, "new"), 11:2000)
            close_gds(f)
            f = open_gds(fn)
            @test ls_gdsn(f) == [all_good; "new"]
            @test read_gdsn(index_gdsn(f, "new")) == 1:2000
            @test get_attr_gdsn(index_gdsn(f, "z")) == ["attr" => "a"^500]
            for name in readable
                x = Dict("x" => 1:1000, "y" => ["a", "b"], "last" => 1:2000, "z" => [1.5, 2.5])[name]
                @test read_gdsn(index_gdsn(f, name)) == x
            end
            close_gds(f)
        end
        write(fn, good)
        for readonly in (true, false)
            f = open_gds(fn, readonly; allow_error=true)
            @test read_gdsn(index_gdsn(f, "last")) == 1:2000
            close_gds(f)
        end
        # the largest id: that of a new node was 0, which stands for no stream
        write(fn, [good[1:y.abs_start+12]; fill(0xff, 4); good[y.abs_start+17:end]])
        reopen(f -> (add_gdsn(f, "new", [1]); add_gdsn(f, "new2", [2])), fn, false)
        reopen(fn) do f
            @test read_gdsn(index_gdsn(f, "new")) == [1] && read_gdsn(index_gdsn(f, "new2")) == [2]
        end
    end
end

@testset "nodes without a property that they must have" begin
    # e.g. a folder without the number of its nodes looked like an empty one, and adding a
    # node to it would have removed the others
    propname(s) = take!((io = IOBuffer(); CoreArrayGDS.write_propname(io, s); io))
    function replace_bytes!(f, n, old, new)
        bytes = CoreArrayGDS.stream_bytes(f.blocks, n.ns_id)
        i = first(findfirst(old, bytes))
        bytes[i:i+length(new)-1] = new
        CoreArrayGDS.write_stream!(f.blocks, n.ns_id, bytes)
    end
    with_gds() do fn
        f = create_gds(fn)
        d = addfolder_gdsn(f, "d"); add_gdsn(d, "x", [1])
        CoreArrayGDS._insert!(root_gdsn(f), GDSVirtualFolder(; name="link", filename="other.gds",
            flag=CoreArrayGDS.FLAG_TYPE_VIRTUAL_FOLDER, blocks=f.blocks))
        write(fn * ".txt", "text"); addfile_gdsn(f, "file", fn * ".txt")
        for s in ("int32", "vl_int", "sp.int32", "rle.int32", "packedreal16")
            add_gdsn(f, s, [1, 2]; storage=s)
        end
        add_gdsn(f, "fstring", ["a", "bc"]; storage="fstring"); add_gdsn(f, "string", ["a", "bc"])
        close_gds(f)
        good = read(fn)
        for (name, props) in ["d" => ["DIRCNT", "DIRLIST"], "link" => ["FILENAME"], "file" => ["DATA"],
                "int32" => ["DCNT", "DIM", "DATA"], "vl_int" => ["INDEX"], "sp.int32" => ["INDEX"],
                "packedreal16" => ["OFFSET", "SCALE"], "fstring" => ["ESIZE"]], p in props
            write(fn, good)
            f = open_gds(fn, false)
            replace_bytes!(f, index_gdsn(f, name), propname(p), propname(p[1:end-1] * "z"))
            close_gds(f)
            reopen(fn) do f
                n = index_gdsn(f, name)
                @test n isa GDSUnknown && occursin("No property named '$p'", objdesp_gdsn(n).message)
                @test read_gdsn(index_gdsn(f, "string")) == ["a", "bc"]
            end
        end
        # dimensions, and a version from the future
        dint32 = take!((io = IOBuffer(); CoreArrayGDS.write_classname(io, "dInt32"); io))
        for (old, new, msg) in (([propname("DCNT"); 0x01], [propname("DCNT"); 0x02], "'DIM' has an invalid size"),
                                ([0x00; 0x01; dint32], [0x00; 0x02; dint32], "v2.0 of 'dInt32'"))
            write(fn, good)
            reopen(f -> replace_bytes!(f, index_gdsn(f, "int32"), old, new), fn, false)
            reopen(f -> (@test occursin(msg, objdesp_gdsn(index_gdsn(f, "int32")).message)), fn)
        end
        # the root folder
        write(fn, good)
        reopen(f -> replace_bytes!(f, root_gdsn(f), propname("DIRCNT"), propname("DIRCNz")), fn, false)
        @test_throws "No property named 'DIRCNT'" open_gds(fn)
    end
end

@testset "damaged attributes" begin
    # the attributes before the damaged one are kept, and the data can be read
    with_gds() do fn
        f = create_gds(fn)
        n = add_gdsn(f, "x", [1, 2])
        for n in (n, root_gdsn(f)), (name, v) in ("a" => 1, "b" => "text", "c" => 2)
            put_attr_gdsn(n, name, v)
        end
        close_gds(f)
        f = open_gds(fn, false)
        for n in (index_gdsn(f, "x"), root_gdsn(f))
            bytes = CoreArrayGDS.stream_bytes(f.blocks, n.ns_id)
            i = first(findfirst(codeunits("\x04text"), bytes))
            bytes[i-1] = 0xee                               # the type of "b"
            CoreArrayGDS.write_stream!(f.blocks, n.ns_id, bytes)
        end
        close_gds(f)
        f = @test_logs (:warn, r"Only 1 of 3 attributes of '/' ") (:warn, r"Only 1 of 3 attributes of '/x' ") open_gds(fn)
        @test get_attr_gdsn(root_gdsn(f)) == get_attr_gdsn(index_gdsn(f, "x")) == ["a" => 1]
        @test read_gdsn(index_gdsn(f, "x")) == [1, 2]
        close_gds(f)
    end
end

@testset "the id of a lost stream" begin
    # it was given to the next stream, and the node that had lost it got the data
    with_gds() do fn
        for allow_error in (false, true)
            f = create_gds(fn)
            add_gdsn(f, "x", [1, 2])
            y = add_gdsn(f, "y", [3, 4])
            CoreArrayGDS.delete_stream!(f.blocks, y.data_id)
            y.ns_id, y.data_id = CoreArrayGDS.reserve_id!(f.blocks), CoreArrayGDS.reserve_id!(f.blocks)
            close_gds(f)
            for k in 1:3
                f = open_gds(fn, false; allow_error)
                add_gdsn(f, "new$k", [5, 6])
                close_gds(f)
            end
            reopen(fn) do f
                @test_throws CoreArrayError read_gdsn(index_gdsn(f, "y"))
                @test all(k -> read_gdsn(index_gdsn(f, "new$k")) == [5, 6], 1:3)
                @test read_gdsn(index_gdsn(f, "x")) == [1, 2]
                @test CoreArrayGDS.has_stream(f.blocks, index_gdsn(f, "y").data_id) == allow_error
            end
        end
    end
end

@testset "writing to a file cut off at the end" begin
    with_gds() do fn
        x = Int32.(1:3000)
        s = ["v$k" for k in 1:70_000]
        f = create_gds(fn)
        add_gdsn(f, "int", x; compress="ZIP_RA"); add_gdsn(f, "str", s); add_gdsn(f, "last", rand(10))
        close_gds(f)
        # the data of "last" are now in a second block at the end, of 39932 bytes
        reopen(f -> write_gdsn(index_gdsn(f, "last"), rand(5000)), fn, false)
        good = read(fn)
        for n in [1:80; 100:97:3000; 30_000; 39_900:39_931]
            write(fn, good[1:end-n])
            f = open_gds(fn, false; allow_error=true)
            add_gdsn(f, "new", 1:10)
            put_attr_gdsn(index_gdsn(f, "int"), "attr", "y"^500)
            close_gds(f)
            f = open_gds(fn, false)                         # not damaged any more
            append_gdsn(index_gdsn(f, "new"), 11:20_000)
            close_gds(f)
            reopen(fn) do f
                @test ls_gdsn(f) == ["int", "str", "last", "new"]
                @test read_gdsn(index_gdsn(f, "int")) == x && read_gdsn(index_gdsn(f, "str")) == s
                @test get_attr_gdsn(index_gdsn(f, "int")) == ["attr" => "y"^500]
                @test read_gdsn(index_gdsn(f, "new")) == 1:20_000
                # "last" does not get the data of a new stream
                @test_throws CoreArrayError read_gdsn(index_gdsn(f, "last"))
            end
        end
    end
end

@testset "a virtual folder linked to the file it is in" begin
    with_gds() do fn
        other = joinpath(dirname(fn), "other.gds")
        close_gds(create_gds(other))
        f = create_gds(fn)
        for (name, filename) in ("self" => basename(fn), "path" => joinpath(".", basename(fn)),
                                 "other" => "other.gds", "none" => "none.gds")
            CoreArrayGDS._insert!(root_gdsn(f), GDSVirtualFolder(; name, filename,
                flag=CoreArrayGDS.FLAG_TYPE_VIRTUAL_FOLDER, blocks=f.blocks))
        end
        close_gds(f)
        reopen(fn) do f
            d = [objdesp_gdsn(index_gdsn(f, name)) for name in ls_gdsn(f)]
            @test [x.good for x in d] == [false, false, true, false]
            @test all(x -> occursin("links back to the GDS file", x.message), d[1:2])
            @test !occursin("links back", d[4].message)
        end
    end
end

@testset "a folder containing itself" begin
    # opening such a file ended with a stack overflow
    with_gds() do fn
        for in_root in (true, false)
            f = create_gds(fn)
            add_gdsn(f, "x", [1, 2])
            d = addfolder_gdsn(f, "d"); add_gdsn(d, "y", [3])
            e = addfolder_gdsn(d, "e")
            CoreArrayGDS.delete_stream!(f.blocks, e.ns_id)
            e.ns_id = in_root ? root_gdsn(f).ns_id : d.ns_id
            e.changed = false
            close_gds(f)
            reopen(fn, false) do f
                e = index_gdsn(f, "d/e")
                @test e isa GDSUnknown && objdesp_gdsn(e).message == "it is a folder containing itself"
                @test read_gdsn(index_gdsn(f, "x")) == [1, 2] && read_gdsn(index_gdsn(f, "d/y")) == [3]
            end
        end
    end
end

@testset "deleting a node that has a stream of another one" begin
    # this freed the stream, e.g. the root folder with all nodes
    function other(what, f)
        what == "data of x" ? index_gdsn(f, "x").data_id : what == "root" ? root_gdsn(f).ns_id :
        what == "folder" ? index_gdsn(f, "d").ns_id : index_gdsn(f, "w").ns_id
    end
    with_gds() do fn
        for what in ("data of x", "root", "folder", "itself"), field in (:data_id, :ns_id)
            f = create_gds(fn)
            add_gdsn(f, "x", [1, 2])
            add_gdsn(addfolder_gdsn(f, "d"), "y", [3])
            w = add_gdsn(f, "w", [4, 5])
            setproperty!(w, field, other(what, f))
            field == :ns_id && (w.changed = false)
            close_gds(f)
            f = open_gds(fn, false)
            delete_gdsn(index_gdsn(f, "w"))
            add_gdsn(f, "new", 1:100)
            close_gds(f)
            reopen(fn) do f
                @test ls_gdsn(f) == ["x", "d", "new"]
                @test read_gdsn(index_gdsn(f, "x")) == [1, 2] && read_gdsn(index_gdsn(f, "d/y")) == [3]
                @test read_gdsn(index_gdsn(f, "new")) == 1:100
            end
        end
    end
end

@testset "damaged sizes do not need a huge amount of memory" begin
    with_gds() do fn
        f = create_gds(fn)
        n = add_gdsn(f, "x", Int32.(1:100)); m = add_gdsn(f, "z", Int32.(1:100_000); compress="ZIP_RA")
        digest = digest_gdsn(n)
        size_at = CoreArrayGDS._data_start(f.blocks.streams[n.data_id].blocks[1]) - 6
        count_at = CoreArrayGDS._data_start(f.blocks.streams[m.data_id].blocks[1]) + 6
        close_gds(f)
        open(fn, "r+") do io
            seek(io, size_at); CoreArrayGDS.write_gdspos(io, Int64(1) << 46)
            seek(io, count_at); write(io, htol(Int32(0x7ffffff0)))          # number of blocks
        end
        reopen(fn) do f
            n, m = index_gdsn(f, "x"), index_gdsn(f, "z")
            @test read_gdsn(n) == 1:100 && read_gdsn(n, [11], [5]) == 11:15  # not damaged
            @test digest_gdsn(n) == digest && objdesp_gdsn(n).size == 400
            for g in (() -> read_gdsn(m), () -> read_gdsn(m, [1], [5]))
                @test (@allocated @test_throws "Invalid number of compression blocks" g()) < 2^26
            end
        end

        # the metadata of a node: the file could not be opened
        f = create_gds(fn)
        n = add_gdsn(f, "x", [1, 2]); add_gdsn(f, "y", [3])
        close_gds(f)
        f = open_gds(fn)
        size_at = CoreArrayGDS._data_start(f.blocks.streams[n.ns_id].blocks[1]) - 6
        close_gds(f)
        open(io -> (seek(io, size_at); CoreArrayGDS.write_gdspos(io, Int64(1) << 46)), fn, "r+")
        reopen(fn) do f
            @test read_gdsn(index_gdsn(f, "x")) == [1, 2] && read_gdsn(index_gdsn(f, "y")) == [3]
        end
    end
end

# Change the bytes of a stream by `f!`, before the compression `pipe`
function damage_stream!(f!, n, id, pipe=nothing)
    raw = CoreArrayGDS.decompress(pipe, CoreArrayGDS.stream_bytes(n.blocks, id))
    f!(raw)
    bytes, pipe = CoreArrayGDS.compress_data(pipe, raw)
    CoreArrayGDS.write_stream!(n.blocks, id, bytes)
    return pipe
end

@testset "damaged elements of variable length" begin
    # A damaged element moves all elements after it: wrong values were read without an error
    N = 200_000
    strs = ["rs$k" for k in 100_001:100_000+N]
    data = ["string" => strs, "cstring" => strs, "string16" => strs,
            "vl_int" => repeat([200, 5000], N ÷ 2), "vl_uint" => repeat([200, 5000], N ÷ 2)]
    # one byte before the element 65537
    function damage!(raw, s)
        i = 100_000
        if startswith(s, "vl")                      # the first byte of an integer becomes the last
            i = findnext(>=(0x80), raw, i); raw[i] ⊻= 0x80
        elseif s == "cstring"                       # one more string
            i = findnext(!=(0x00), raw, i); raw[i] = 0x00
        else                                        # a smaller length
            i = findnext(==(UInt8('r')), raw, i); raw[i-1] -= 0x01
        end
    end
    for compress in ("", "ZIP_RA:16K", "ZIP"), (s, x) in data
        with_gds() do fn
            f = create_gds(fn)
            n = add_gdsn(f, "x", x; storage=s, compress)
            n.pipe = damage_stream!(raw -> damage!(raw, s), n, n.data_id, n.pipe)
            # the checkpoints are damaged, but not the data
            m = add_gdsn(f, "y", x; storage=s, compress)
            damage_stream!(raw -> (raw[7] ⊻= 0x01), m, m.index_id)
            close_gds(f)
            reopen(fn) do f
                n = index_gdsn(f, "x")
                for _ in 1:2
                    @test_throws r"Damaged (strings|integers) found before element 65537" read_gdsn(n)
                    if compress != "ZIP"
                        @test_throws "found before element 65537" read_gdsn(n, [60_000], [N - 60_000])
                        @test read_gdsn(n, [70_000], [100_000]) == x[70_000:169_999]
                        @test read_gdsn(n, [1], [10]) == x[1:10]
                    end
                end
                m = index_gdsn(f, "y")
                @test read_gdsn(m) == x
                @test read_gdsn(m, [2], [N - 1]) == x[2:N]
                @test read_gdsn(m, [140_000], [5]) == x[140_000:140_004]
            end
        end
    end
end

@testset "damaged tables for random access" begin
    N = 300_000
    x = [k % 3 == 0 ? k : 0 for k in 1:N]
    r = [k % 5 == 0 ? k % 100 : k % 7 for k in 1:N]
    with_gds() do fn
        # the element is too large or 0, or the position is too large, in entry 1 or 2
        for (at, v) in ((8:8, 0x7f), (1:8, 0x00), (14:14, 0xff)), k in 0:1
            f = create_gds(fn)
            for (name, v) in ("sp.int32" => x, "rle.int32" => r), c in ("", "ZIP_RA")
                add_gdsn(f, name * c, v; storage=name, compress=c)
            end
            for n in CoreArrayGDS.children(root_gdsn(f))
                damage_stream!(raw -> (raw[at.+14*k] .= v), n, n.index_id)
            end
            close_gds(f)
            reopen(fn) do f
                for n in CoreArrayGDS.children(root_gdsn(f)), start in (1, 100_000, 199_990, 299_990)
                    y = startswith(name_gdsn(n), "sp") ? x : r
                    @test read_gdsn(n, [start], [10]) == y[start:start+9]
                end
            end
        end
    end
end

@testset "data that end too early" begin
    # missing NUL-terminated strings were read as "", and missing sparse elements as 0
    data = ["sp.int32" => [0, 0, 5, 0, 7, 0, 0], "cstring" => ["a", "bc", "d"], "cstring16" => ["a", "bc"],
            "string" => ["a", "bc", "d"], "string16" => ["a", "bc"], "fstring" => ["a", "bc"],
            "vl_int" => [1, 2, 3], "vl_uint" => [1, 2, 3], "rle.int32" => [1, 1, 2],
            "rle.string" => ["a", "a"], "bit2" => [1, 2, 3], "packedreal16" => [1, 2], "int32" => [1, 2, 3]]
    with_gds() do fn
        f = create_gds(fn)
        for (s, x) in data, compress in ("", "ZIP_RA", "ZIP")
            n = add_gdsn(f, s * compress, x; storage=s, compress)
            n.dim = [length(x) + 5]                         # as if damaged
            occursin(r"^(vl_|c?string)", s) || continue
            m = add_gdsn(f, s * compress * "huge", x; storage=s, compress)
            m.dim = [2^31 - 1]
        end
        close_gds(f)
        reopen(fn) do f
            for (s, x) in data, compress in ("", "ZIP_RA", "ZIP")
                n = index_gdsn(f, s * compress)
                @test_throws Exception read_gdsn(n)
                @test_throws Exception read_gdsn(n, [2], [length(x) + 4])
                compress == "ZIP" || @test read_gdsn(n, [1], [2]) == x[1:2]
            end
            for name in filter(endswith("huge"), ls_gdsn(f))        # no memory for the elements
                n = index_gdsn(f, name)
                @test (@allocated @test_throws GDSArrayError read_gdsn(n)) < 2^26
            end
        end
    end
end

@testset "after an error, elements that are not damaged are read correctly" begin
    # The third string becomes shorter, and what is left of it is taken as one more string:
    # the positions found in the data are wrong up to the next checkpoint in the file. They
    # were used again after an error.
    N = 140_000
    x = [k == 3 ? "ab\x01c" : "s$(k % 10)" for k in 1:N]
    for compress in ("", "ZIP_RA:16K")
        with_gds() do fn
            f = create_gds(fn)
            n = add_gdsn(f, "x", x; compress)
            raw = CoreArrayGDS.decompress(n.pipe, CoreArrayGDS.stream_bytes(n.blocks, n.data_id))
            raw[first(findfirst(codeunits("\x04ab\x01c"), raw))] = 0x02
            raw[end-149] = 0xff                             # the length of the string N - 49
            bytes, n.pipe = CoreArrayGDS.compress_data(n.pipe, raw)
            CoreArrayGDS.write_stream!(n.blocks, n.data_id, bytes)
            CoreArrayGDS.set_changed!(n)
            close_gds(f)
            reopen(fn) do f
                n = index_gdsn(f, "x")
                for r in (2:N, N-9:N, 66_000:N)
                    @test_throws CoreArrayError read_gdsn(n, [first(r)], [length(r)])
                    @test all(k -> read_gdsn(n, [k], [5]) == x[k:k+4], (66_000, 80_000, 135_000))
                    @test read_gdsn(n, [1], [2]) == x[1:2]
                end
            end
        end
    end
end

@testset "demo file" begin
    # written by an old version of gdsfmt, with version 1.0 of the RA streams
    fn = joinpath(@__DIR__, "..", "demo", "data", "ceu_exon.gds")
    reopen(fn) do f
        n = index_gdsn(f, "genotype/data")
        d = objdesp_gdsn(n)
        @test d isa type_infogdsn
        @test (d.name, d.storage, d.trait, d.gds_type, d.encoder, d.compress, d.size, d.good) ==
            ("data", "dBit2", "Bit2", "Integer", "LZMA_ra", "LZMA_RA.def:256K", 15954, true)
        geno = read_gdsn(n)
        @test size(geno) == (2, 90, 1348) == Tuple(d.dim)
        @test sum(Int, geno) == 84331
        @test read_gdsn(n, [1, 11, 1001], [2, 20, 100]) == geno[:, 11:30, 1001:1100]
        @test length(unique(read_gdsn(index_gdsn(f, "sample.id")))) == 90
        @test issorted(read_gdsn(index_gdsn(f, "variant.id")))
    end
end

@testset "display" begin
    with_gds() do fn
        f = create_gds(fn)
        g = addfolder_gdsn(f, "grp")
        n = add_gdsn(g, "x", Int32[1, 2, 3])
        put_attr_gdsn(n, "R.class", "factor"); put_attr_gdsn(n, "R.levels", ["a", "b", "c"])
        put_attr_gdsn(add_gdsn(g, "gone", [1.5]), "R.invisible", 1)
        add_gdsn(f, "s", ["a", "bc"])
        sync_gds(f)
        @test ls_gdsn(g) == ["x"] && ls_gdsn(g, true) == ["x", "gone"]
        @test sprint(show, root_gdsn(f)) == """
            +    [  ]
            |--+ grp   [  ]
            |  \\--+ x   { Int32,factor 3, 12B } *
            \\--+ s   { Str8 2, 5B }
            """
        @test sprint(io -> show(io, g; all=true, attr=true)) == """
            + grp   [  ]
            |--+ x   { Int32,factor 3, 12B } *< R.class: factor; R.levels: a, b, c
            \\--+ gone   { Float64 1, 8B } *< R.invisible: 1
            """
        @test sprint(io -> show(io, g; expand=false)) == "+ grp   [  ]\n"
        close_gds(f)
    end
end

@testset "run-length encoded arrays" begin
    nan = reinterpret(Float64, 0x7ff00000000007a2)            # NA in R
    block = [fill(7, 1000); 0:999; [(i * 7919) % 251 for i in 1:1000]; repeat([1, 1, 2], 300)]
    long = repeat(block, 60)
    data = ["rle.int32" => Int32.(long), "rle.uint8" => UInt8.(long .% 256),
        "rle.int32" => Int32[typemax(Int32) - 1, typemax(Int32), typemin(Int32), typemin(Int32) + 1],
        "rle.int64" => collect(-5:2:10^6), "rle.int64" => Int64[], "rle.float32" => Float32.(0:0.1:500),
        "rle.float64" => [NaN, NaN, nan, -0.0, 0.0, Inf, Inf, Inf, -Inf, 1, 1.1, 1.2, 1.3],
        "rle.float64" => collect(1:0.1:9000), "rle.string" => ["x"^(i % 400) for i in 1:10000],
        "rle.string" => repeat(["a", "a", "é中", ""], 3000)]
    M = reshape(Int32.(long[1:120000]), 300, 400)
    with_gds() do fn
        for compress in ("", "LZMA_RA", "ZIP")
            f = create_gds(fn)
            for (i, (storage, A)) in enumerate(data)
                add_gdsn(f, "x$i", A; storage, compress)
            end
            add_gdsn(f, "matrix", M; storage="rle.int32", compress)
            close_gds(f)
            reopen(fn) do f
                for (i, (_, A)) in enumerate(data)
                    n = index_gdsn(f, "x$i")
                    B = read_gdsn(n)
                    @test n isa GDSRLEArray && eltype(B) == eltype(A) && length(B) == length(A)
                    @test all(B .=== A)
                    isempty(A) && continue
                    for start in (1, cld(length(A), 2), length(A) - length(A) ÷ 10, length(A))
                        count = min(300, length(A) - start + 1)
                        @test all(read_gdsn(n, [start], [count]) .=== A[start:start+count-1])
                    end
                end
                n = index_gdsn(f, "matrix")
                @test read_gdsn(n, [5, 100], [20, 250]) == M[5:24, 100:349]
                @test readex_gdsn(n, ([3, 1, 300], [400, 2])) == M[[3, 1, 300], [400, 2]]
                @test apply_gdsn(n, 2, sum) == vec(sum(M; dims=1))
            end
            # changes
            reopen(fn, false) do f
                n = index_gdsn(f, "x1")
                append_gdsn(n, Int32[1, 2, 3])
                @test read_gdsn(n) == [data[1][2]; 1; 2; 3]
                write_gdsn(n, 1:10)
                @test read_gdsn(n, [9], [2]) == [9, 10]
                compression_gdsn(n, "LZ4")
                @test read_gdsn(n) == 1:10
            end
        end
        # long runs take a few bytes
        f = create_gds(fn)
        @test objdesp_gdsn(add_gdsn(f, "x", collect(1:10^6); storage="rle.int64")).size == 20
        @test_throws InexactError add_gdsn(f, "y", [1.5]; storage="rle.int32")
        close_gds(f)
    end
    # data that do not decode give an error
    with_gds() do fn
        f = create_gds(fn)
        n = add_gdsn(f, "x", Int32[]; storage="rle.int32")
        s = add_gdsn(f, "s", String[]; storage="rle.string")
        good, _ = CoreArrayGDS.encode!(n, Int32[5, 5, 5, 5, 5, 1, 9])
        @test CoreArrayGDS.decode(n, good, 7) == [5, 5, 5, 5, 5, 1, 9]
        for bad in (good[1:end-1], UInt8[], [0x01], [fill(0xff, 12); 0x00],
                    [0x81, 0xff, 0x01, 0x00, 0x00, 0x00, 0x00])
            @test_throws GDSArrayError CoreArrayGDS.decode(n, bad, 7)
        end
        @test_throws GDSArrayError CoreArrayGDS.decode(s, [0x00, 0xff, 0x7f, 0x61], 1)
        close_gds(f)
    end
end

# (size after compression, size before) of the blocks of a node with `_RA` compression
function ra_blocks(n)
    raw = CoreArrayGDS.stream_bytes(n.blocks, n.data_id)
    r = CoreArrayGDS.ra_open((off, len) -> raw[off+1:off+len], typeof(n.pipe), length(raw))
    return collect(zip(r.cmplen, diff(r.rawstart)))
end

@testset "compression options" begin
    with_gds() do fn
        f = create_gds(fn)
        A = Int32.(cumsum(rand(0:50, 100_000)))
        opts = ["$c.$l" for (c, ls) in ("ZIP" => ["min", "fast", "def", "max"], "LZ4" => ["min", "fast", "hc", "max"],
                                        "LZMA" => ["min", "fast", "def", "max"]) for l in ls]
        opts = [opts; replace.(opts, "." => "_RA.")]
        full(o) = o * (occursin("_RA", o) || startswith(o, "LZ4") ? ":256K" : "")
        sizes = [["LZ4:$s" for s in ("64K", "256K", "1M", "4M")];
                 ["$(c)_RA:$s" for c in ("ZIP", "LZ4", "LZMA") for s in CoreArrayGDS.RA_BKSIZE_NAMES]]
        described = Dict(o => full(o) for o in opts)
        for s in sizes
            described[s] = replace(s, ":" => startswith(s, "LZ4") ? ".hc:" : ".def:")
        end
        described["lzma_ra.MAX:1m"] = "LZMA_RA.max:1M"
        described["ZIP:64K"] = "ZIP.def"                         # ignored, as in gdsfmt
        for o in keys(described)
            add_gdsn(f, o, A; compress=o); add_gdsn(f, "empty $o", Int32[]; compress=o)
        end
        for bad in ("GZIP", "ZIP.ultra", "ZIP.", "ZIP_RA:", "ZIP_RA:3M", "ZIP_RA.fast.max", "LZ4.def",
                    "LZ4:16K", "LZMA_RA.none", "ZIP_RA:1M.max", ".max", ":1M")
            @test_throws CoreArrayError add_gdsn(f, "bad", A; compress=bad)
        end
        close_gds(f)
        reopen(fn) do f
            for (o, d) in described
                n = index_gdsn(f, o)
                @test read_gdsn(n) == A && isempty(read_gdsn(index_gdsn(f, "empty $o")))
                @test read_gdsn(n, [70_001], [100]) == A[70_001:70_100]
                @test objdesp_gdsn(n).compress == d == objdesp_gdsn(index_gdsn(f, "empty $o")).compress
            end
            size_of(o) = objdesp_gdsn(index_gdsn(f, o)).size
            @test size_of("ZIP_RA.max") <= size_of("ZIP_RA.def") < size_of("ZIP_RA.min")
            @test size_of("LZMA_RA.def") < size_of("LZMA_RA.min")
            @test size_of("LZ4_RA.hc") < size_of("LZ4_RA.fast")
            @test sizeof(A) < size_of("LZ4_RA.min") < sizeof(A) + 100
        end
    end
end

@testset "size of the compressed blocks" begin
    with_gds() do fn
        f = create_gds(fn)
        random = rand(UInt8, 3_000_000)
        same = repeat(Int32.(1:1000), 1500)
        for (c, extra) in ("ZIP_RA" => 40_000, "LZ4_RA" => 66_000, "LZMA_RA" => 132_000)
            for (s, limit) in ("16K" => 2^14, "256K" => 2^18, "1M" => 2^20)
                blocks = ra_blocks(add_gdsn(f, "$c:$s", random; compress="$c:$s"))
                @test sum(last, blocks) == length(random)
                @test all(b -> limit - 8192 <= b[1] <= limit + extra, blocks[1:end-1])
            end
            # the size is that after compression: these data are in a single block, and
            # not larger than without random access
            n = add_gdsn(f, c, same; compress=c)
            whole = add_gdsn(f, "$c whole", same; compress=chopsuffix(c, "_RA"))
            @test length(ra_blocks(n)) == 1
            @test objdesp_gdsn(n).size < 1.1 * objdesp_gdsn(whole).size + 100
            @test read_gdsn(n) == read_gdsn(whole) == same
        end
        close_gds(f)
    end
end

@testset "changing data keeps the level and the block size" begin
    with_gds() do fn
        f = create_gds(fn)
        A = Int32.(cumsum(rand(0:50, 300_000)))
        for o in ("ZIP.max", "LZ4.fast:1M", "ZIP_RA.fast:16K", "LZ4_RA.max:32K", "LZMA_RA.min:64K")
            whole = add_gdsn(f, "whole $o", A; compress=o)
            n = add_gdsn(f, o, Int32[]; compress=o)
            for r in Iterators.partition(eachindex(A), 7_777)
                append_gdsn(n, A[r])
            end
            readmode_gdsn(n)
            bytes(n) = CoreArrayGDS.stream_bytes(n.blocks, n.data_id)
            @test read_gdsn(n) == A && bytes(n) == bytes(whole)
            same() = @test objdesp_gdsn(n).compress == o
            same()
            append_gdsn(n, A); same()
            write_gdsn(n, A[1:10]); same()
            assign_gdsn(n, whole); same()
            setdim_gdsn(n, [3, 100_000]); permdim_gdsn(n, [2, 1]); same()
            @test read_gdsn(n) == permutedims(reshape(A, 3, :))
            append_gdsn(add_gdsn(f, "unload $o", Int32[]; compress=o), A)
            unload_gdsn(index_gdsn(f, "unload $o"))
            @test objdesp_gdsn(index_gdsn(f, "unload $o")).compress == o
            @test read_gdsn(index_gdsn(f, "unload $o")) == A
        end
        # files may not have the level or the block size, and then there are the defaults
        n = index_gdsn(f, "ZIP_RA.fast:16K")
        n.pipe = typeof(n.pipe)(n.pipe.raw_size, n.pipe.cmp_size, -1, -1)
        @test objdesp_gdsn(n).compress == "ZIP_RA"
        write_gdsn(n, A)
        @test objdesp_gdsn(n).compress == "ZIP_RA.def:256K" && read_gdsn(n) == A
        n.pipe = CoreArrayGDS.PipeUnknown("NEW_ra", 1, 1, 2, 4)
        @test_throws CoreArrayError write_gdsn(n, A)
        close_gds(f)
    end
end

@testset "LZ4 without random access" begin
    with_gds() do fn
        f = create_gds(fn)
        A = repeat(Int32.(1:1000), 500)
        n = add_gdsn(f, "x", A; compress="LZ4")
        add_gdsn(f, "empty", Int32[]; compress="LZ4")
        @test objdesp_gdsn(n).compress == "LZ4.hc:256K" && objdesp_gdsn(n).size < 100000
        close_gds(f)
        reopen(fn) do f
            @test read_gdsn(index_gdsn(f, "x")) == A
            @test read_gdsn(index_gdsn(f, "x"), [499999], [2]) == [999, 1000]
            @test read_gdsn(index_gdsn(f, "empty")) == Int32[]
        end
    end
end
