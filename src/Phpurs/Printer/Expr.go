package Phpurs_Printer_Expr

import (
	"fmt"
	"strconv"
	"strings"
)

func ShowInt32Impl(i int64) string {
	return strconv.FormatInt(int64(int32(i)), 10)
}

func EscapePhpStringImpl(s string) string {
	var out strings.Builder
	out.Grow(len(s))
	for _, r := range s {
		switch r {
		case '"':
			out.WriteString(`\"`)
		case '\\':
			out.WriteString(`\\`)
		case '$':
			out.WriteString(`\$`)
		default:
			if r >= 0xd800 && r <= 0xdfff {
				b1 := 0xe0 | (r >> 12)
				b2 := 0x80 | ((r >> 6) & 0x3f)
				b3 := 0x80 | (r & 0x3f)
				fmt.Fprintf(&out, `\x%X\x%X\x%X`, b1, b2, b3)
			} else {
				out.WriteRune(r)
			}
		}
	}
	return out.String()
}
