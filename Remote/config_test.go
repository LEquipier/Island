package main

import (
	"bytes"
	"encoding/json"
	"os"
	"path/filepath"
	"testing"
)

func TestManualAndAutomaticCompaction(t *testing.T) {
	path := "/home/test/.island/bin/island-remote"
	flags := map[string]record{"PreCompact": {"command": "'" + path + "' --source claude --event PreCompact"}}
	data, err := changeJSON([]byte("{}"), "grouped", path, flags)
	if err != nil || !bytes.Contains(data, []byte("manual|auto")) {
		t.Fatal("missing compaction filter", err)
	}
}
func TestConflictOnlyBlocksInteractiveHandlers(t *testing.T) {
	path := "/home/test/.island/bin/island-remote"
	original := []byte("{\"hooks\":{\"PermissionRequest\":[{\"hooks\":[{\"command\":\"existing\"}]}]}}")
	cmd := "'" + path + "' --source claude --event PermissionRequest"
	install := map[string]record{"PermissionRequest": {"command": cmd}}
	if _, err := changeJSON(original, "grouped", path, install); err == nil {
		t.Fatal("two interactive handlers could overlap")
	}
	install["PermissionRequest"]["command"] = cmd + " --observe-only"
	data, err := changeJSON(original, "grouped", path, install)
	if err != nil || !bytes.Contains(data, []byte("existing")) {
		t.Fatal(err)
	}
	later, err := changeJSON(data, "grouped", path, nil)
	if err != nil || bytes.Contains(later, []byte(path)) || !bytes.Contains(later, []byte("existing")) {
		t.Fatal("removal did not preserve prior command")
	}
}
func TestRateLimitsNeverContainSurroundingText(t *testing.T) {
	event := record{"payload": record{"message": "must-not-leave", "rate_limits": record{"primary": record{"used_percent": 31, "window_minutes": 300, "resets_at": 1900000000, "label": "must-not-leave"}, "account": "must-not-leave"}}}
	raw, _ := json.Marshal(event)
	out := limitSnapshot("codex", raw)
	if bytes.Contains(out, []byte("must-not-leave")) || !bytes.Contains(out, []byte("31")) {
		t.Fatal("rate window not sanitized")
	}
	if len(limitSnapshot("other", raw)) != 0 {
		t.Fatal("unconfigured source")
	}
}
func TestUntrustedPathCannotEscape(t *testing.T) {
	home := t.TempDir()
	if err := os.Symlink("/tmp", filepath.Join(home, "test-link")); err != nil {
		t.Fatal(err)
	}
	for _, path := range []string{"/tmp/not-local", "../not-local", "a/../settings", "test-link/config", "./bad", "settings;whoami"} {
		if _, err := checkedPath(home, path); err == nil {
			t.Fatal("unsafe path", path)
		}
	}
}
func TestDSHSequenceAndRollback(t *testing.T) {
	home := t.TempDir()
	dir := filepath.Join(home, ".dsh")
	if err := os.MkdirAll(dir, 0700); err != nil {
		t.Fatal(err)
	}
	target := filepath.Join(dir, "cordis.patch.yml")
	if err := os.WriteFile(target, []byte("[]\n"), 0600); err != nil {
		t.Fatal(err)
	}
	cfg := configuration{Templates: map[string]template{"dsh": {Agent: "dsh", Format: "dsh", Files: []artifact{{Path: ".dsh/cordis.patch.yml", Content: "- insert: test", Append: true}}}}, Selected: []string{"dsh"}}
	setup := func(c configuration) error {
		input, _ := json.Marshal(c)
		return configure(home, bytes.NewReader(input), &bytes.Buffer{})
	}
	if err := setup(cfg); err != nil {
		t.Fatal(err)
	}
	data, _ := os.ReadFile(target)
	if bytes.Contains(data, []byte("[]")) || !bytes.Contains(data, []byte("- insert:")) {
		t.Fatal("invalid patch")
	}
	cfg.Selected = []string{}
	if err := setup(cfg); err != nil {
		t.Fatal(err)
	}
	data, _ = os.ReadFile(target)
	if string(data) != "[]\n" {
		t.Fatal("DSH rollback changed existing data")
	}
}
