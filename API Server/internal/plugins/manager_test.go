package plugins

import (
	"context"
	"encoding/json"
	"errors"
	"path/filepath"
	"testing"
)

type fakePlugin struct {
	initErr error
	running *int
}

func (f *fakePlugin) Descriptor() Descriptor {
	return Descriptor{Name: "fake", ConfigFields: []ConfigField{
		{Key: "mode", Label: "Mode", Required: true, Default: "a"},
		{Key: "token", Label: "Token", Secret: true},
	}}
}

// Init starts a worker even when it goes on to fail, like a plugin with two
// listeners of which only one can bind.
func (f *fakePlugin) Init(context.Context, map[string]string) error { *f.running++; return f.initErr }
func (f *fakePlugin) HealthCheck(context.Context) Health            { return Health{Status: StatusOK} }
func (f *fakePlugin) Invoke(context.Context, string, json.RawMessage) (json.RawMessage, error) {
	return nil, nil
}
func (f *fakePlugin) Shutdown(context.Context) error { *f.running--; return nil }

func fakeManager(t *testing.T, initErr error, running *int) *Manager {
	m := NewManager(filepath.Join(t.TempDir(), "plugins.json"))
	m.factories["fake"] = func() Plugin { return &fakePlugin{initErr: initErr, running: running} }
	return m
}

// TestFailedInitLeavesNothingRunning: a plugin that fails to start is not kept
// as live, so nothing would ever stop a worker it left behind. Each further save
// added another — for email-to-sms, another poller sending the same mail.
func TestFailedInitLeavesNothingRunning(t *testing.T) {
	running := 0
	m := fakeManager(t, errors.New("port in use"), &running)
	for range 3 {
		if _, err := m.Upsert(context.Background(), "fake", true, nil); err == nil {
			t.Fatal("want the init error reported")
		}
	}
	if running != 0 {
		t.Errorf("%d worker(s) left running after failed inits", running)
	}
	if err := m.Load(); err != nil {
		t.Fatal(err)
	}
	if running != 0 {
		t.Errorf("%d worker(s) left running after Load", running)
	}
}

// TestRequiredFieldMayUseItsDefault: the panel shows a default as placeholder
// text, so leaving such a field alone must not be refused as missing.
func TestRequiredFieldMayUseItsDefault(t *testing.T) {
	running := 0
	m := fakeManager(t, nil, &running)
	if _, err := m.Upsert(context.Background(), "fake", true, map[string]string{"mode": ""}); err != nil {
		t.Errorf("enable with the default in place: %v", err)
	}
}

// TestExternalSecretsStayMaskedWhileDisabled: an external plugin's field list
// comes from its manifest, so while it is off nobody knows which are secret.
func TestExternalSecretsStayMaskedWhileDisabled(t *testing.T) {
	m := NewManager(filepath.Join(t.TempDir(), "plugins.json"))
	if err := m.RegisterExternal("ext", "http://127.0.0.1:1", ""); err != nil {
		t.Fatal(err)
	}
	m.records["ext"].Config = map[string]string{"api_key": "s3cret"}

	v, _ := m.Get("ext")
	if v.Config["api_key"] != secretMask {
		t.Errorf("api_key = %q, want it masked", v.Config["api_key"])
	}
	// Saving the form back must not store the mask over the secret.
	if _, err := m.Upsert(context.Background(), "ext", false, v.Config); err != nil {
		t.Fatal(err)
	}
	if got := m.records["ext"].Config["api_key"]; got != "s3cret" {
		t.Errorf("stored api_key = %q, want it kept", got)
	}
}
