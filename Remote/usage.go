package main

import (
	"bytes"
	"encoding/json"
	"io"
	"os"
	"path/filepath"
	"strings"
)

// Reuse rate limit data already present in the event or its JSONL log. Never
// forward file paths as content, API keys, or the records surrounding a limit.
func limitSnapshot(source string, data []byte) []byte {
	if source != "claude" && source != "codex" {
		return nil
	}
	var object record
	if json.Unmarshal(data, &object) != nil {
		return nil
	}
	if payload, ok := object["payload"].(record); ok {
		object = payload
	}
	limits, ok := object["rate_limits"].(record)
	if !ok {
		return nil
	}
	result := record{}
	names := []string{"five_hour", "seven_day"}
	if source == "codex" {
		names = []string{"primary", "secondary"}
	}
	for _, label := range names {
		if snapshot, ok := limits[label].(record); ok {
			filtered := record{}
			for _, key := range []string{"used_percent", "used_percentage", "resets_at", "window_minutes", "utilization"} {
				if v, ok := snapshot[key].(float64); ok {
					filtered[key] = v
				}
			}
			if len(filtered) > 0 {
				result[label] = filtered
			}
		}
	}
	if len(result) == 0 {
		return nil
	}
	out, _ := json.Marshal(result)
	return out
}

func eventLimits(req wire) []byte {
	if req.Source != "codex" && req.Source != "claude" {
		return nil
	}
	if data := limitSnapshot(req.Source, req.Body); len(data) > 0 {
		return data
	}
	var fields record
	if json.Unmarshal(req.Body, &fields) != nil {
		return nil
	}
	filename, ok := fields["transcript_path"].(string)
	if !ok || !strings.HasSuffix(filename, ".jsonl") || filepath.Clean(filename) != filename {
		return nil
	}
	home, err := os.UserHomeDir()
	if err != nil {
		return nil
	}
	dir := filepath.Join(home, ".codex", "sessions")
	if req.Source == "claude" {
		dir = filepath.Join(home, ".claude", "projects")
	}
	if !strings.HasPrefix(filename, dir+"/") {
		return nil
	}
	path, err := filepath.EvalSymlinks(filename)
	if err != nil || path != filename {
		return nil
	}
	info, err := os.Lstat(filename)
	if err != nil || !info.Mode().IsRegular() {
		return nil
	}
	file, err := os.Open(filename)
	if err != nil {
		return nil
	}
	defer file.Close()
	if info.Size() > 512*1024 {
		if _, err = file.Seek(-512*1024, io.SeekEnd); err != nil {
			return nil
		}
	}
	raw, err := io.ReadAll(io.LimitReader(file, 512*1024))
	if err != nil {
		return nil
	}
	lines := bytes.Split(raw, []byte{'\n'})
	for i := len(lines) - 1; i >= 0; i-- {
		if !bytes.Contains(lines[i], []byte("\"rate_limits\"")) {
			continue
		}
		if data := limitSnapshot(req.Source, lines[i]); len(data) > 0 {
			return data
		}
	}
	return nil
}
