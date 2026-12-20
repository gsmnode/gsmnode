package api

import (
	"bytes"
	"context"
	"encoding/json"
	"io"
	"log"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
	"time"

	"smsgateway/apiserver/internal/config"
	"smsgateway/apiserver/internal/pb"
)

// testServer runs the real handler against a stand-in PocketBase. Superuser auth
// is answered here; everything else goes to backend.
func testServer(t *testing.T, backend http.HandlerFunc) http.Handler {
	t.Helper()
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if strings.HasPrefix(r.URL.Path, "/api/collections/_superusers/") {
			_, _ = io.WriteString(w, `{"token":"su"}`)
			return
		}
		backend(w, r)
	}))
	t.Cleanup(srv.Close)
	return New(config.Config{
		PluginsFile: t.TempDir() + "/plugins.json", MessageTTL: time.Minute, AllowOrigins: []string{"*"},
	}, pb.New(srv.URL, "a@b.c", "pw")).Handler()
}

func send(h http.Handler, method, path, body string) *httptest.ResponseRecorder {
	r := httptest.NewRequest(method, path, strings.NewReader(body))
	r.Header.Set("Authorization", "Bearer tok")
	w := httptest.NewRecorder()
	h.ServeHTTP(w, r)
	return w
}

// TestInboundMMSLargerThanAMegabyte: every body used to be capped at 1 MiB, so a
// received picture was refused and, the phone having no copy to retry, lost.
func TestInboundMMSLargerThanAMegabyte(t *testing.T) {
	h := testServer(t, func(w http.ResponseWriter, r *http.Request) {
		if r.Method == http.MethodGet { // the device lookup
			_, _ = io.WriteString(w, `{"items":[{"id":"dev","owner":""}]}`)
			return
		}
		_, _ = io.WriteString(w, `{"id":"in1"}`)
	})
	mms := func(n int) string {
		return `{"type":"mms","phone_number":"+1","attachments":[{"data":"` + strings.Repeat("AAAA", n/4) + `"}]}`
	}
	if w := send(h, "POST", "/api/mobile/v1/inbox", mms(4<<20)); w.Code != http.StatusCreated {
		t.Errorf("4 MiB of attachments: %d %s", w.Code, w.Body)
	}
	if w := send(h, "POST", "/api/mobile/v1/inbox", mms(maxMediaBody+4)); w.Code != http.StatusRequestEntityTooLarge {
		t.Errorf("over the limit: %d %s, want 413", w.Code, w.Body)
	}
}

// TestUpstreamTroubleIsNotAnInvalidToken: clients sign the user out on a 401, so
// a PocketBase hiccup must not be reported as one.
func TestUpstreamTroubleIsNotAnInvalidToken(t *testing.T) {
	for upstream, want := range map[int]int{
		http.StatusUnauthorized:        http.StatusUnauthorized,
		http.StatusForbidden:           http.StatusUnauthorized,
		http.StatusTooManyRequests:     http.StatusBadGateway,
		http.StatusInternalServerError: http.StatusBadGateway,
	} {
		h := testServer(t, func(w http.ResponseWriter, _ *http.Request) { w.WriteHeader(upstream) })
		for _, c := range [][2]string{{"GET", "/api/auth/me"}, {"GET", "/api/auth/validate"}, {"POST", "/api/auth/refresh"}} {
			if w := send(h, c[0], c[1], ""); w.Code != want {
				t.Errorf("%s with PocketBase answering %d: got %d, want %d", c[1], upstream, w.Code, want)
			}
		}
	}
}

// TestIntegrationSaveRefusesUnreadableSettings: the save merges into what is
// stored, so failing to read it and carrying on wiped every other plugin's
// settings from the record.
func TestIntegrationSaveRefusesUnreadableSettings(t *testing.T) {
	h := testServer(t, func(w http.ResponseWriter, r *http.Request) {
		switch {
		case strings.HasSuffix(r.URL.Path, "/auth-refresh"):
			_, _ = io.WriteString(w, `{"token":"t","record":{"id":"u1","role":"user"}}`)
		case r.Method == http.MethodGet:
			w.WriteHeader(http.StatusInternalServerError)
		default:
			t.Errorf("wrote %s %s without having read the record", r.Method, r.URL.Path)
		}
	})
	if w := send(h, "PUT", "/api/integrations/email-to-sms", `{"enabled":true}`); w.Code != http.StatusBadGateway {
		t.Errorf("got %d %s, want 502", w.Code, w.Body)
	}
}

func TestSupersededReport(t *testing.T) {
	cases := []struct {
		name, current, currentErr, report, reportErr string
		want                                         bool
	}{
		{"normal progress", statusProcessed, "", statusSent, "", false},
		{"delivery", statusSent, "", statusDelivered, "", false},
		{"late sent after delivered", statusDelivered, "", statusSent, "", true},
		{"late sent after the radio failed it", statusFailed, "no service", statusSent, "", true},
		{"sent after the sweeper gave up", statusFailed, expiredReason, statusSent, "", false},
		{"retried report", statusSent, "", statusSent, "", true},
		{"failure after sent", statusSent, "", statusFailed, "no service", false},
	}
	for _, c := range cases {
		got := supersededReport(pb.Record{"status": c.current, "error": c.currentErr},
			reportRequest{Status: c.report, Error: c.reportErr})
		if got != c.want {
			t.Errorf("%s: superseded = %v, want %v", c.name, got, c.want)
		}
	}
}

func TestParseTime(t *testing.T) {
	want := time.Date(2026, 7, 21, 14, 30, 0, 0, time.UTC)
	for _, in := range []string{
		"2026-07-21T14:30:00Z", "2026-07-21T16:30:00+02:00", "2026-07-21T14:30:00.000Z",
		"2026-07-21 14:30:00.000Z", "2026-07-21 14:30:00", "2026-07-21T14:30",
	} {
		if got, ok := parseTime(in); !ok || !got.Equal(want) {
			t.Errorf("parseTime(%q) = %v, %v", in, got, ok)
		}
	}
	for _, in := range []string{"", "tomorrow 9am", "14:30"} {
		if _, ok := parseTime(in); ok {
			t.Errorf("parseTime(%q) accepted", in)
		}
	}
}

// TestWebhookFailureLogHidesTheURL goes through a real failed delivery: the HTTP
// client's error repeats the full URL, which redacting our own copy missed.
func TestWebhookFailureLogHidesTheURL(t *testing.T) {
	var buf bytes.Buffer
	log.SetOutput(&buf)
	t.Cleanup(func() { log.SetOutput(io.Discard) })

	body, _ := json.Marshal(map[string]string{"event": "sms:received"})
	for _, u := range []string{"http://127.0.0.1:1/api/webhook/SECRET", "http://host:bad/api/webhook/SECRET"} {
		deliverWebhook(context.Background(), u, "", body)
	}
	if buf.Len() == 0 {
		t.Fatal("nothing logged")
	}
	if strings.Contains(buf.String(), "SECRET") {
		t.Errorf("the webhook path reached the log: %s", buf.String())
	}
}
