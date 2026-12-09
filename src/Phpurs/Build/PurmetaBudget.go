package Phpurs_Build_PurmetaBudget

import (
	"encoding/json"
	"gopurs/output/gopurs_runtime"
	"strconv"
	"strings"
)

func phpursIsDigits(s string) bool {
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

func ParseBudgetImpl(left gopurs_runtime.Value, absent gopurs_runtime.Value, right gopurs_runtime.Value, args []string) gopurs_runtime.Value {
	const flag = "--purmeta-cache-mib"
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
		if !phpursIsDigits(val) {
			q, _ := json.Marshal(val)
			return gopurs_runtime.Apply(left, gopurs_runtime.Str("Invalid value for "+flag+": "+string(q)+"; expected a non-negative integer MiB budget with a safe integer byte count"))
		}
		n, err := strconv.ParseInt(val, 10, 64)
		const maxSafeMiB = 9007199254740991 / (1024 * 1024)
		if err != nil || n < 0 || n > maxSafeMiB {
			q, _ := json.Marshal(val)
			return gopurs_runtime.Apply(left, gopurs_runtime.Str("Invalid value for "+flag+": "+string(q)+"; expected a non-negative integer MiB budget with a safe integer byte count"))
		}
		return gopurs_runtime.Apply(right, gopurs_runtime.Float(float64(n*1024*1024)))
	}
	return absent
}
