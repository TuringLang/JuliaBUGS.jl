module JuliaBUGSMooncakeExt

using JuliaBUGS.Model: _NodeBatch, _DataColumn, _batch_length, _batch_node
using Mooncake: Mooncake

# These are read-only scheduling records (indices, spans and singleton
# functions). Avoid allocating and traversing a vector of NoTangents for
# each batch. The node functions themselves are differentiated normally.
Mooncake.tangent_type(::Type{<:_NodeBatch}) = Mooncake.NoTangent
Mooncake.@zero_derivative Mooncake.DefaultCtx Tuple{typeof(_batch_length),_NodeBatch}
Mooncake.@zero_derivative Mooncake.DefaultCtx Tuple{typeof(_batch_node),_NodeBatch,Int}

# This wrapper is reserved for read-only data with scalar, isbits results.
Mooncake.tangent_type(::Type{<:_DataColumn}) = Mooncake.NoTangent
Mooncake.@zero_derivative Mooncake.DefaultCtx Tuple{
    typeof(getindex),_DataColumn,Vararg{Int}
}

end
