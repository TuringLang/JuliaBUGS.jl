module JuliaBUGSMooncakeExt

using JuliaBUGS: JuliaBUGS
using Mooncake: Mooncake

# The callable holds code and caches, and every model value is an explicit argument.
Mooncake.tangent_type(::Type{<:JuliaBUGS._OpaqueClosureFunction}) = Mooncake.NoTangent

# Mooncake cannot differentiate an opaque closure, so it differentiates the source instead.
Mooncake.@mooncake_overlay function (f::JuliaBUGS._OpaqueClosureFunction)(a, b)
    return f.source(a, b)
end

end
