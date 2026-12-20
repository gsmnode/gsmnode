package config

import (
	"os"
	"path/filepath"
	"slices"
	"testing"
)

// TestOverriddenByEnv: the panel saves settings to .env, but a variable the
// process was started with wins over the file, so the panel has to say so.
func TestOverriddenByEnv(t *testing.T) {
	file := filepath.Join(t.TempDir(), ".env")
	if err := os.WriteFile(file, []byte("CFGTEST_FILE=a\nCFGTEST_BOTH=a\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	t.Setenv("CFGTEST_BOTH", "compose")
	t.Setenv("CFGTEST_FILE", "") // registers the cleanup
	os.Unsetenv("CFGTEST_FILE")
	loadDotEnv(file)

	got := OverriddenByEnv(map[string]string{"CFGTEST_FILE": "b", "CFGTEST_BOTH": "b", "CFGTEST_NEW": "b"})
	if want := []string{"CFGTEST_BOTH"}; !slices.Equal(got, want) {
		t.Errorf("got %v, want %v", got, want)
	}
	if got := OverriddenByEnv(map[string]string{"CFGTEST_BOTH": "compose"}); len(got) != 0 {
		t.Errorf("an unchanged value is not at risk: %v", got)
	}
}
