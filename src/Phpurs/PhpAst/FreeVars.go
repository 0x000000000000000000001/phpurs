package Phpurs_PhpAst_FreeVars

import (
	"gopurs/output/gopurs_runtime"
	"unsafe"
)

// Concurrency invariant: allocate `cache` per invocation (inside the returned
// closure, never at package scope) because `Phpurs.Build.Parallel` evaluates
// the `freeVars` CAF concurrently across worker goroutines.
func MemoizeFreeVars(step gopurs_runtime.Value) gopurs_runtime.Value {
	return gopurs_runtime.Func(func(root gopurs_runtime.Value) gopurs_runtime.Value {
		cache := make(map[unsafe.Pointer]gopurs_runtime.Value, 16)
		var recurVal gopurs_runtime.Value
		var computeVal gopurs_runtime.Value
		recurVal = gopurs_runtime.Func(func(expr gopurs_runtime.Value) gopurs_runtime.Value {
			if expr.UnsafePtr != nil {
				if cached, ok := cache[expr.UnsafePtr]; ok {
					return cached
				}
				res := gopurs_runtime.Apply(computeVal, expr)
				cache[expr.UnsafePtr] = res
				return res
			}
			return gopurs_runtime.Apply(computeVal, expr)
		})
		computeVal = gopurs_runtime.Apply(step, recurVal)
		return gopurs_runtime.Apply(recurVal, root)
	})
}
