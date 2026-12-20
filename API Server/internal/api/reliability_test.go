package api

import (
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"net/http/httptest"
	"net/url"
	"strings"
	"testing"
)

func sendKeyed(h http.Handler, path, key, body string) *httptest.ResponseRecorder {
	r := httptest.NewRequest("POST", path, strings.NewReader(body))
	r.Header.Set("Authorization", "Bearer tok")
	if key != "" {
		r.Header.Set("Idempotency-Key", key)
	}
	w := httptest.NewRecorder()
	h.ServeHTTP(w, r)
	return w
}

// TestRepeatedReportIsStoredOnce: the phone repeats a report whose answer it
// never saw, which used to store it, and fire its webhooks, a second time.
func TestRepeatedReportIsStoredOnce(t *testing.T) {
	for path, body := range map[string]string{
		"/api/mobile/v1/inbox": `{"phone_number":"+1","message":"hi"}`,
		"/api/mobile/v1/calls": `{"phone_number":"+1","status":"missed"}`,
	} {
		stored := map[string]map[string]any{}
		n := 0
		h := testServer(t, func(w http.ResponseWriter, r *http.Request) {
			switch {
			case r.Method == http.MethodGet && strings.Contains(r.URL.Path, "/devices/"):
				_, _ = io.WriteString(w, `{"items":[{"id":"dev"}],"totalItems":1}`)
			case r.Method == http.MethodGet:
				rec, ok := stored[r.URL.Path[strings.LastIndex(r.URL.Path, "/")+1:]]
				if !ok {
					w.WriteHeader(http.StatusNotFound)
					return
				}
				_ = json.NewEncoder(w).Encode(rec)
			default:
				var rec map[string]any
				_ = json.NewDecoder(r.Body).Decode(&rec)
				id, _ := rec["id"].(string)
				if id == "" {
					n++
					id = fmt.Sprintf("auto%d", n)
				}
				if _, dup := stored[id]; dup {
					w.WriteHeader(http.StatusBadRequest)
					return
				}
				rec["id"] = id
				stored[id] = rec
				_ = json.NewEncoder(w).Encode(rec)
			}
		})

		first, again := sendKeyed(h, path, "event-1", body), sendKeyed(h, path, "event-1", body)
		if first.Code != http.StatusCreated || again.Code != http.StatusOK {
			t.Errorf("%s: got %d then %d, want 201 then 200", path, first.Code, again.Code)
		}
		var a, b struct{ ID string }
		_ = json.Unmarshal(first.Body.Bytes(), &a)
		_ = json.Unmarshal(again.Body.Bytes(), &b)
		if a.ID == "" || a.ID != b.ID {
			t.Errorf("%s: ids %q and %q, want the same record", path, a.ID, b.ID)
		}
		sendKeyed(h, path, "event-2", body)
		if len(stored) != 2 {
			t.Errorf("%s: %d stored for two events", path, len(stored))
		}
		// Phones that send no key keep working as before.
		sendKeyed(h, path, "", body)
		sendKeyed(h, path, "", body)
		if len(stored) != 4 {
			t.Errorf("%s: %d stored, want unkeyed reports stored each time", path, len(stored))
		}
	}
}

func TestDeliveryID(t *testing.T) {
	id := deliveryID("dev", "event-1")
	if len(id) != 15 || strings.Trim(id, "abcdefghijklmnopqrstuvwxyz0123456789") != "" {
		t.Errorf("%q is not a PocketBase record id", id)
	}
	if id == deliveryID("other", "event-1") {
		t.Error("two phones share an id")
	}
}

// TestPullRedelivers: a message is claimed while the answer carrying it is still
// on its way, so when that answer is lost the phone has to be able to ask again.
func TestPullRedelivers(t *testing.T) {
	claimed := 0
	h := testServer(t, func(w http.ResponseWriter, r *http.Request) {
		filter, _ := url.QueryUnescape(r.URL.Query().Get("filter"))
		switch {
		case strings.Contains(r.URL.Path, "/devices/"):
			_, _ = io.WriteString(w, `{"items":[{"id":"dev"}],"totalItems":1}`)
		case r.Method == http.MethodPatch:
			claimed++
			_, _ = io.WriteString(w, `{"id":"new","status":"Processed"}`)
		case strings.Contains(filter, statusPending):
			_, _ = io.WriteString(w, `{"items":[{"id":"new","status":"Pending"}],"totalItems":1}`)
		case strings.Contains(filter, statusProcessed):
			_, _ = io.WriteString(w, `{"items":[{"id":"lost","status":"Processed"}],"totalItems":1}`)
		}
	})
	ids := func(path string) string {
		var out struct{ Items []struct{ ID string } }
		_ = json.Unmarshal(send(h, "GET", path, "").Body.Bytes(), &out)
		var s []string
		for _, i := range out.Items {
			s = append(s, i.ID)
		}
		return strings.Join(s, ",")
	}
	// An older phone does not tell a repeat from a new message and would send it twice.
	if got := ids("/api/mobile/v1/messages"); got != "new" {
		t.Errorf("plain pull: %q, want only the new message", got)
	}
	if got := ids("/api/mobile/v1/messages?redeliver=1"); got != "lost,new" {
		t.Errorf("redelivering pull: %q, want lost,new", got)
	}
	// Touching it would restart the clock of the expiry sweep.
	if claimed != 2 {
		t.Errorf("%d updates, want only the new message claimed each time", claimed)
	}
}

// TestPocketBaseAddressStaysPrivate: it is an internal address, and these answer
// callers who have not proved who they are.
func TestPocketBaseAddressStaysPrivate(t *testing.T) {
	role := "user"
	var host string
	h := testServer(t, func(w http.ResponseWriter, r *http.Request) {
		host = r.Host
		if strings.HasSuffix(r.URL.Path, "/auth-refresh") {
			_, _ = io.WriteString(w, `{"token":"t","record":{"id":"u1","role":"`+role+`"}}`)
		}
	})
	if body := send(h, "GET", "/api/status", "").Body.String(); host == "" || strings.Contains(body, host) {
		t.Errorf("a plain user is told the address: %s", body)
	}
	role = roleSuperadmin
	if body := send(h, "GET", "/api/status", "").Body.String(); !strings.Contains(body, host) {
		t.Errorf("a superadmin is not: %s", body)
	}

	down := testServer(t, func(w http.ResponseWriter, _ *http.Request) {
		c, _, _ := w.(http.Hijacker).Hijack()
		_ = c.Close()
	})
	for _, c := range [][3]string{
		{"GET", "/api/status", ""}, {"GET", "/api/auth/me", ""}, {"GET", "/api/auth/validate", ""},
		{"POST", "/api/auth/refresh", ""}, {"POST", "/api/auth/login", `{"email":"a@b.c","password":"x"}`},
	} {
		if body := send(down, c[0], c[1], c[2]).Body.String(); strings.Contains(body, "/api/collections/") || strings.Contains(body, "/api/health") {
			t.Errorf("%s: %s", c[1], body)
		}
	}
}

// TestUserListIsComplete: everyone past the first 500 was silently missing.
func TestUserListIsComplete(t *testing.T) {
	const total = 1201
	h := testServer(t, func(w http.ResponseWriter, r *http.Request) {
		if strings.HasSuffix(r.URL.Path, "/auth-refresh") {
			_, _ = io.WriteString(w, `{"token":"t","record":{"id":"u1","role":"superadmin"}}`)
			return
		}
		var page, per int
		_, _ = fmt.Sscan(r.URL.Query().Get("page"), &page)
		_, _ = fmt.Sscan(r.URL.Query().Get("perPage"), &per)
		items := []map[string]any{}
		for i := (max(page, 1) - 1) * per; i < min(max(page, 1)*per, total); i++ {
			items = append(items, map[string]any{"id": fmt.Sprint(i)})
		}
		_ = json.NewEncoder(w).Encode(map[string]any{"items": items, "totalItems": total})
	})
	for path, key := range map[string]string{"/api/users": "users", "/api/orgs": "organizations", "/api/devices?scope=all": "items"} {
		var out map[string]json.RawMessage
		_ = json.Unmarshal(send(h, "GET", path, "").Body.Bytes(), &out)
		var list []struct{ ID string }
		_ = json.Unmarshal(out[key], &list)
		seen := map[string]bool{}
		for _, i := range list {
			seen[i.ID] = true
		}
		if len(list) != total || len(seen) != total {
			t.Errorf("%s: %d listed, %d distinct, want %d", path, len(list), len(seen), total)
		}
	}
}
