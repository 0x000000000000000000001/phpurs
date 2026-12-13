// Handwritten FFI for Phpurs.Frontend.MuHost.Perf; keep in sync with Perf.purs.
package Phpurs_Frontend_MuHost_Perf

import (
	"math"
	"strconv"
	"strings"
	"unicode"
)

type MuPerfNumberResult struct {
	Ok    bool
	Value float64
}

type MuPerfIntResult struct {
	Ok    bool
	Value int64
}

type nativePtrMemoEntry[A comparable, B any] struct {
	k A
	v B
}

type nativePtrMemoImpl[A comparable, B any] struct {
	byKey map[A]B
	n     int
	small [4]nativePtrMemoEntry[A, B]
}

type NativePtrMemo struct {
	impl any
}

func NewNativePtrMemo(_ int64) *NativePtrMemo {
	return &NativePtrMemo{}
}

func NativePtrMemoApply[A comparable, B any](m *NativePtrMemo, f func(A) B, v A) B {
	st, ok := m.impl.(*nativePtrMemoImpl[A, B])
	if !ok {
		st = &nativePtrMemoImpl[A, B]{}
		m.impl = st
	}
	if st.byKey != nil {
		if cached, hit := st.byKey[v]; hit {
			return cached
		}
		res := f(v)
		st.byKey[v] = res
		return res
	}
	for i := 0; i < st.n; i++ {
		if st.small[i].k == v {
			return st.small[i].v
		}
	}
	res := f(v)
	if st.byKey != nil {
		st.byKey[v] = res
		return res
	}
	for i := 0; i < st.n; i++ {
		if st.small[i].k == v {
			st.small[i].v = res
			return res
		}
	}
	if st.n < len(st.small) {
		st.small[st.n] = nativePtrMemoEntry[A, B]{k: v, v: res}
		st.n++
		return res
	}
	mp := make(map[A]B, 8)
	for i := 0; i < st.n; i++ {
		mp[st.small[i].k] = st.small[i].v
	}
	mp[v] = res
	st.byKey = mp
	return res
}

type NativeStrInterner struct {
	byStr map[string]string
}

func NewNativeStrInterner(capHint int64) *NativeStrInterner {
	c := int(capHint)
	if c < 16 {
		c = 16
	}
	return &NativeStrInterner{byStr: make(map[string]string, c)}
}

func NativeStrIntern(m *NativeStrInterner, s string) string {
	if id, ok := m.byStr[s]; ok {
		return id
	}
	id := "#" + strconv.Itoa(len(m.byStr))
	m.byStr[s] = id
	return id
}

func JoinStrings(sep string, xs []string) string {
	return strings.Join(xs, sep)
}

func JoinInts(sep string, xs []int64) string {
	n := len(xs)
	if n == 0 {
		return ""
	}
	var sb strings.Builder
	sb.Grow(n * 4)
	sb.WriteString(strconv.FormatInt(xs[0], 10))
	for i := 1; i < n; i++ {
		sb.WriteString(sep)
		sb.WriteString(strconv.FormatInt(xs[i], 10))
	}
	return sb.String()
}

func EscapeJsonString(s string) string {
	needsEscape := false
	for i := 0; i < len(s); i++ {
		c := s[i]
		if c < 0x20 || c == '"' || c == '\\' {
			needsEscape = true
			break
		}
	}
	if !needsEscape {
		return s
	}
	var b strings.Builder
	b.Grow(len(s) + 8)
	const hexChars = "0123456789abcdef"
	for i := 0; i < len(s); i++ {
		c := s[i]
		switch c {
		case '"':
			b.WriteString(`\"`)
		case '\\':
			b.WriteString(`\\`)
		case '\n':
			b.WriteString(`\n`)
		case '\r':
			b.WriteString(`\r`)
		case '\t':
			b.WriteString(`\t`)
		default:
			if c < 0x20 {
				b.WriteString(`\u00`)
				b.WriteByte(hexChars[c>>4])
				b.WriteByte(hexChars[c&0x0f])
			} else {
				b.WriteByte(c)
			}
		}
	}
	return b.String()
}

func EscapeLine(s string) string {
	needs := false
	for i := 0; i < len(s); i++ {
		c := s[i]
		if c == '\\' || c == '\n' || c == '\r' || c == '\t' {
			needs = true
			break
		}
	}
	if !needs {
		return s
	}
	var b strings.Builder
	b.Grow(len(s) + 8)
	for i := 0; i < len(s); i++ {
		switch s[i] {
		case '\\':
			b.WriteString(`\\`)
		case '\n':
			b.WriteString(`\n`)
		case '\r':
			b.WriteString(`\r`)
		case '\t':
			b.WriteString(`\t`)
		default:
			b.WriteByte(s[i])
		}
	}
	return b.String()
}

func UnescapeLine(s string) string {
	if strings.IndexByte(s, '\\') < 0 {
		return s
	}
	var b strings.Builder
	b.Grow(len(s))
	for i := 0; i < len(s); i++ {
		if s[i] == '\\' && i+1 < len(s) {
			i++
			switch s[i] {
			case 'n':
				b.WriteByte('\n')
			case 'r':
				b.WriteByte('\r')
			case 't':
				b.WriteByte('\t')
			case '\\':
				b.WriteByte('\\')
			default:
				b.WriteByte('\\')
				b.WriteByte(s[i])
			}
		} else {
			b.WriteByte(s[i])
		}
	}
	return b.String()
}

func SplitLines(s string) []string {
	return strings.Split(s, "\n")
}

func ParseNumberImpl(s string) MuPerfNumberResult {
	v, err := strconv.ParseFloat(s, 64)
	if err != nil || math.IsNaN(v) || math.IsInf(v, 0) {
		return MuPerfNumberResult{Ok: false, Value: 0}
	}
	return MuPerfNumberResult{Ok: true, Value: v}
}

func ParseHexIntImpl(s string) MuPerfIntResult {
	v, err := strconv.ParseInt(s, 16, 64)
	if err != nil {
		return MuPerfIntResult{Ok: false, Value: 0}
	}
	return MuPerfIntResult{Ok: true, Value: v}
}

func CharFromCode(code int64) string {
	if code >= 0xD800 && code <= 0xDFFF {
		return string([]byte{
			byte(0xE0 | (code >> 12)),
			byte(0x80 | ((code >> 6) & 0x3F)),
			byte(0x80 | (code & 0x3F)),
		})
	}
	return string(rune(code))
}

type NativeCodePoints struct {
	src     string
	isASCII bool
	runes   []rune
}

func NewNativeCodePoints(s string) *NativeCodePoints {
	isASCII := true
	for i := 0; i < len(s); i++ {
		if s[i] >= 0x80 {
			isASCII = false
			break
		}
	}
	if isASCII {
		return &NativeCodePoints{src: s, isASCII: true}
	}
	return &NativeCodePoints{src: s, isASCII: false, runes: []rune(s)}
}

func NativeCodePointsArray(ncp *NativeCodePoints) []int64 {
	if ncp.isASCII {
		s := ncp.src
		out := make([]int64, len(s))
		for i := 0; i < len(s); i++ {
			out[i] = int64(s[i])
		}
		return out
	}
	rs := ncp.runes
	out := make([]int64, len(rs))
	for i, r := range rs {
		out[i] = int64(r)
	}
	return out
}

func NativeCodePointsSlice(ncp *NativeCodePoints, start int64, end int64) string {
	var n int64
	if ncp.isASCII {
		n = int64(len(ncp.src))
	} else {
		n = int64(len(ncp.runes))
	}
	if start < 0 {
		start = 0
	}
	if end > n {
		end = n
	}
	if start >= end {
		return ""
	}
	if ncp.isASCII {
		return strings.Clone(ncp.src[start:end])
	}
	return string(ncp.runes[start:end])
}

func CodePointsToString(cps []int64) string {
	if len(cps) == 0 {
		return ""
	}
	isASCII := true
	for _, cp := range cps {
		if cp >= 0x80 || cp < 0 {
			isASCII = false
			break
		}
	}
	if isASCII {
		buf := make([]byte, len(cps))
		for i, cp := range cps {
			buf[i] = byte(cp)
		}
		return string(buf)
	}
	var b strings.Builder
	b.Grow(len(cps) * 2)
	for _, cp := range cps {
		if cp >= 0xD800 && cp <= 0xDFFF {
			b.WriteByte(byte(0xE0 | (cp >> 12)))
			b.WriteByte(byte(0x80 | ((cp >> 6) & 0x3F)))
			b.WriteByte(byte(0x80 | (cp & 0x3F)))
		} else {
			b.WriteRune(rune(cp))
		}
	}
	return b.String()
}

func IsUnicodeLower(cp int64) bool {
	r := rune(cp)
	return unicode.IsLower(r) || unicode.Is(unicode.Lm, r) || unicode.Is(unicode.Lo, r)
}

func IsUnicodeUpper(cp int64) bool {
	r := rune(cp)
	return unicode.IsUpper(r) || unicode.IsTitle(r)
}

func IsUnicodeOp(cp int64) bool {
	r := rune(cp)
	return unicode.IsSymbol(r) || unicode.IsPunct(r)
}
