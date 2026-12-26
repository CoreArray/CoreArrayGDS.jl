using CoreArrayGDS
using Random
using Test
import Sockets

const TESTDIR = @__DIR__
const GDSFN = joinpath(TESTDIR, "test.gds")

# Regenerate the test GDS file with R/gdsfmt if available and not already present.
function maybe_generate_gds()
    isfile(GDSFN) && return
    rscript = Sys.which("Rscript")
    rscript === nothing && error("test.gds missing and Rscript not found to generate it")
    gen = joinpath(TESTDIR, "gen_test_gds.R")
    run(`$rscript $gen $GDSFN`)
end

@testset "CoreArrayGDS" begin

    @testset "low-level codecs" begin
        # packed varint round-trip via the reader against hand-built bytes
        # 300 = 0b100101100 -> packed: 0xAC 0x02
        @test CoreArrayGDS.read_packed_u32(IOBuffer(UInt8[0xAC, 0x02])) == 0x012c
        @test CoreArrayGDS.read_packed_u16(IOBuffer(UInt8[0x7f])) == 0x7f
        @test CoreArrayGDS.read_packed_u64(IOBuffer(UInt8[0x80, 0x01])) == 128
        # 6-byte TdGDSPos little-endian
        @test CoreArrayGDS.read_gdspos(IOBuffer(UInt8[1,0,0,0,0,0])) == 1
        @test CoreArrayGDS.read_gdspos(IOBuffer(UInt8[0,1,0,0,0,0])) == 256
        # property-name 6-bit decoding: length=3, "ABc"
        # build bits LSB-first: len=3 (6 bits), then 'A'=12,'B'=13,'c'=38+2=40
        br = CoreArrayGDS.BitReader(IOBuffer(UInt8[0b00_000011]))  # not a full message; tested below via file
        @test CoreArrayGDS.read_bits(br, 6) == 3
    end

    @testset "open & navigate" begin
        maybe_generate_gds()
        f = open_gds(GDSFN)
        @test name_gdsn(root_gdsn(f), true) == "/"
        names = ls_gdsn(f)
        for n in ("int32", "mat", "vstr", "fstr", "zip_ra", "lzma_ra", "lz4_ra", "grp")
            @test n in names
        end
        @test "inside" in ls_gdsn(index_gdsn(f, "grp"))
        close_gds(f)
    end

    @testset "numeric arrays" begin
        f = open_gds(GDSFN)
        @test read_gdsn(index_gdsn(f, "int8"))    == Int8[-3, 0, 5, 127, -128]
        @test read_gdsn(index_gdsn(f, "int16"))   == Int16[-300, 0, 30000]
        @test read_gdsn(index_gdsn(f, "int32"))   == Int32.(1:10)
        @test read_gdsn(index_gdsn(f, "uint32"))  == UInt32[0, 1, 2, 4000000]
        @test read_gdsn(index_gdsn(f, "float32")) == Float32[1.5, -2.25, 3.125]
        @test read_gdsn(index_gdsn(f, "float64")) == [0.1, 0.2, 0.3, 1e10]
        close_gds(f)
    end

    @testset "matrix orientation" begin
        f = open_gds(GDSFN)
        m = read_gdsn(index_gdsn(f, "mat"))
        @test size(m) == (3, 4)
        @test m == reshape(Int32.(1:12), 3, 4)   # column-major, matches R
        # sub-block read: rows 1:2, cols 2:3
        sub = read_gdsn(index_gdsn(f, "mat"), Int[1, 2], Int[2, 2])
        @test sub == m[1:2, 2:3]
        close_gds(f)
    end

    @testset "strings" begin
        f = open_gds(GDSFN)
        @test read_gdsn(index_gdsn(f, "vstr")) == ["apple", "banana", "kiwi", "x"]
        @test read_gdsn(index_gdsn(f, "fstr")) == ["AA", "BBB", "C"]
        close_gds(f)
    end

    @testset "compression" begin
        f = open_gds(GDSFN)
        @test read_gdsn(index_gdsn(f, "zip"))     == Int32.(1:300)
        @test read_gdsn(index_gdsn(f, "zip_ra"))  == Int32.(1:1000)
        @test read_gdsn(index_gdsn(f, "lzma_ra")) == Float64.(1:500)
        @test read_gdsn(index_gdsn(f, "lz4_ra"))  == Int32.(1:800)
        close_gds(f)
    end

    @testset "attributes" begin
        f = open_gds(GDSFN)
        a = Dict(get_attr_gdsn(index_gdsn(f, "int32")))
        @test a["label"] == "a test integer vector"
        @test a["scale"] == 2.5
        @test a["codes"] == Any[10, 20, 30]
        close_gds(f)
    end

    @testset "objdesp" begin
        f = open_gds(GDSFN)
        d = objdesp_gdsn(index_gdsn(f, "zip_ra"))
        @test d.dim == [1000]
        @test d.storage == "dInt32"
        @test d.trait == "Int32"
        @test d.encoder == "ZIP_ra"
        @test d.good
        close_gds(f)
    end

    @testset "unimplemented editing ops error" begin
        @test_throws Exception cleanup_gds("x.gds")
        @test_throws Exception delete_gdsn(nothing)
    end

    @testset "write round-trip" begin
        tmp = tempname() * ".gds"
        try
            w = create_gds(tmp)
            add_gdsn(w, "iv", Int32[1,2,3,4,5])
            add_gdsn(w, "dv", [0.5, -1.25, 3.0])
            add_gdsn(w, "m", reshape(Int32.(1:12), 3, 4))
            n = add_gdsn(w, "a", Int32[10,20,30])
            put_attr_gdsn(n, "label", "hi")
            put_attr_gdsn(n, "scale", 2.5)
            g = addfolder_gdsn(w, "grp")
            add_gdsn(g, "inside", Int32[7,8,9])
            close_gds(w)

            r = open_gds(tmp)
            @test read_gdsn(index_gdsn(r, "iv")) == Int32[1,2,3,4,5]
            @test read_gdsn(index_gdsn(r, "dv")) == [0.5, -1.25, 3.0]
            @test read_gdsn(index_gdsn(r, "m")) == reshape(Int32.(1:12), 3, 4)
            @test read_gdsn(index_gdsn(r, "grp/inside")) == Int32[7,8,9]
            a = Dict(get_attr_gdsn(index_gdsn(r, "a")))
            @test a["label"] == "hi"
            @test a["scale"] == 2.5
            close_gds(r)
        finally
            isfile(tmp) && rm(tmp)
        end
    end

    # Extended storage classes (bit-packed, packed-real, sparse, varint, cstring).
    @testset "extended storage types" begin
        fn = joinpath(TESTDIR, "types.gds")
        if !isfile(fn)
            rscript = Sys.which("Rscript")
            rscript !== nothing && run(`$rscript $(joinpath(TESTDIR,"gen_types_gds.R")) $fn`)
        end
        if isfile(fn)
            f = open_gds(fn)
            rd(p) = read_gdsn(index_gdsn(f, p))

            @testset "bit-packed unsigned" begin
                @test rd("b1")  == UInt8[0,1,1,0,1,0,0,1,1]
                @test rd("b2")  == UInt8[0,1,2,3,0,1,2,3,2]
                @test rd("b3")  == UInt8[0,1,5,7,3,2]
                @test rd("b12") == UInt16[0,100,2000,4095,1]
                @test rd("b16") == UInt16[0,1,65535,32768,255]
            end
            @testset "bit-packed signed" begin
                @test rd("sb2")  == Int8[-2,-1,0,1,-2,1]
                @test rd("sb7")  == Int8[-64,-1,0,63,10]
                @test rd("sb12") == Int16[-2048,-1,0,2047,5]
                @test rd("sb16") == Int16[-32768,-1,0,32767,7]
            end
            @testset "packed reals" begin
                approxeq(a,b,tol) = length(a)==length(b) &&
                    all(i->(isnan(a[i])&&isnan(b[i]))||abs(a[i]-b[i])<=tol, eachindex(a))
                @test approxeq(rd("pr8"),  [0.1,0.5,-1.2,NaN,1.27], 1e-2)
                @test approxeq(rd("pr16"), [0.1234,-3.2,NaN,2.0], 1e-4)
                @test approxeq(rd("pr24"), [0.001,-0.5,NaN,0.123], 1e-4)
                @test approxeq(rd("pr32"), [0.123456,-7.5,NaN], 1e-5)
            end
            @testset "sparse (2-D)" begin
                spm = rd("spmat")
                @test size(spm) == (3,4)
                exp = zeros(Int32,3,4); exp[1,3]=3; exp[2,2]=5; exp[3,1]=7
                @test Int.(spm) == exp
                @test rd("spr") == reshape([0.0,0.0,1.5,0.0,2.25,0.0], 2, 3)
            end
            @testset "varint & cstring" begin
                @test rd("vl")  == Int64[-5,0,127,-300,100000]
                @test rd("vlu") == UInt64[5,0,127,300,100000]
                @test rd("vs")  == ["foo","","barbaz","x"]
            end
            close_gds(f)
        end
    end

    # All 9 UTF-8/16/32 string variants (incl. CJK + an astral-plane emoji that
    # requires a UTF-16 surrogate pair).
    @testset "UTF-8/16/32 string variants" begin
        fn = joinpath(TESTDIR, "strings.gds")
        if !isfile(fn)
            rscript = Sys.which("Rscript")
            rscript !== nothing &&
                run(setenv(`$rscript $(joinpath(TESTDIR,"gen_strings_gds.R")) $fn`,
                           "LC_ALL"=>"en_US.UTF-8", "LANG"=>"en_US.UTF-8"))
        end
        if isfile(fn)
            f = open_gds(fn)
            want = ["apple", "héllo", "中文字", "emoji😀x", ""]
            for p in ("string","string16","string32",
                      "cstring","cstring16","cstring32",
                      "fstring","fstring16","fstring32")
                @test read_gdsn(index_gdsn(f, p)) == want
            end
            close_gds(f)
        end
    end

    @testset "write all storage types (round-trip)" begin
        tmp = tempname() * ".gds"
        try
            w = create_gds(tmp)
            sv = ["apple", "héllo", "中文字", "emoji😀x", ""]
            for sm in ("string","string16","string32","cstring","cstring16",
                       "cstring32","fstring","fstring16","fstring32")
                add_gdsn(w, sm, sv; storage=sm)
            end
            add_gdsn(w, "b2",  UInt8[0,1,2,3,2];  storage="bit2")
            add_gdsn(w, "b16", UInt16[0,65535,7]; storage="bit16")
            add_gdsn(w, "sb7", Int32[-64,0,63];   storage="sbit7")
            add_gdsn(w, "pr8", [0.1,-1.2,NaN];    storage="packedreal8")
            add_gdsn(w, "pr24",[0.001,-0.5,NaN];  storage="packedreal24")
            add_gdsn(w, "vl",  Int64[-5,0,1<<40]; storage="vl_int")
            add_gdsn(w, "vlu", UInt32[5,0,300];   storage="vl_uint")
            add_gdsn(w, "sp1", Int32[0,0,5,0,7,0,0,3]; storage="sp.int32")
            add_gdsn(w, "spm", reshape(Int32[0,0,3,0,5,0],3,2); storage="sp.int32")
            close_gds(w)

            r = open_gds(tmp)
            for sm in ("string","string16","string32","cstring","cstring16",
                       "cstring32","fstring","fstring16","fstring32")
                @test read_gdsn(index_gdsn(r, sm)) == sv
            end
            @test read_gdsn(index_gdsn(r, "b2"))  == UInt8[0,1,2,3,2]
            @test read_gdsn(index_gdsn(r, "b16")) == UInt16[0,65535,7]
            @test read_gdsn(index_gdsn(r, "sb7")) == Int8[-64,0,63]
            pr = read_gdsn(index_gdsn(r, "pr8"))
            @test isnan(pr[3]) && abs(pr[1]-0.1) < 1e-2 && abs(pr[2]+1.2) < 1e-2
            @test read_gdsn(index_gdsn(r, "vl"))  == Int64[-5,0,1<<40]
            @test read_gdsn(index_gdsn(r, "vlu")) == UInt64[5,0,300]
            @test Int.(read_gdsn(index_gdsn(r, "sp1"))) == [0,0,5,0,7,0,0,3]
            @test Int.(read_gdsn(index_gdsn(r, "spm"))) == reshape([0,0,3,0,5,0],3,2)
            close_gds(r)
        finally
            isfile(tmp) && rm(tmp)
        end
    end

    @testset "write with compression (round-trip)" begin
        tmp = tempname() * ".gds"
        try
            w = create_gds(tmp)
            small = Int32.(1:1000)
            big = Int32.(1:300000)                 # multi-block for the _ra variants
            add_gdsn(w, "zip",     small; compress="ZIP")
            add_gdsn(w, "zip_ra",  big;   compress="ZIP_RA")
            add_gdsn(w, "lzma",    small; compress="LZMA")
            add_gdsn(w, "lzma_ra", big;   compress="LZMA_RA")
            add_gdsn(w, "lz4_ra",  big;   compress="LZ4_RA")
            add_gdsn(w, "f64",     Float64.(1:500); compress="LZMA_RA")
            close_gds(w)

            r = open_gds(tmp)
            @test read_gdsn(index_gdsn(r, "zip"))     == small
            @test read_gdsn(index_gdsn(r, "zip_ra"))  == big
            @test read_gdsn(index_gdsn(r, "lzma"))    == small
            @test read_gdsn(index_gdsn(r, "lzma_ra")) == big
            @test read_gdsn(index_gdsn(r, "lz4_ra"))  == big
            @test read_gdsn(index_gdsn(r, "f64"))     == Float64.(1:500)
            @test objdesp_gdsn(index_gdsn(r, "lzma_ra")).encoder == "LZMA_ra"
            close_gds(r)
            @test_throws Exception add_gdsn(create_gds(tempname()), "x", Int32[1]; compress="LZ5")
        finally
            isfile(tmp) && rm(tmp)
        end
    end

    @testset "in-place editing" begin
        tmp = tempname() * ".gds"
        try
            w = create_gds(tmp)
            add_gdsn(w, "a", Int32[1,2,3])
            add_gdsn(w, "b", Int32[4,5,6])
            n = add_gdsn(w, "keep", Float64[1.5,2.5]; compress="LZMA_RA")
            put_attr_gdsn(n, "units", "m")
            g = addfolder_gdsn(w, "grp"); add_gdsn(g, "c", Int32[7,8,9])
            close_gds(w)

            # open read-write and edit
            f = open_gds(tmp, false)
            @test sort(ls_gdsn(f)) == ["a","b","grp","keep"]
            delete_gdsn(index_gdsn(f, "b"))
            rename_gdsn(index_gdsn(f, "a"), "a2")
            add_gdsn(f, "newv", Int32[100,200])
            add_gdsn(index_gdsn(f, "grp"), "d", Int32[10,11]; compress="ZIP_RA")
            @test read_gdsn(index_gdsn(f, "keep")) == [1.5,2.5]   # verbatim read
            @test name_gdsn(index_gdsn(f, "grp"), true) == "/grp"
            close_gds(f)

            # verify the rewritten file
            r = open_gds(tmp)
            @test sort(ls_gdsn(r)) == ["a2","grp","keep","newv"]
            @test read_gdsn(index_gdsn(r, "a2")) == Int32[1,2,3]
            @test read_gdsn(index_gdsn(r, "keep")) == [1.5,2.5]   # compressed carried verbatim
            @test Dict(get_attr_gdsn(index_gdsn(r, "keep")))["units"] == "m"
            @test read_gdsn(index_gdsn(r, "newv")) == Int32[100,200]
            @test read_gdsn(index_gdsn(r, "grp/d")) == Int32[10,11]
            @test sort(ls_gdsn(index_gdsn(r, "grp"))) == ["c","d"]
            close_gds(r)

            # cleanup_gds (defrag) keeps content intact
            cleanup_gds(tmp)
            r2 = open_gds(tmp)
            @test read_gdsn(index_gdsn(r2, "keep")) == [1.5,2.5]
            @test sort(ls_gdsn(r2)) == ["a2","grp","keep","newv"]
            close_gds(r2)
        finally
            isfile(tmp) && rm(tmp)
        end
    end

    @testset "incremental editing (no full rewrite)" begin
        tmp = tempname() * ".gds"
        try
            w = create_gds(tmp)
            add_gdsn(w, "huge", Int32.(1:1_000_000))   # ~4 MB
            add_gdsn(w, "temp", Int32.(1:2000))
            g = addfolder_gdsn(w, "grp"); add_gdsn(g, "c", Int32[1,2,3])
            close_gds(w)
            sz0 = filesize(tmp)

            # add a small node + delete temp + rename; must NOT rewrite the 4 MB node
            f = open_gds(tmp, false)
            add_gdsn(f, "small", Int32[1,2,3])
            delete_gdsn(index_gdsn(f, "temp"))
            rename_gdsn(index_gdsn(f, "grp/c"), "c2")
            add_gdsn(index_gdsn(f, "grp"), "d", Float64[1.0,2.0]; compress="LZMA_RA")
            close_gds(f)
            sz1 = filesize(tmp)
            @test (sz1 - sz0) < 100_000          # incremental, not a ~4 MB rewrite

            r = open_gds(tmp)
            @test read_gdsn(index_gdsn(r, "huge")) == Int32.(1:1_000_000)  # untouched
            @test read_gdsn(index_gdsn(r, "small")) == Int32[1,2,3]
            @test read_gdsn(index_gdsn(r, "grp/c2")) == Int32[1,2,3]
            @test read_gdsn(index_gdsn(r, "grp/d")) == [1.0,2.0]
            @test "temp" ∉ ls_gdsn(r)
            close_gds(r)

            # free-block reuse: delete then re-add similar size -> little growth
            s_a = filesize(tmp)
            f = open_gds(tmp, false); delete_gdsn(index_gdsn(f, "small")); close_gds(f)
            f = open_gds(tmp, false); add_gdsn(f, "small2", Int32[7,8,9]); close_gds(f)
            @test (filesize(tmp) - s_a) < 1000
            r = open_gds(tmp)
            @test read_gdsn(index_gdsn(r, "small2")) == Int32[7,8,9]
            close_gds(r)
        finally
            isfile(tmp) && rm(tmp)
        end
    end

    @testset "compressed append + readmode_gdsn" begin
        tmp = tempname() * ".gds"
        try
            w = create_gds(tmp)
            add_gdsn(w, "g", Int32[]; storage="int32", compress="LZMA_RA")  # empty
            close_gds(w)

            f = open_gds(tmp, false)
            n = index_gdsn(f, "g")
            append_gdsn(n, Int32.(1:5000))
            append_gdsn(n, Int32.(5001:12000))      # crosses block boundary
            append_gdsn(n, Int32.(12001:15000))
            @test_throws Exception read_gdsn(n)      # not readable until readmode
            readmode_gdsn(n)
            @test read_gdsn(index_gdsn(f, "g")) == Int32.(1:15000)
            close_gds(f)

            r = open_gds(tmp)
            g = index_gdsn(r, "g")
            @test read_gdsn(g) == Int32.(1:15000)    # finalized _ra stream re-reads
            @test objdesp_gdsn(g).encoder == "LZMA_ra"
            @test objdesp_gdsn(g).dim == [15000]
            @test unload_gdsn(g) === nothing         # no-op for a read node, reads still work
            @test read_gdsn(g) == Int32.(1:15000)
            close_gds(r)

            # unload_gdsn discards a pending (unfinalized) from-empty append build
            f2 = open_gds(tmp, false)
            h = add_gdsn(f2, "h", Int32[]; storage="int32", compress="LZMA_RA")
            append_gdsn(h, Int32[1,2,3])             # enters write mode (from empty)
            @test_throws Exception read_gdsn(h)
            unload_gdsn(h)                            # discard the pending append
            @test read_gdsn(h) == Int32[]            # back to empty (build discarded)
            # appending to the already-finalized "g" is atomic (no write mode)
            append_gdsn(index_gdsn(f2, "g"), Int32[15001])
            @test read_gdsn(index_gdsn(f2, "g")) == Int32.(1:15001)
            close_gds(f2)
        finally
            isfile(tmp) && rm(tmp)
        end
    end

    @testset "digest / summarize / is_element" begin
        tmp = tempname() * ".gds"
        try
            w = create_gds(tmp)
            add_gdsn(w, "iv", Int32[1,2,3])
            add_gdsn(w, "fv", [1.0, 2.5, NaN, 4.0])
            add_gdsn(w, "str", string.(1:70_000))
            close_gds(w)
            f = open_gds(tmp)
            # digest of the raw on-disk data stream (matches R digest.gdsn exactly)
            @test digest_gdsn(index_gdsn(f, "iv"), "md5") == "2a1dd1e1e59d0a384c26951e316cd7e6"
            @test digest_gdsn(index_gdsn(f, "iv"), "sha256") ==
                  "4636993d3e1da4e9d6b8f87b79e8f7c6d018580d52661950eabc3845c5897a4d"
            @test length(digest_gdsn(index_gdsn(f, "iv"), "sha1")) == 40
            @test length(digest_gdsn(index_gdsn(f, "iv"), "sha512")) == 128
            # ... and of the table for random access, the value is from R
            @test digest_gdsn(index_gdsn(f, "str")) == "676c8c6d8f0a07c69dd6a9612a492e99"
            # summarize (NaN excluded)
            s = summarize_gdsn(index_gdsn(f, "fv"))
            @test s.min == 1.0 && s.max == 4.0 && s.num_na == 1 && s.n == 4
            # is_element
            @test is_element_gdsn(index_gdsn(f, "iv"), [2,3]) == Bool[0,1,1]
            close_gds(f)
        finally
            isfile(tmp) && rm(tmp)
        end
    end

    @testset "apply_gdsn (margin iteration)" begin
        tmp = tempname() * ".gds"
        try
            w = create_gds(tmp)
            add_gdsn(w, "m", reshape(Float64.(1:12), 3, 4))
            add_gdsn(w, "cm", reshape(Float64.(1:12), 3, 4); compress="LZMA_RA")
            close_gds(w)
            f = open_gds(tmp)
            m = index_gdsn(f, "m"); cm = index_gdsn(f, "cm")
            @test apply_gdsn(m, 2, sum; as_is="double") == [6.0, 15.0, 24.0, 33.0]
            @test apply_gdsn(m, 1, sum; as_is="double") == [22.0, 26.0, 30.0]
            @test apply_gdsn(cm, 2, sum; as_is="double") == [6.0, 15.0, 24.0, 33.0]  # streaming
            @test length(apply_gdsn(m, 2, identity)) == 4
            @test apply_gdsn(m, 2, identity)[2] == [4.0, 5.0, 6.0]
            @test apply_gdsn(m, 2, (i,s)->i; as_is="integer", var_index="relative") == [1,2,3,4]
            @test apply_gdsn(m, 2, sum; as_is="none") === nothing
            # parallel apply (falls back to serial with 1 thread; threaded with -t N)
            @test clusterapply_gdsn(m, 2, sum; as_is="double") == [6.0,15.0,24.0,33.0]
            @test clusterapply_gdsn(cm, 2, sum; as_is="double") == [6.0,15.0,24.0,33.0]
            @test clusterapply_gdsn(m, 2, (i,s)->i; as_is="integer", var_index="relative") == [1,2,3,4]
            close_gds(f)
        finally
            isfile(tmp) && rm(tmp)
        end
    end

    @testset "readex_gdsn (selection read)" begin
        tmp = tempname() * ".gds"
        try
            w = create_gds(tmp)
            add_gdsn(w, "vec", Int32.(1:10))
            add_gdsn(w, "mat", reshape(Int32.(1:12), 3, 4))
            add_gdsn(w, "big", reshape(Int32.(1:(200*40)), 200, 40))
            add_gdsn(w, "cube", reshape(Int32.(1:(4*5*6)), 4, 5, 6))
            close_gds(w)
            f = open_gds(tmp)
            v = index_gdsn(f, "vec"); m = index_gdsn(f, "mat")
            @test readex_gdsn(v, Bool[1,0,1,0,0,1,0,0,0,1]) == Int32[1,3,6,10]
            @test readex_gdsn(v, [2,5,9]) == Int32[2,5,9]
            @test readex_gdsn(m, (Bool[1,0,1], Bool[0,1,1,0])) == Int32[4 7; 6 9]
            @test readex_gdsn(m, ([1,3], [2,3])) == Int32[4 7; 6 9]
            @test readex_gdsn(m, (Bool[0,1,0], nothing)) == reshape(Int32[2,5,8,11], 1, 4)
            # select-while-reading path (IterRDataEx-equivalent): scattered,
            # unsorted and repeated selectors must match the dense reference.
            bigref = reshape(Int32.(1:(200*40)), 200, 40)
            @test readex_gdsn(index_gdsn(f, "big"), ([1, 200], [1, 40])) == bigref[[1,200], [1,40]]
            @test readex_gdsn(index_gdsn(f, "big"), ([5, 1, 1], [40, 2, 40])) == bigref[[5,1,1], [40,2,40]]
            @test readex_gdsn(index_gdsn(f, "big"), (nothing, [3, 39])) == bigref[:, [3,39]]
            cuberef = reshape(Int32.(1:(4*5*6)), 4, 5, 6)
            @test readex_gdsn(index_gdsn(f, "cube"), ([1,4], [2,5], [1,6])) == cuberef[[1,4],[2,5],[1,6]]
            close_gds(f)
        finally
            isfile(tmp) && rm(tmp)
        end
    end

    @testset "readex_gdsn on _ra nodes (shared-block decode cache)" begin
        tmp = tempname() * ".gds"
        try
            ref = reshape(Int32.(1:(300*60)), 300, 60)
            w = create_gds(tmp)
            add_gdsn(w, "zip", ref; compress="ZIP_RA")
            add_gdsn(w, "lzma", ref; compress="LZMA_RA")
            add_gdsn(w, "lz4", ref; compress="LZ4_RA")
            add_gdsn(w, "v", Int32.(1:5000); compress="ZIP_RA")
            close_gds(w)
            f = open_gds(tmp)
            for name in ("zip", "lzma", "lz4")
                m = index_gdsn(f, name)
                @test readex_gdsn(m, ([1, 300], [1, 60])) == ref[[1,300], [1,60]]      # scattered
                @test readex_gdsn(m, ([5, 1, 1], [60, 2, 60])) == ref[[5,1,1], [60,2,60]]  # unsorted+repeat
                @test readex_gdsn(m, (nothing, [3, 40, 59])) == ref[:, [3,40,59]]
                @test readex_gdsn(m, ([10, 20, 30], nothing)) == ref[[10,20,30], :]
            end
            @test readex_gdsn(index_gdsn(f, "v"), [1, 2500, 5000]) == Int32.(1:5000)[[1,2500,5000]]

            # a block shared by several selected slices must decode only once: count
            # the reads made after ra_open (each = one cread of a whole block).
            n = index_gdsn(f, "zip")
            raw = CoreArrayGDS.stream_bytes(n.blocks, n.data_id)
            cnt = Ref(0)
            r = CoreArrayGDS.ra_open((off, len) -> (cnt[] += 1; raw[Int(off)+1:Int(off)+Int(len)]), CoreArrayGDS.PipeZRA, length(raw))
            cnt[] = 0
            for c in 1:5                                  # 5 adjacent columns, one block
                CoreArrayGDS.ra_read_range!(r, Int64((c-1)*300*4), Int64(300*4))
            end
            @test cnt[] == 1                              # exactly one block decoded
            close_gds(f)
        finally
            isfile(tmp) && rm(tmp)
        end
    end

    @testset "read_gdsn sub-block (contiguous span vs thin-row per-slice)" begin
        tmp = tempname() * ".gds"
        try
            nrow, ncol = 8000, 40
            ref = reshape(Int32.(1:(nrow*ncol)), nrow, ncol)
            w = create_gds(tmp)
            add_gdsn(w, "plain", ref)
            add_gdsn(w, "zip", ref; compress="ZIP_RA:16K")
            close_gds(w)
            f = open_gds(tmp)
            for name in ("plain", "zip")
                m = index_gdsn(f, name)
                @test read_gdsn(m, [1, 1], [5, ncol]) == ref[1:5, :]        # thin row (non-contiguous)
                @test read_gdsn(m, [10, 3], [4, 6]) == ref[10:13, 3:8]      # partial rows & cols
                @test read_gdsn(m, [1, 20], [nrow, 11]) == ref[:, 20:30]    # full cols (contiguous)
                @test read_gdsn(m, [1, 1], [nrow, ncol]) == ref            # whole array
                @test read_gdsn(m, [7, 1], [1, ncol]) == ref[7:7, :]        # single row, all cols
                @test read_gdsn(m, [1, 1], [-1, -1]) == ref                # count -1 = to end
            end
            # thin-row read materializes ~its output, not the whole bounding span
            m = index_gdsn(f, "plain")
            read_gdsn(m, [1, 1], [5, ncol])                                # compile
            a = @allocated read_gdsn(m, [1, 1], [5, ncol])
            @test a < nrow * ncol * sizeof(Int32) ÷ 4                      # << full-span (~1.28 MB)
            close_gds(f)
        finally
            isfile(tmp) && rm(tmp)
        end
    end

    @testset "bit-packed ranged reads (Decode2-equivalent, sub-byte offsets)" begin
        tmp = tempname() * ".gds"
        try
            nrow, ncol = 100, 30
            r2  = UInt8.(reshape(0:(nrow*ncol-1), nrow, ncol) .% 4)
            r4  = UInt8.(reshape(0:(nrow*ncol-1), nrow, ncol) .% 16)
            r12 = UInt16.(reshape(0:(nrow*ncol-1), nrow, ncol) .% 4096)
            s7  = Int8.((reshape(0:(nrow*ncol-1), nrow, ncol) .% 128) .- 64)   # signed dSBit7
            r1  = UInt8.(reshape(0:(nrow*ncol-1), nrow, ncol) .% 2)
            w = create_gds(tmp)
            add_gdsn(w, "b1",  r1;  storage="bit1")
            add_gdsn(w, "b2",  r2;  storage="bit2")
            add_gdsn(w, "b4",  r4;  storage="bit4")
            add_gdsn(w, "b12", r12; storage="bit12")
            add_gdsn(w, "s7",  s7;  storage="sbit7")
            add_gdsn(w, "b2z", r2;  storage="bit2", compress="ZIP_RA")   # _ra-compressed bits
            add_gdsn(w, "v",   UInt8.((0:776) .% 2); storage="bit1")     # 1-D, odd length
            close_gds(w)
            f = open_gds(tmp)
            for (name, ref) in (("b1", r1), ("b2", r2), ("b4", r4), ("b12", r12), ("s7", s7), ("b2z", r2))
                m = index_gdsn(f, name)
                @test read_gdsn(m) == ref                                    # full decode
                @test read_gdsn(m, [1, 1], [5, ncol]) == ref[1:5, :]         # thin row (non-contiguous)
                @test read_gdsn(m, [7, 3], [9, 6]) == ref[7:15, 3:8]         # partial rows & cols
                @test read_gdsn(m, [1, 4], [nrow, 5]) == ref[:, 4:8]         # full cols (contiguous)
                @test read_gdsn(m, [1, 1], [nrow, ncol]) == ref             # whole array
                # readex with row offsets that don't land on a byte boundary
                @test readex_gdsn(m, ([3, 1, 1, nrow], [ncol, 2, ncol])) == ref[[3,1,1,nrow], [ncol,2,ncol]]
                @test readex_gdsn(m, (nothing, [5, 17, 29])) == ref[:, [5,17,29]]
                @test readex_gdsn(m, ([2, 9, 50, 99], nothing)) == ref[[2,9,50,99], :]
            end
            # 1-D, non-byte-aligned start (element 10 → bit offset 9)
            v = index_gdsn(f, "v"); refv = read_gdsn(v)
            @test read_gdsn(v, [10], [33]) == refv[10:42]
            @test readex_gdsn(v, [1, 2, 500, 777]) == refv[[1,2,500,777]]
            close_gds(f)
        finally
            isfile(tmp) && rm(tmp)
        end
    end

    @testset "variable-length index reads (varint / sparse / strings)" begin
        tmp = tempname() * ".gds"
        try
            N = 200_000                                  # > 65536 so the index has checkpoints
            vi = Int64[((-1)^i) * (i % 90000) for i in 1:N]
            vu = UInt64[(i * 2654435761) % 90000 for i in 1:N]
            sp = zeros(Int32, N); for i in 1:2:N; sp[i] = Int32((i + 1) ÷ 2); end   # alternating
            sv = [string("id", i, "_", 'a' + (i % 5)) for i in 1:N]
            w = create_gds(tmp)
            add_gdsn(w, "vi", vi; storage="vl_int")
            add_gdsn(w, "vu", vu; storage="vl_uint")
            add_gdsn(w, "sp", sp; storage="sp.int32")
            add_gdsn(w, "cstr", sv; storage="cstring")
            add_gdsn(w, "istr", sv; storage="string")
            close_gds(w)
            f = open_gds(tmp)
            for (name, ref) in (("vi", vi), ("vu", vu), ("sp", sp), ("cstr", sv), ("istr", sv))
                m = index_gdsn(f, name)
                @test read_gdsn(m) == ref                                # full
                for (s, c) in ((1, 8), (70000, 5), (131072, 4), (199995, 6), (65537, 2))
                    @test read_gdsn(m, [s], [c]) == ref[s:s+c-1]          # ranged, across checkpoints
                end
                @test readex_gdsn(m, [1, 70001, 150000, N]) == ref[[1, 70001, 150000, N]]
                @test read_gdsn(m, [90000], [3]) == ref[90000:90002]      # repeat (string cache reuse)
            end
            close_gds(f)
        finally
            isfile(tmp) && rm(tmp)
        end
    end

    @testset "ranged reads for dPackedReal & dFStr (vs full decode)" begin
        tmp = tempname() * ".gds"
        try
            nrow, ncol = 80, 24
            pr16 = round.(reshape((0:(nrow*ncol-1)) ./ 1000, nrow, ncol); digits=4)
            pr8  = round.(reshape(((0:(nrow*ncol-1)) .% 100) ./ 100, nrow, ncol); digits=2)
            pr24 = round.(pr16; digits=5)
            fs   = reshape([string("id", lpad(i, 3, '0')) for i in 1:nrow*ncol], nrow, ncol)
            w = create_gds(tmp)
            add_gdsn(w, "pr16", pr16; storage="packedreal16")
            add_gdsn(w, "pr8",  pr8;  storage="packedreal8")
            add_gdsn(w, "pr24", pr24; storage="packedreal24")     # 3-byte loop path
            add_gdsn(w, "fs",   fs;   storage="fstring")          # dFStr8 (UTF-8)
            add_gdsn(w, "pr16z",pr16; storage="packedreal16", compress="ZIP_RA")
            add_gdsn(w, "fsz",  fs;   storage="fstring", compress="ZIP_RA")
            close_gds(w)
            f = open_gds(tmp)
            eqnan(a, b) = all((a .== b) .| (isnan.(a) .& isnan.(b)))
            cmp(a, b) = eltype(a) <: AbstractFloat ? eqnan(a, b) : a == b
            for name in ("pr16", "pr8", "pr24", "fs", "pr16z", "fsz")
                m = index_gdsn(f, name)
                full = read_gdsn(m)                                  # ground truth
                @test cmp(read_gdsn(m, [1, 1], [5, ncol]), full[1:5, :])      # thin row
                @test cmp(read_gdsn(m, [7, 3], [9, 6]), full[7:15, 3:8])      # partial
                @test cmp(read_gdsn(m, [1, 4], [nrow, 5]), full[:, 4:8])      # full cols
                @test cmp(read_gdsn(m, [1, 1], [nrow, ncol]), full)         # whole
                @test cmp(readex_gdsn(m, ([3, 1, nrow], [ncol, 2, ncol])),
                          full[[3,1,nrow], [ncol,2,ncol]])                   # scattered readex
                @test cmp(readex_gdsn(m, (nothing, [5, 17, 23])), full[:, [5,17,23]])
            end
            close_gds(f)
        finally
            isfile(tmp) && rm(tmp)
        end
    end

    @testset "specialized bit unpackers (dBit1/2/4, dSBit2/4) vs reference" begin
        # brute-force bit-by-bit reference (LSB-first, optional sign extension)
        ref_decode = function (raw, total, nbit, signed, off)
            T = CoreArrayGDS.bit_elem_type(nbit, signed)
            out = Vector{T}(undef, total)
            for i in 0:total-1
                v = 0
                for b in 0:nbit-1
                    p = off + i*nbit + b
                    v |= Int((raw[(p>>3)+1] >> (p&7)) & 0x01) << b
                end
                signed && (v & (1 << (nbit-1))) != 0 && (v -= (1 << nbit))
                out[i+1] = v % T
            end
            return out
        end
        raws = [UInt8[0x1b,0xe4,0x95,0x6a,0xc3,0x3c,0xff,0x00,0x5a,0xa5,0x12,0x9d],
                UInt8[i % 0xff for i in 1:24]]
        for (nbit, signed) in ((1,false),(2,false),(4,false),(2,true),(4,true)),
            raw in raws, off in 0:nbit:7
            maxtot = (length(raw)*8 - off) ÷ nbit
            for total in unique([0,1,2,3,4,5,7,8,9,15,16,17, maxtot-1, maxtot])
                total < 0 && continue
                @test CoreArrayGDS.decode_bitpack(raw, total, nbit, signed; bit_offset=off) ==
                      ref_decode(raw, total, nbit, signed, off)
            end
        end
    end

    @testset "gdsfmt extras (groups A/B/D)" begin
        tmp = tempname() * ".gds"
        payload = tempname() * ".txt"
        out = tempname() * ".txt"
        try
            w = create_gds(tmp)
            add_gdsn(w, "vec", Int32.(1:10))
            add_gdsn(w, "mat", reshape(Int32.(1:12), 3, 4))
            add_gdsn(w, "sp", Int32[0,0,5,0,7]; storage="sp.int32")
            add_gdsn(w, "comp", Int32.(1:500); compress="ZIP_RA")
            addfolder_gdsn(w, "grp")
            close_gds(w)
            write(payload, "stream payload")

            f = open_gds(tmp, false)
            # group A
            @test cnt_gdsn(f) == 5
            @test exist_gdsn(f, "mat") && !exist_gdsn(f, "nope")
            @test is_sparse_gdsn(index_gdsn(f, "sp"))
            @test !is_sparse_gdsn(index_gdsn(f, "vec"))
            # group D
            @test diagnosis_gds(f).num_stream > 0
            @test "ZIP_RA" in system_gds().compression_method
            @test basename(tmp) in basename.(showfile_gds())
            # group B core
            write_gdsn(index_gdsn(f, "vec"), Int32[100,200,300])
            setdim_gdsn(index_gdsn(f, "mat"), [4,3])
            compression_gdsn(index_gdsn(f, "comp"), "LZMA_RA")
            permdim_gdsn(index_gdsn(f, "mat"), [2,1])         # 4x3 -> 3x4
            # group B copy/move/file
            add_gdsn(f, "src", Int32[7,7,7]); add_gdsn(f, "dst", Int32[0,0,0])
            assign_gdsn(index_gdsn(f, "dst"), index_gdsn(f, "src"))
            append_gdsn(index_gdsn(f, "dst"), Int32[8,9])
            moveto_gdsn(index_gdsn(f, "src"), index_gdsn(f, "grp"); relpos="into")
            addfile_gdsn(f, "afile", payload; compress="ZIP_RA")
            close_gds(f)

            r = open_gds(tmp)
            @test read_gdsn(index_gdsn(r, "vec")) == Int32[100,200,300]
            @test size(read_gdsn(index_gdsn(r, "mat"))) == (3,4)
            @test read_gdsn(index_gdsn(r, "comp")) == Int32.(1:500)
            @test objdesp_gdsn(index_gdsn(r, "comp")).encoder == "LZMA_ra"
            @test read_gdsn(index_gdsn(r, "dst")) == Int32[7,7,7,8,9]
            @test ls_gdsn(index_gdsn(r, "grp")) == ["src"]
            getfile_gdsn(index_gdsn(r, "afile"), out)
            @test read(out, String) == "stream payload"
            close_gds(r)
        finally
            for p in (tmp, payload, out); isfile(p) && rm(p); end
        end
    end

    @testset "getfolder_gdsn / delete_attr_gdsn" begin
        tmp = tempname() * ".gds"
        try
            w = create_gds(tmp)
            n = add_gdsn(w, "x", Int32[1,2,3])
            put_attr_gdsn(n, "a", 1); put_attr_gdsn(n, "b", 2)
            g = addfolder_gdsn(w, "grp"); add_gdsn(g, "y", Int32[4,5])
            close_gds(w)

            f = open_gds(tmp, false)
            @test name_gdsn(getfolder_gdsn(index_gdsn(f, "grp/y")), true) == "/grp"
            @test getfolder_gdsn(root_gdsn(f)) === nothing
            delete_attr_gdsn(index_gdsn(f, "x"), "a")
            @test_throws Exception delete_attr_gdsn(index_gdsn(f, "x"), "missing")
            close_gds(f)

            r = open_gds(tmp)
            @test Dict(get_attr_gdsn(index_gdsn(r, "x"))) == Dict("b" => 2)
            close_gds(r)
        finally
            isfile(tmp) && rm(tmp)
        end
    end

    @testset "network / cloud files (HTTP range)" begin
        # A tiny, self-contained HTTP/1.0 server that honours Range requests, so
        # we can exercise open_gds over http:// without external dependencies.
        function serve_range(path, ready, stop)
            srv = Sockets.listen(Sockets.localhost, 0)
            put!(ready, Sockets.getsockname(srv)[2])   # the chosen port
            @async (take!(stop); close(srv))
            try
                while true
                    sock = Sockets.accept(srv)
                    @async begin
                        try
                            req = readuntil(sock, "\r\n\r\n")
                            line1 = first(split(req, "\r\n"))
                            isget = startswith(line1, "GET")
                            m = match(r"bytes=(\d+)-(\d*)"i, req)
                            sz = filesize(path)
                            open(path) do io
                                if !isget                          # HEAD
                                    write(sock, "HTTP/1.0 200 OK\r\nContent-Length: $sz\r\nAccept-Ranges: bytes\r\n\r\n")
                                elseif m !== nothing
                                    lo = parse(Int, m.captures[1])
                                    hi = isempty(m.captures[2]) ? sz - 1 : min(parse(Int, m.captures[2]), sz - 1)
                                    seek(io, lo); data = read(io, hi - lo + 1)
                                    write(sock, "HTTP/1.0 206 Partial Content\r\nContent-Range: bytes $lo-$hi/$sz\r\nContent-Length: $(length(data))\r\n\r\n")
                                    write(sock, data)
                                else
                                    data = read(io)
                                    write(sock, "HTTP/1.0 200 OK\r\nContent-Length: $(length(data))\r\n\r\n")
                                    write(sock, data)
                                end
                            end
                        catch
                        finally
                            close(sock)
                        end
                    end
                end
            catch
            end
        end

        tmp = tempname() * ".gds"
        ready = Channel{Int}(1); stop = Channel{Nothing}(1)
        try
            w = create_gds(tmp)
            add_gdsn(w, "samples", ["NA001", "NA002", "NA003"])
            add_gdsn(w, "vec", Int32[10, 20, 30, 40])
            add_gdsn(w, "mat", reshape(Int32.(1:5000*4), 5000, 4))
            add_gdsn(w, "comp", Int32.(1:50_000); compress="ZIP_RA")
            g = addfolder_gdsn(w, "grp"); add_gdsn(g, "id", Int32[1, 2, 3])
            close_gds(w)

            srv = @async serve_range(tmp, ready, stop)
            port = take!(ready)
            url = "http://127.0.0.1:$port/file.gds"
            ref = reshape(Int32.(1:5000*4), 5000, 4)

            f = open_gds(url)
            @test ls_gdsn(f) == ["samples", "vec", "mat", "comp", "grp"]
            @test read_gdsn(index_gdsn(f, "samples")) == ["NA001", "NA002", "NA003"]
            @test read_gdsn(index_gdsn(f, "vec")) == Int32[10, 20, 30, 40]
            @test read_gdsn(index_gdsn(f, "mat")) == ref
            @test read_gdsn(index_gdsn(f, "mat"), [10, 2], [4, 2]) == ref[10:13, 2:3]  # ranged sub-block
            @test read_gdsn(index_gdsn(f, "grp/id")) == Int32[1, 2, 3]
            c = read_gdsn(index_gdsn(f, "comp"))
            @test length(c) == 50_000 && c[1] == 1 && c[end] == 50_000
            # digest over the network must equal the local digest, byte-for-byte
            g2 = open_gds(tmp)
            @test digest_gdsn(index_gdsn(f, "comp"), "md5") == digest_gdsn(index_gdsn(g2, "comp"), "md5")
            close_gds(g2)
            close_gds(f)

            # custom URL-handler registry (e.g. an s3:// scheme) maps to the server
            register_url_handler("s3test", u -> CoreArrayGDS.CloudStream(url))
            f2 = open_gds("s3test://bucket/file.gds")
            @test read_gdsn(index_gdsn(f2, "vec")) == Int32[10, 20, 30, 40]
            close_gds(f2)

            @test_throws Exception open_gds("nope://x/y.gds")            # unregistered scheme
            @test_throws Exception open_gds(url, false)                 # network is read-only
        finally
            put!(stop, nothing)
            isfile(tmp) && rm(tmp)
        end
    end

    @testset "node types" begin
        include("nodes.jl")
    end

    @testset "cross-tests with gdsfmt" begin
        include("crosstest.jl")
        CrossTest.run()
    end
end
