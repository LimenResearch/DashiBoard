abstract type AbstractRegistry end

const REGISTRY = ScopedValue{Maybe{AbstractRegistry}}(nothing)
