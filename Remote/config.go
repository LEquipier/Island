package main

import (
	"bytes"
	"crypto/sha256"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"regexp"
	"sort"
	"strings"
	"syscall"
)

type record = map[string]any

type artifact struct {
	Path, Content string
	Append        bool
}
type template struct {
	Agent, Folder, File, Format, Path string
	Handlers                          map[string]record
	Files                             []artifact
}
type configuration struct {
	Templates  map[string]template
	Selected   []string
	CodexHomes []string
}
type owned struct {
	Agent, Format string
	Original      []byte
	Existing      bool
	Mode          os.FileMode
	Digest        string
	Block         string
}
type writePlan struct {
	path           string
	before, after  []byte
	previous, next bool
	mode           os.FileMode
}

var safeLocation = regexp.MustCompile("^[a-zA-Z0-9_./-]+$")

func privateDir(path string) error {
	err := os.Mkdir(path, 0700)
	if err != nil && !os.IsExist(err) {
		return err
	}
	info, err := os.Lstat(path)
	if err != nil {
		return err
	}
	if !info.IsDir() || info.Mode().Perm()&0077 != 0 {
		return errors.New("Island directory must be private (0700)")
	}
	return nil
}

func checkedPath(base, name string) (string, error) {
	if !safeLocation.MatchString(name) || !filepath.IsLocal(name) || filepath.Clean(name) != name || name == "." {
		return "", errors.New("invalid configuration path")
	}
	path := base
	for _, part := range strings.Split(name, "/") {
		path = filepath.Join(path, part)
		if fi, err := os.Lstat(path); err == nil && fi.Mode()&os.ModeSymlink != 0 {
			return "", errors.New("refusing symbolic link in configuration")
		}
	}
	return path, nil
}

func readConfig(path string) ([]byte, bool, os.FileMode, error) {
	info, err := os.Lstat(path)
	if os.IsNotExist(err) {
		return nil, false, 0600, nil
	}
	if err != nil {
		return nil, false, 0600, err
	}
	if !info.Mode().IsRegular() || info.Size() > 8<<20 {
		return nil, false, 0600, errors.New("unsafe or oversized configuration")
	}
	data, err := os.ReadFile(path)
	return data, true, info.Mode().Perm(), err
}
func digest(d []byte) string { return fmt.Sprintf("%x", sha256.Sum256(d)) }

func replaceFile(path string, data []byte, mode os.FileMode, exists bool) error {
	if !exists {
		err := os.Remove(path)
		if os.IsNotExist(err) {
			return nil
		}
		return err
	}
	if err := os.MkdirAll(filepath.Dir(path), 0700); err != nil {
		return err
	}
	file, err := os.CreateTemp(filepath.Dir(path), ".island-write-")
	if err != nil {
		return err
	}
	defer os.Remove(file.Name())
	defer file.Close()
	if err = file.Chmod(mode); err != nil {
		return err
	}
	if _, err = file.Write(data); err != nil {
		return err
	}
	if err = file.Sync(); err != nil {
		return err
	}
	if err = file.Close(); err != nil {
		return err
	}
	return os.Rename(file.Name(), path)
}

func applyAll(changes []writePlan) error {
	for idx, c := range changes {
		current, present, _, err := readConfig(c.path)
		if err == nil && (present != c.previous || !bytes.Equal(current, c.before)) {
			err = errors.New("configuration changed during update")
		}
		if err == nil {
			err = replaceFile(c.path, c.after, c.mode, c.next)
		}
		if err != nil {
			for n := idx - 1; n >= 0; n-- {
				original := changes[n]
				if restore := replaceFile(original.path, original.before, original.mode, original.previous); restore != nil {
					return fmt.Errorf("rollback failed for %s: %w", filepath.Base(original.path), restore)
				}
			}
			return err
		}
	}
	return nil
}

func dict(root record, key string) (record, error) {
	if value, ok := root[key]; ok {
		if object, ok := value.(record); ok {
			return object, nil
		}
		return nil, fmt.Errorf("expected object at %s", key)
	}
	object := record{}
	root[key] = object
	return object, nil
}
func decode(data []byte, out any) error {
	if !json.Valid(data) {
		return errors.New("invalid JSON, configuration left untouched")
	}
	d := json.NewDecoder(bytes.NewReader(data))
	d.UseNumber()
	return d.Decode(out)
}
func isOurHandler(obj record, helper string) bool {
	for _, key := range []string{"command", "bash"} {
		text, _ := obj[key].(string)
		if text == helper || strings.HasPrefix(text, "'"+helper+"' --source ") {
			return true
		}
	}
	return false
}

func blocking(item record) bool {
	if item["enabled"] == false || item["async"] == true {
		return false
	}
	if nested, ok := item["hooks"].([]any); ok {
		for _, child := range nested {
			if handler, ok := child.(record); ok && blocking(handler) {
				return true
			}
		}
		return false
	}
	encoded, _ := json.Marshal(item)
	return !bytes.Contains(encoded, []byte("--observe-only"))
}

func changeJSON(raw []byte, style, helper string, handlers map[string]record) ([]byte, error) {
	obj := record{}
	if len(raw) > 0 {
		if err := decode(raw, &obj); err != nil || obj == nil {
			return nil, errors.New("unrecognized JSON configuration")
		}
	}
	var hooks record
	var err error
	if style == "droid" {
		hooks = obj
	} else {
		hooks, err = dict(obj, "hooks")
		if err != nil {
			return nil, err
		}
	}
	if style == "zcode" {
		if _, ok := hooks["enabled"]; !ok && len(handlers) > 0 {
			hooks["enabled"] = true
		}
		hooks, err = dict(hooks, "events")
		if err != nil {
			return nil, err
		}
	}
	flat := style == "cursor" || style == "copilot"
	if flat && len(handlers) > 0 {
		if _, ok := obj["version"]; !ok {
			obj["version"] = 1
		}
	}
	for name, value := range hooks {
		group, ok := value.([]any)
		if !ok {
			if _, installing := handlers[name]; installing {
				return nil, errors.New("event is not a list")
			}
			continue
		}
		kept := make([]any, 0, len(group))
		for _, item := range group {
			node, _ := item.(record)
			if isOurHandler(node, helper) {
				continue
			}
			if children, ok := node["hooks"].([]any); ok {
				remaining := make([]any, 0, len(children))
				for _, child := range children {
					h, _ := child.(record)
					if !isOurHandler(h, helper) {
						remaining = append(remaining, child)
					}
				}
				if len(remaining) == 0 && len(children) > 0 {
					continue
				}
				node["hooks"] = remaining
			}
			kept = append(kept, item)
		}
		if len(kept) == 0 && len(group) > 0 {
			delete(hooks, name)
		} else {
			hooks[name] = kept
		}
	}
	for name, handler := range handlers {
		if !isOurHandler(handler, helper) {
			return nil, errors.New("unexpected command in hook template")
		}
		current, _ := hooks[name].([]any)
		command, _ := json.Marshal(handler)
		sensitive := strings.EqualFold(name, "PermissionRequest") ||
			(name == "PreToolUse" || name == "Elicitation") && bytes.Contains(command, []byte("--source claude"))
		if sensitive && blocking(handler) {
			for _, g := range current {
				if config, ok := g.(record); !ok || blocking(config) {
					return nil, fmt.Errorf("%s already has a synchronous handler; choose observe only", name)
				}
			}
		}
		if flat {
			hooks[name] = append(current, handler)
		} else {
			entry := record{"hooks": []any{handler}}
			if name == "PreCompact" || name == "PostCompact" {
				entry["matcher"] = "manual|auto"
			}
			hooks[name] = append(current, entry)
		}
	}
	data, e := json.MarshalIndent(obj, "", "  ")
	return append(data, '\n'), e
}

type desiredFile struct {
	template template
	id       string
	part     artifact
}

func configure(home string, r io.Reader, w io.Writer) error {
	if !filepath.IsAbs(home) || !safeLocation.MatchString(home) {
		return errors.New("remote home path contains unsupported characters")
	}
	root := filepath.Join(home, ".island")
	if err := privateDir(root); err != nil {
		return err
	}
	folder := filepath.Join(root, "remote")
	if err := privateDir(folder); err != nil {
		return err
	}
	lock, err := os.OpenFile(filepath.Join(folder, "state.lock"), os.O_CREATE|os.O_RDWR, 0600)
	if err != nil {
		return err
	}
	defer lock.Close()
	if err = syscall.Flock(int(lock.Fd()), syscall.LOCK_EX|syscall.LOCK_NB); err != nil {
		return err
	}
	helper := filepath.Join(root, "bin", "island-remote")
	statePath := filepath.Join(folder, "state.json")
	state := map[string]owned{}
	base, stored, _, err := readConfig(statePath)
	if err != nil {
		return err
	}
	if stored {
		if err = decode(base, &state); err != nil || state == nil {
			return errors.New("invalid ownership record")
		}
	}
	data, err := io.ReadAll(io.LimitReader(r, 4<<20))
	if err != nil {
		return err
	}
	data = bytes.ReplaceAll(data, []byte("__ISLAND_HELPER__"), []byte(helper))
	data = bytes.ReplaceAll(data, []byte("__ISLAND_ROOT__"), []byte(root))
	var cfg configuration
	if err = decode(data, &cfg); err != nil {
		return err
	}
	if cfg.Selected == nil {
		return errors.New("an explicit selection is required")
	}
	targets := map[string]desiredFile{}
	for _, id := range cfg.Selected {
		t, ok := cfg.Templates[id]
		if !ok || t.Agent == "" {
			return fmt.Errorf("no template for %q", id)
		}
		if len(t.Files) > 0 {
			for _, file := range t.Files {
				if strings.TrimSpace(file.Content) == "" {
					return errors.New("empty plugin")
				}
				targets[file.Path] = desiredFile{t, id, file}
			}
		} else {
			if len(t.Handlers) == 0 {
				return errors.New("empty hook selection")
			}
			targets[t.Path] = desiredFile{t, id, artifact{}}
			if id == "codex" {
				for _, dir := range cfg.CodexHomes {
					if !strings.HasPrefix(dir, home+"/") || !safeLocation.MatchString(dir) || filepath.Clean(dir) != dir {
						return errors.New("Codex directory must be inside the remote home")
					}
					p := filepath.Join(strings.TrimPrefix(dir, home+"/"), "hooks.json")
					targets[p] = desiredFile{t, id, artifact{}}
				}
			}
		}
	}
	names := make([]string, 0)
	for name := range state {
		names = append(names, name)
	}
	for name := range targets {
		if _, exists := state[name]; !exists {
			names = append(names, name)
		}
	}
	sort.Strings(names)
	next := map[string]owned{}
	changes := []writePlan{}
	for _, name := range names {
		path, err := checkedPath(home, name)
		if err != nil {
			return err
		}
		old, exists := state[name]
		want, install := targets[name]
		raw, present, mode, err := readConfig(path)
		if err != nil {
			return err
		}
		original, originalExists := raw, present
		if exists && present {
			if digest(raw) == old.Digest {
				original = old.Original
				originalExists = old.Existing
				mode = old.Mode
			} else {
				switch old.Format {
				case "append":
					if old.Block == "" || bytes.Count(raw, []byte(old.Block)) != 1 {
						return fmt.Errorf("modified block in %s, review before retrying", name)
					}
					original = bytes.Replace(raw, []byte(old.Block), nil, 1)
				case "plugin":
					return fmt.Errorf("modified plugin %s, review before retrying", name)
				default:
					original, err = changeJSON(raw, old.Format, helper, nil)
					if err != nil {
						return err
					}
				}
			}
		}
		after, keep := original, originalExists
		if install {
			t := want.template
			entry := owned{Agent: want.id, Format: t.Format, Original: original, Existing: originalExists, Mode: mode}
			if want.part.Append {
				entry.Format = "append"
				entry.Block = "\n# Island remote begin\n" + strings.TrimRight(want.part.Content, "\n") + "\n# Island remote end\n"
				if bytes.Contains(original, []byte("# Island remote begin")) {
					return errors.New("untracked hook block")
				}
				prefix := original
				if t.Format == "dsh" {
					trimmed := bytes.TrimSpace(original)
					if bytes.Equal(trimmed, []byte("[]")) {
						prefix = nil
					} else if len(trimmed) > 0 {
						// Only an existing block sequence is safe to extend.
						first := ""
						for _, line := range strings.Split(string(trimmed), "\n") {
							line = strings.TrimSpace(line)
							if line == "" || line == "---" || strings.HasPrefix(line, "#") {
								continue
							}
							first = line
							break
						}
						if first != "" && !strings.HasPrefix(first, "- ") && first != "-" {
							return errors.New("expected a DSH patch list")
						}
					}
				}
				after = append(append([]byte(nil), prefix...), []byte(entry.Block)...)
			} else if want.part.Path != "" {
				if originalExists {
					return fmt.Errorf("will not overwrite existing plugin %s", name)
				}
				entry.Format = "plugin"
				after = []byte(want.part.Content)
			} else {
				after, err = changeJSON(original, t.Format, helper, t.Handlers)
				if err != nil {
					return fmt.Errorf("%s: %w", name, err)
				}
			}
			keep = true
			entry.Digest = digest(after)
			next[name] = entry
		}
		if present != keep || !bytes.Equal(raw, after) {
			changes = append(changes, writePlan{path, raw, after, present, keep, mode})
		}
	}
	encoded, err := json.Marshal(next)
	if err != nil || len(encoded) > 8<<20 {
		return errors.New("ownership record too large")
	}
	changes = append(changes, writePlan{statePath, base, encoded, stored, len(next) > 0, 0600})
	if err = applyAll(changes); err != nil {
		return err
	}
	return json.NewEncoder(w).Encode(record{"configured": len(cfg.Selected), "changed": len(changes) - 1, "version": version})
}
