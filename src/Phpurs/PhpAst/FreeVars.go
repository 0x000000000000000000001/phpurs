package Phpurs_PhpAst_FreeVars

// Concurrency invariant: allocate `cache` per invocation (never at package
// scope) because `Phpurs.Build.Parallel` evaluates `freeVars` concurrently
// across worker goroutines.
func MemoizeFreeVars[K comparable, V any](step func(func(K) V) func(K) V, root K) V {
	cache := make(map[K]V, 16)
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
	return recur(root)
}
