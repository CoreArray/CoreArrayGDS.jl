using Documenter
using CoreArrayGDS

makedocs(
    sitename = "CoreArrayGDS.jl",
    authors = "CoreArrayGDS.jl contributors",
    modules = [CoreArrayGDS],
    format = Documenter.HTML(
        prettyurls = get(ENV, "CI", nothing) == "true",
        canonical = "https://CoreArray.github.io/CoreArrayGDS.jl",
    ),
    pages = [
        "Home" => "index.md",
        "Tutorial (Vignette)" => "tutorial.md",
        "Storage Types & Compression" => "storage.md",
        "Large Files & Memory" => "largefiles.md",
        "Network & Cloud Files" => "network.md",
        "Interoperability with R" => "interop.md",
        "API Reference" => "api.md",
    ],
    checkdocs = :none,
)

deploydocs(
    repo = "github.com/CoreArray/CoreArrayGDS.jl",
    devbranch = "master",
    push_preview = true,
)
