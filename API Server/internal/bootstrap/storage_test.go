package bootstrap

import (
	"context"
	"encoding/json"
	"io"
	"net/http"
	"net/http/httptest"
	"testing"

	"smsgateway/apiserver/internal/pb"
)

// TestRotatedS3SecretReachesPocketBase: PocketBase masks the stored secret, so a
// boot that compared before writing saw nothing to change when only the secret
// was rotated, and every attachment request kept the old signature.
func TestRotatedS3SecretReachesPocketBase(t *testing.T) {
	var stored storageSettings
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch {
		case r.URL.Path == "/api/settings" && r.Method == http.MethodPatch:
			var body struct {
				S3 storageSettings `json:"s3"`
			}
			_ = json.NewDecoder(r.Body).Decode(&body)
			stored = body.S3
		case r.URL.Path == "/api/settings":
			masked := stored
			masked.Secret = "******"
			_ = json.NewEncoder(w).Encode(map[string]any{"s3": masked})
			return
		}
		_, _ = io.WriteString(w, `{"token":"su"}`)
	}))
	defer srv.Close()

	client := pb.New(srv.URL, "a@b.c", "pw")
	for _, secret := range []string{"old", "rotated"} {
		opts := &S3Options{Enabled: true, Bucket: "b", Endpoint: "http://s3", AccessKey: "k", Secret: secret}
		if err := ensureFileStorage(context.Background(), client, opts); err != nil {
			t.Fatal(err)
		}
		if stored.Secret != secret {
			t.Errorf("PocketBase signs with %q, want %q", stored.Secret, secret)
		}
	}
}
