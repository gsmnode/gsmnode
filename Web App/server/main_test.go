package main

import (
	"net/http"
	"net/http/httptest"
	"net/url"
	"testing"
)

// An API Server behind a name-routed proxy is found by its Host header, so the
// Web App's own host must not be passed on in its place.
func TestAPIProxySendsUpstreamHost(t *testing.T) {
	var gotHost, gotPath string
	upstream := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		gotHost, gotPath = r.Host, r.URL.RequestURI()
	}))
	defer upstream.Close()
	apiURL, err := url.Parse(upstream.URL)
	if err != nil {
		t.Fatal(err)
	}

	req := httptest.NewRequest(http.MethodGet, "http://web.example/api/messages?page=2", nil)
	newAPIProxy(apiURL).ServeHTTP(httptest.NewRecorder(), req)

	if gotHost != apiURL.Host {
		t.Errorf("upstream saw Host %q, want %q", gotHost, apiURL.Host)
	}
	if gotPath != "/api/messages?page=2" {
		t.Errorf("upstream saw %q, want the path and query unchanged", gotPath)
	}
}
