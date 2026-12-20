package emailtosms

import (
	"bytes"
	"io"
	"strings"

	"github.com/emersion/go-message"
	_ "github.com/emersion/go-message/charset" // decode non-UTF-8 bodies
)

// maxBody caps how many bytes of a message we read when extracting the SMS text.
const maxBody = 256 << 10 // 256 KiB

// parseRecipient extracts the phone number from a {phone}@{domain} recipient
// address, validating the domain (case-insensitive). The local part is treated
// as a phone number: everything but digits is stripped, a single leading "+" is
// kept. Returns ("", false) when the domain does not match or no digits remain.
func parseRecipient(addr, domain string) (string, bool) {
	addr = strings.TrimSpace(strings.Trim(addr, "<>"))
	at := strings.LastIndex(addr, "@")
	if at < 0 {
		return "", false
	}
	local, host := addr[:at], addr[at+1:]
	if domain != "" && !strings.EqualFold(strings.TrimSpace(host), domain) {
		return "", false
	}
	return normalizePhone(local)
}

// normalizePhone keeps a single leading "+" and the digits of s.
func normalizePhone(s string) (string, bool) {
	s = strings.TrimSpace(s)
	plus := strings.HasPrefix(s, "+")
	var b strings.Builder
	for _, r := range s {
		if r >= '0' && r <= '9' {
			b.WriteRune(r)
		}
	}
	if b.Len() == 0 {
		return "", false
	}
	if plus {
		return "+" + b.String(), true
	}
	return b.String(), true
}

// parseBody extracts the plain-text SMS body from a raw RFC 5322 message. It
// prefers a text/plain part, at any depth, and falls back to the first other
// textual part. Attachments and non-text parts are never the SMS text. Transfer
// encodings and charsets are decoded by go-message, which returns the message
// undecoded, along with an error, when it does not know one.
func parseBody(raw []byte) string {
	ent, err := message.Read(bytes.NewReader(raw))
	if err != nil && !unknownEncoding(err) {
		// Not a well-formed MIME entity — treat the whole thing as text.
		return strings.TrimSpace(string(raw))
	}
	plain, other := textFromEntity(ent)
	if plain != "" {
		return plain
	}
	return other
}

func unknownEncoding(err error) bool {
	return message.IsUnknownCharset(err) || message.IsUnknownEncoding(err)
}

// textFromEntity returns the first text/plain body in e and the first body of
// any other text type.
func textFromEntity(e *message.Entity) (plain, other string) {
	if mr := e.MultipartReader(); mr != nil {
		for plain == "" {
			part, err := mr.NextPart()
			if err != nil && !unknownEncoding(err) {
				break
			}
			p, o := textFromEntity(part)
			plain = p
			if other == "" {
				other = o
			}
		}
		return plain, other
	}
	if disp, _, _ := e.Header.ContentDisposition(); strings.EqualFold(disp, "attachment") {
		return "", ""
	}
	ct, _, _ := e.Header.ContentType() // text/plain when the header is absent
	ct = strings.ToLower(ct)
	if ct != "" && !strings.HasPrefix(ct, "text/") {
		return "", ""
	}
	b, _ := io.ReadAll(io.LimitReader(e.Body, maxBody))
	text := strings.TrimSpace(string(b))
	if ct == "" || ct == "text/plain" {
		return text, ""
	}
	return "", text
}
