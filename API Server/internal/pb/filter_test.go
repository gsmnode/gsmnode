package pb

import (
	"strings"
	"testing"
)

// scan reads one double-quoted literal off the front of a filter the way
// PocketBase's own parser does, returning its value and whatever follows it.
// modern selects fexpr v0.6+, where a backslash escapes any character; before
// that only the character preceding a quote was looked at.
func scan(t *testing.T, s string, modern bool) (value, rest string) {
	t.Helper()
	if !strings.HasPrefix(s, `"`) {
		t.Fatalf("not a quoted literal: %s", s)
	}
	var out strings.Builder
	escaped := false
	for i := 1; i < len(s); i++ {
		c := s[i]
		switch {
		case escaped:
			if modern && c != '\\' && c != '"' {
				out.WriteByte('\\')
			}
			out.WriteByte(c)
			escaped = !modern && c == '\\'
		case c == '\\':
			escaped = true
			if !modern {
				out.WriteByte(c)
			}
		case c == '"':
			return out.String(), s[i+1:]
		default:
			out.WriteByte(c)
		}
	}
	t.Fatalf("unterminated literal (modern=%v): %s", modern, s)
	return "", ""
}

// TestQuoteCannotBeEscaped is the guard for a filter injection that bypassed
// device authentication outright: only the quote was escaped, so a value
// holding \" closed the literal early and the rest of it ran as filter syntax.
func TestQuoteCannotBeEscaped(t *testing.T) {
	for _, in := range []string{
		`plain`, `say "hi"`, `\" || id != ''//`, `x\`, `x\\`, `\\" || 1=1//`, `"`, `\`, ``,
	} {
		for _, modern := range []bool{true, false} {
			if _, rest := scan(t, Quote(in)+"|END", modern); rest != "|END" {
				t.Errorf("Quote(%q) leaks %q into the filter (modern=%v)", in, rest, modern)
			}
		}
	}
}

func TestQuoteRoundTrips(t *testing.T) {
	for _, in := range []string{`plain`, `say "hi"`, `a\b`, `o'brien@example.com`} {
		if got, _ := scan(t, Quote(in), true); got != in {
			t.Errorf("Quote(%q) reads back as %q", in, got)
		}
	}
}
