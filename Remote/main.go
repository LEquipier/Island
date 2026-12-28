// Command island-remote connects remote CLI hook processes to a Mac over the
// user's SSH stdio channel. It does not open a public listener or run a daemon.
package main

import (
	"bufio"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"os"
	"os/signal"
	"path/filepath"
	"regexp"
	"strings"
	"sync"
	"sync/atomic"
	"syscall"
	"time"
)

const version = "1.0.0"
const limit = 2 << 20
const commandVersion = "island.remote/1"

var peerName = regexp.MustCompile("^[a-zA-Z0-9-]{1,48}$")

type wire struct {
	Kind     string
	ID       string
	Source   string
	Event    string
	Observe  bool
	Body     json.RawMessage
	TTY      string
	Pane     string
	Terminal string
	Pid      int
	Result   string
}

func scan(r io.Reader) *bufio.Scanner {
	lines := bufio.NewScanner(r)
	lines.Buffer(make([]byte, 4096), limit+65536)
	return lines
}

func main() {
	if err := run(); err != nil {
		fmt.Fprintln(os.Stderr, "island-remote:", err)
		os.Exit(1)
	}
}

func run() error {
	args := os.Args[1:]
	if len(args) == 0 {
		return errors.New("usage: island-remote version | serve <peer> | configure | --source <id> [--event <event>]")
	}
	home, err := os.UserHomeDir()
	if err != nil {
		return err
	}
	root := filepath.Join(home, ".island")
	switch args[0] {
	case "version":
		fmt.Println(commandVersion, version)
		return nil
	case "serve":
		if len(args) < 2 || len(args) > 3 || (len(args) == 3 && args[2] != "--usage") || !peerName.MatchString(args[1]) {
			return errors.New("invalid peer")
		}
		return serve(root, args[1], os.Stdin, os.Stdout, len(args) == 3)
	case "configure":
		return configure(home, os.Stdin, os.Stdout)
	case "--source":
		event := wire{Kind: "event", Pid: os.Getppid(), TTY: os.Getenv("SSH_TTY"), Pane: os.Getenv("TMUX_PANE"), Terminal: os.Getenv("ISLAND_TERMINAL_ID")}
		for i := 0; i < len(args); i++ {
			switch args[i] {
			case "--event", "--source":
				if i+1 >= len(args) {
					return nil
				}
				if args[i] == "--event" {
					event.Event = args[i+1]
				} else {
					event.Source = args[i+1]
				}
				i++
			case "--observe-only":
				event.Observe = true
			}
		}
		if event.Source == "" {
			return nil
		}
		input, e := io.ReadAll(io.LimitReader(os.Stdin, limit+1))
		if e != nil || len(input) > limit || !json.Valid(input) {
			return nil
		}
		event.Body = json.RawMessage(input)
		if res := forward(root, event); res != "" && len(res) <= limit && json.Valid([]byte(res)) {
			fmt.Println(res)
		}
		return nil
	default:
		return errors.New("unsupported command")
	}
}

func forward(root string, event wire) string {
	list, _ := filepath.Glob(filepath.Join(root, "run", "island-r-*.sock"))
	if len(list) == 0 {
		return ""
	}
	if len(list) > 16 {
		list = list[:16]
	}
	raw, err := json.Marshal(event)
	if err != nil || len(raw) > limit+4096 {
		return ""
	}
	results := make(chan string, len(list))
	var sockets []net.Conn
	for _, path := range list {
		info, err := os.Lstat(path)
		if err != nil || info.Mode()&os.ModeSocket == 0 || info.Mode().Perm()&0077 != 0 {
			continue
		}
		c, err := net.DialTimeout("unix", path, 150*time.Millisecond)
		if err != nil {
			continue
		}
		sockets = append(sockets, c)
		go func(c net.Conn) {
			reply := ""
			defer func() { results <- reply }()
			c.SetDeadline(time.Now().Add(2300 * time.Millisecond))
			if _, err := c.Write(append(append([]byte(nil), raw...), '\n')); err != nil {
				return
			}
			lines := scan(c)
			if !lines.Scan() {
				return
			}
			if string(lines.Bytes()) == "pending" {
				if event.Observe {
					return
				}
				c.SetDeadline(time.Now().Add(7000 * time.Second))
				if !lines.Scan() {
					return
				}
			}
			reply = lines.Text()
		}(c)
	}
	defer func() {
		for _, s := range sockets {
			s.Close()
		}
	}()
	fallback := ""
	for range sockets {
		result := <-results
		if result != "" {
			fallback = result
		}
		if result != "" && result != "{}" && result != "null" {
			return result
		}
	}
	return fallback
}

type relay struct {
	usage      bool
	out        io.Writer
	serial     atomic.Uint64
	output, mu sync.Mutex
	awaiting   map[string]chan wire
	stop       chan struct{}
}

func (s *relay) send(msg wire) error {
	s.output.Lock()
	defer s.output.Unlock()
	return json.NewEncoder(s.out).Encode(msg)
}
func (s *relay) accept(conn net.Conn) {
	defer conn.Close()
	conn.SetDeadline(time.Now().Add(3 * time.Second))
	lines := scan(conn)
	if !lines.Scan() {
		return
	}
	var req wire
	if json.Unmarshal(lines.Bytes(), &req) != nil || req.Kind != "event" || len(req.Body) > limit || !json.Valid(req.Body) {
		return
	}
	req.ID = fmt.Sprint(s.serial.Add(1))
	ch := make(chan wire, 3)
	s.mu.Lock()
	s.awaiting[req.ID] = ch
	s.mu.Unlock()
	defer func() { s.mu.Lock(); delete(s.awaiting, req.ID); s.mu.Unlock() }()
	if s.usage && (req.Event == "Stop" || req.Event == "SessionStart" || req.Event == "PostCompact" || req.Event == "UserPromptSubmit") {
		if snapshot := eventLimits(req); len(snapshot) > 0 {
			s.send(wire{Kind: "usage", ID: req.ID, Body: snapshot, Source: req.Source})
		}
	}
	if s.send(req) != nil {
		return
	}
	conn.SetReadDeadline(time.Now().Add(7050 * time.Second))
	gone := make(chan struct{})
	go func() { var b [1]byte; conn.Read(b[:]); close(gone) }()
	timer := time.NewTimer(2100 * time.Millisecond)
	defer timer.Stop()
	for {
		select {
		case <-s.stop:
			return
		case <-gone:
			s.send(wire{Kind: "cancel", ID: req.ID})
			return
		case <-timer.C:
			s.send(wire{Kind: "cancel", ID: req.ID})
			return
		case result := <-ch:
			conn.SetWriteDeadline(time.Now().Add(3 * time.Second))
			if result.Kind == "pending" && !req.Observe {
				if _, e := fmt.Fprintln(conn, "pending"); e != nil {
					return
				}
				timer.Reset(7000 * time.Second)
				continue
			}
			if result.Kind == "reply" && !strings.ContainsAny(result.Result, "\r\n") {
				fmt.Fprintln(conn, result.Result)
			}
			return
		}
	}
}

func serve(root, peer string, in io.Reader, out io.Writer, usage bool) error {
	dir := filepath.Join(root, "run")
	if err := privateDir(root); err != nil {
		return err
	}
	if err := privateDir(dir); err != nil {
		return err
	}
	path := filepath.Join(dir, "island-r-"+peer+".sock")
	if len(path) > 102 {
		return errors.New("socket path too long")
	}
	lock, err := os.OpenFile(path+".lock", os.O_CREATE|os.O_RDWR, 0600)
	if err != nil {
		return err
	}
	defer lock.Close()
	if syscall.Flock(int(lock.Fd()), syscall.LOCK_EX|syscall.LOCK_NB) != nil {
		return errors.New("this Mac is already connected")
	}
	if fi, e := os.Lstat(path); e == nil {
		if fi.Mode()&os.ModeSocket == 0 {
			return errors.New("reserved socket path already in use")
		}
		if e = os.Remove(path); e != nil {
			return e
		}
	}
	l, err := net.ListenUnix("unix", &net.UnixAddr{Name: path, Net: "unix"})
	if err != nil {
		return err
	}
	defer l.Close()
	if err = os.Chmod(path, 0600); err != nil {
		return err
	}
	s := &relay{out: out, usage: usage, awaiting: make(map[string]chan wire), stop: make(chan struct{})}
	defer close(s.stop)
	signals := make(chan os.Signal, 1)
	signal.Notify(signals, syscall.SIGHUP, syscall.SIGINT, syscall.SIGTERM)
	defer signal.Stop(signals)
	if err = s.send(wire{Kind: "ready", Result: version}); err != nil {
		return err
	}
	done := make(chan error, 2)
	go func() {
		lines := scan(in)
		for lines.Scan() {
			var ev wire
			if json.Unmarshal(lines.Bytes(), &ev) != nil {
				continue
			}
			s.mu.Lock()
			ch := s.awaiting[ev.ID]
			s.mu.Unlock()
			if ch != nil {
				select {
				case ch <- ev:
				default:
				}
			}
		}
		done <- lines.Err()
	}()
	go func() {
		slots := make(chan struct{}, 128)
		for {
			c, err := l.Accept()
			if err != nil {
				done <- err
				return
			}
			select {
			case slots <- struct{}{}:
				go func() { defer func() { <-slots }(); s.accept(c) }()
			default:
				c.Close()
			}
		}
	}()
	select {
	case <-signals:
		return nil
	case err := <-done:
		return err
	}
}
