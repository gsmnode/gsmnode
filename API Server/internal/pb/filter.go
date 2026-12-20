package pb

import "strings"

var filterEscaper = strings.NewReplacer(`\`, `\\`, `"`, `\"`)

// Quote renders a string as a literal for a PocketBase filter expression, so
// that no value can end the literal early and be read as filter syntax.
//
// Backslashes have to be escaped along with the quotes: escaping only the quote
// turns a value containing \" into \\", which PocketBase reads as an escaped
// backslash followed by the end of the string.
//
// PocketBase releases built on fexpr before v0.6 do not know the \\ escape and
// take any quote preceded by a backslash as escaped, so a value ending in one
// would swallow the closing quote. The trailing space keeps it closed on every
// version; such a value then matches nothing, which is the safe way to fail.
func Quote(s string) string {
	s = filterEscaper.Replace(s)
	if strings.HasSuffix(s, `\`) {
		s += " "
	}
	return `"` + s + `"`
}
