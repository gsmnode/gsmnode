package emailtosms

import (
	"context"
	"errors"
	"net"
	"slices"
	"strings"
	"testing"

	"github.com/emersion/go-imap/v2"
	"github.com/emersion/go-imap/v2/imapclient"
	"github.com/emersion/go-imap/v2/imapserver"
	"github.com/emersion/go-imap/v2/imapserver/imapmemserver"
)

// testMailbox serves an in-memory INBOX holding msgs and returns a client
// logged in to it.
func testMailbox(t *testing.T, msgs ...string) *imapclient.Client {
	t.Helper()
	user := imapmemserver.NewUser("u", "p")
	if err := user.Create("INBOX", nil); err != nil {
		t.Fatal(err)
	}
	mem := imapmemserver.New()
	mem.AddUser(user)
	srv := imapserver.New(&imapserver.Options{
		NewSession: func(*imapserver.Conn) (imapserver.Session, *imapserver.GreetingData, error) {
			return mem.NewSession(), nil, nil
		},
		InsecureAuth: true,
	})
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	go func() { _ = srv.Serve(ln) }()
	t.Cleanup(func() { _ = srv.Close() })

	c, err := imapclient.DialInsecure(ln.Addr().String(), nil)
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = c.Close() })
	if err := c.Login("u", "p").Wait(); err != nil {
		t.Fatal(err)
	}
	for _, m := range msgs {
		cmd := c.Append("INBOX", int64(len(m)), nil)
		if _, err := cmd.Write([]byte(m)); err != nil {
			t.Fatal(err)
		}
		if err := cmd.Close(); err != nil {
			t.Fatal(err)
		}
		if _, err := cmd.Wait(); err != nil {
			t.Fatal(err)
		}
	}
	return c
}

// seen returns the sequence numbers flagged as read.
func seen(t *testing.T, c *imapclient.Client) []uint32 {
	t.Helper()
	sd, err := c.Search(&imap.SearchCriteria{Flag: []imap.Flag{imap.FlagSeen}}, &imap.SearchOptions{ReturnAll: true}).Wait()
	if err != nil {
		t.Fatal(err)
	}
	return sd.AllSeqNums()
}

const (
	smsMail   = "From: a@b.c\r\nTo: +15551234567@sms.test\r\nSubject: s\r\nContent-Type: text/plain\r\n\r\nhello\r\n"
	otherMail = "From: boss@b.c\r\nTo: me@b.c\r\nSubject: private\r\nContent-Type: text/plain\r\n\r\nread me\r\n"
)

func withHost(t *testing.T, h Host) {
	t.Helper()
	UseHost(h)
	t.Cleanup(func() { host = nil })
}

// TestPollLeavesOtherMailUnread: the mailbox being polled is a person's own, so
// only mail that became an SMS may be touched. Fetching a body without PEEK
// marks the message read, which silently marked the whole mailbox.
func TestPollLeavesOtherMailUnread(t *testing.T) {
	fh := &fakeHost{}
	withHost(t, fh)
	c := testMailbox(t, otherMail, smsMail)

	for range 2 { // the second poll must not send it again
		if err := pollInbox(context.Background(), c, "owner", "INBOX", "sms.test"); err != nil {
			t.Fatal(err)
		}
	}
	if want := []string{"owner:+15551234567:hello"}; !slices.Equal(fh.sent, want) {
		t.Errorf("sent = %v, want %v", fh.sent, want)
	}
	if got := seen(t, c); !slices.Equal(got, []uint32{2}) {
		t.Errorf("messages marked read = %v, want only [2]", got)
	}
}

type failingHost struct{ fakeHost }

func (*failingHost) EnqueueSMS(context.Context, string, []string, string) error {
	return errors.New("no device")
}

// TestPollRetriesAfterFailedEnqueue: mail that could not be queued has to stay
// unread, or the next poll would never find it again.
func TestPollRetriesAfterFailedEnqueue(t *testing.T) {
	withHost(t, &failingHost{})
	c := testMailbox(t, smsMail)
	if err := pollInbox(context.Background(), c, "owner", "INBOX", "sms.test"); err == nil {
		t.Error("a failed enqueue should surface in the plugin's health")
	}
	if got := seen(t, c); len(got) != 0 {
		t.Fatalf("failed mail was marked read: %v", got)
	}

	fh := &fakeHost{}
	UseHost(fh)
	if err := pollInbox(context.Background(), c, "owner", "INBOX", "sms.test"); err != nil {
		t.Fatal(err)
	}
	if len(fh.sent) != 1 {
		t.Errorf("retry sent %v, want the one message", fh.sent)
	}
}

// TestParseBodyPrefersBodyOverAttachment: an ordinary HTML email nests its text
// inside multipart/alternative, so a text attachment used to win over it.
func TestParseBodyPrefersBodyOverAttachment(t *testing.T) {
	raw := strings.ReplaceAll(`MIME-Version: 1.0
Content-Type: multipart/mixed; boundary=OUT

--OUT
Content-Type: multipart/alternative; boundary=IN

--IN
Content-Type: text/plain

the body
--IN
Content-Type: text/html

<p>the body</p>
--IN--
--OUT
Content-Type: text/plain; name=log.txt
Content-Disposition: attachment; filename=log.txt

attachment text
--OUT--
`, "\n", "\r\n")
	if got := parseBody([]byte(raw)); got != "the body" {
		t.Errorf("parseBody = %q, want %q", got, "the body")
	}
}

func TestParseBodyIgnoresBinaryParts(t *testing.T) {
	raw := "MIME-Version: 1.0\r\nContent-Type: multipart/mixed; boundary=BB\r\n\r\n" +
		"--BB\r\nContent-Type: image/png\r\n\r\n\x89PNGdata\r\n--BB--\r\n"
	if got := parseBody([]byte(raw)); got != "" {
		t.Errorf("an image became the SMS text: %q", got)
	}
}

// TestParseBodyUnknownCharset: go-message reports an unknown charset as an error
// but still returns the message; treating that as unparseable texted the raw
// headers to the recipient.
func TestParseBodyUnknownCharset(t *testing.T) {
	raw := "From: a@b.c\r\nContent-Type: text/plain; charset=x-nope\r\n\r\nhello\r\n"
	if got := parseBody([]byte(raw)); got != "hello" {
		t.Errorf("parseBody = %q, want %q", got, "hello")
	}
}
