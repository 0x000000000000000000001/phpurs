package Phpurs_PhpAst_FreeVars

// Concurrency invariant: never share a package-level map because
// `Phpurs.Build.Parallel` translates modules concurrently across goroutines.
func MemoizeFreeVars[K comparable, V any](step func(func(K) V) func(K) V) func(K) V {
	return func(root K) V {
		return NewFreeVarsImpl(step, nil)(root)
	}
}

func NewFreeVarsImpl[K comparable, V any](step func(func(K) V) func(K) V, _ any) func(K) V {
	cache := make(map[K]V, 32)
	var recur func(K) V
	var compute func(K) V
	recur = func(expr K) V {
		if cached, ok := cache[expr]; ok {
			return cached
		}
		res := compute(expr)
		cache[expr] = res
		return res
	}
	compute = step(recur)
	return recur
}
