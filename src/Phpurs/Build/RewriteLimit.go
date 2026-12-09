package Phpurs_Build_RewriteLimit

import (
	"encoding/json"
	"gopurs/output/gopurs_runtime"
	"strconv"
	"strings"
)

func phpursLimitDigits(s string) bool {
	if s == "" {
		return false
	}
	for i := 0; i < len(s); i++ {
		if s[i] < '0' || s[i] > '9' {
			return false
		}
	}
	return true
}

func ParseLimitImpl(left gopurs_runtime.Value, right gopurs_runtime.Value, defaultLimit int64, args []string) gopurs_runtime.Value {
	const flag = "--rewrite-limit"
	for i := 0; i < len(args); i++ {
		arg := args[i]
		var val string
		found := false
		hasVal := false
		if arg == flag {
			found = true
			if i+1 < len(args) {
				val = args[i+1]
				hasVal = true
			}
		} else if strings.HasPrefix(arg, flag+"=") {
			found = true
			val = arg[len(flag)+1:]
			hasVal = true
		}
		if !found {
			continue
		}
		if !hasVal {
			return gopurs_runtime.Apply(left, gopurs_runtime.Str("Missing value for "+flag))
		}
		n, err := strconv.ParseInt(val, 10, 64)
		if !phpursLimitDigits(val) || err != nil || n < 1 || n > 2147483647 {
			q, _ := json.Marshal(val)
			return gopurs_runtime.Apply(left, gopurs_runtime.Str("Invalid value for "+flag+": "+string(q)+"; expected a positive decimal integer from 1 to 2147483647"))
		}
		return gopurs_runtime.Apply(right, gopurs_runtime.Int(n))
	}
	return gopurs_runtime.Apply(right, gopurs_runtime.Int(defaultLimit))
}
