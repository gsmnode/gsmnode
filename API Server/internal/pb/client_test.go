package pb

import (
	"context"
	"encoding/json"
	"fmt"
	"net/http"
	"net/http/httptest"
	"testing"
)

// TestStaleSuperuserTokenIsRefreshed covers a PocketBase restart: its entrypoint
// re-upserts the superuser, which invalidates every token issued before. Record
// endpoints then answer 403 (not 401), and the cached token used to be kept for
// up to ten minutes, failing every request until it aged out.
func TestStaleSuperuserTokenIsRefreshed(t *testing.T) {
	generation := 1
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		valid := fmt.Sprintf("token-%d", generation)
		if r.URL.Path == "/api/collections/_superusers/auth-with-password" {
			_ = json.NewEncoder(w).Encode(map[string]any{"token": valid})
			return
		}
		if r.Header.Get("Authorization") != valid {
			w.WriteHeader(http.StatusForbidden)
			_, _ = w.Write([]byte(`{"message":"Only superusers can perform this action."}`))
			return
		}
		_ = json.NewEncoder(w).Encode(map[string]any{"id": "rec1"})
	}))
	defer srv.Close()

	ctx := context.Background()
	c := New(srv.URL, "a@b.c", "pw")
	if _, err := c.GetOne(ctx, "devices", "rec1"); err != nil {
		t.Fatalf("first call: %v", err)
	}

	calls := map[string]func() error{
		"GetOne": func() error { _, err := c.GetOne(ctx, "devices", "rec1"); return err },
		"List":   func() error { _, err := c.List(ctx, "devices", ListOptions{}); return err },
		"Create": func() error { _, err := c.Create(ctx, "devices", Record{"a": 1}); return err },
		"Update": func() error { _, err := c.Update(ctx, "devices", "rec1", Record{"a": 1}); return err },
		"Delete": func() error { return c.Delete(ctx, "devices", "rec1") },
		"CreateWithFiles": func() error {
			_, err := c.CreateWithFiles(ctx, "inbox", Record{}, "files", []File{{Name: "a", Data: []byte("x")}})
			return err
		},
	}
	for name, call := range calls {
		generation++ // PocketBase restarted
		if err := call(); err != nil {
			t.Errorf("%s after a restart: %v", name, err)
		}
	}
}
