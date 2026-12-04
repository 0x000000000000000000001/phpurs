package Phpurs_CodeGen_Pipeline

import "gopurs/output/gopurs_runtime"

func RefEq(a gopurs_runtime.Value, b gopurs_runtime.Value) bool {
	return a.Type == b.Type && a.IntVal == b.IntVal && a.UnsafePtr == b.UnsafePtr
}
