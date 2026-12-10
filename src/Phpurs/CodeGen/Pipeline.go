package Phpurs_CodeGen_Pipeline

import "gopurs/output/gopurs_runtime"

// RefEq compares heap-allocated record values (such as BackendModule) by their
// tagged pointer identity via UnsafePtr. It is only sound for heap records and
// must not be used on unboxed String or Number values.
func RefEq(a gopurs_runtime.Value, b gopurs_runtime.Value) bool {
	return a.Type == b.Type && a.IntVal == b.IntVal && a.UnsafePtr == b.UnsafePtr
}
