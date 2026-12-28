// The rendezvous service never dials a destination. Both endpoints must
// establish outbound sockets. Only a registered host can accept an offer.
package main

import (
	"context"
	"crypto/rand"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"log"
	"net"
	"net/http"
	"strings"
	"sync"
	"time"

	"github.com/coder/websocket"
	"golang.org/x/time/rate"
)

type hello struct {
	Op     string
	Secret string
	ID     string
	Pin    string
	Code   string
	Ticket string
	Media  string
}
type host struct {
	ws            *websocket.Conn
	id, pin, code string
	until         time.Time
	active        int
}
type link struct {
	owner *host
	ready chan *websocket.Conn
	done  chan struct{}
}
type limit struct {
	l    *rate.Limiter
	used time.Time
}
type broker struct {
	sync.Mutex
	hosts   map[string]*host
	codes   map[string]*host
	pending map[string]*link
	limits  map[string]*limit
	slots   chan struct{}
	lookups *rate.Limiter
}

func newBroker() *broker {
	return &broker{hosts: map[string]*host{}, codes: map[string]*host{}, pending: map[string]*link{}, limits: map[string]*limit{}, slots: make(chan struct{}, 1024), lookups: rate.NewLimiter(15, 35)}
}
func digest(s string) string { return fmt.Sprintf("%x", sha256.Sum256([]byte(s))) }
func valid(s string) bool {
	if len(s) != 64 {
		return false
	}
	_, e := hex.DecodeString(s)
	return e == nil
}
func (b *broker) allow(key string, n int) bool {
	b.Lock()
	defer b.Unlock()
	now := time.Now()
	v := b.limits[key]
	if v == nil {
		if len(b.limits) >= 10000 {
			for k, l := range b.limits {
				if now.Sub(l.used) > 5*time.Minute {
					delete(b.limits, k)
				}
			}
			if len(b.limits) >= 10000 {
				return false
			}
		}
		v = &limit{l: rate.NewLimiter(rate.Limit(float64(n)/60), n)}
		b.limits[key] = v
	}
	v.used = now
	return v.l.Allow()
}
func reply(c *websocket.Conn, v any) error {
	p, _ := json.Marshal(v)
	return send(c, websocket.MessageText, p)
}
func send(c *websocket.Conn, k websocket.MessageType, p []byte) error {
	ctx, cancel := context.WithTimeout(context.Background(), 8*time.Second)
	defer cancel()
	return c.Write(ctx, k, p)
}
func read(c *websocket.Conn, d time.Duration) (v hello, ok bool) {
	ctx, cancel := context.WithTimeout(context.Background(), d)
	defer cancel()
	t, p, err := c.Read(ctx)
	ok = err == nil && t == websocket.MessageText && json.Unmarshal(p, &v) == nil
	return v, ok
}
func (b *broker) publish(h *host, code string) bool {
	b.Lock()
	defer b.Unlock()
	if b.hosts[h.id] != h {
		return false
	}
	if b.codes[h.code] == h {
		delete(b.codes, h.code)
	}
	h.code = ""
	if code == "" {
		return true
	}
	if !valid(code) || b.codes[code] != nil {
		return false
	}
	h.code = code
	h.until = time.Now().Add(11 * time.Minute)
	b.codes[code] = h
	return true
}
func (b *broker) register(c *websocket.Conn, v hello) {
	if !valid(v.Secret) || !valid(v.Pin) {
		return
	}
	h := &host{ws: c, id: digest(v.Secret), pin: v.Pin}
	b.Lock()
	old := b.hosts[h.id]
	if old != nil && b.codes[old.code] == old {
		delete(b.codes, old.code)
	}
	b.hosts[h.id] = h
	b.Unlock()
	if old != nil {
		old.ws.CloseNow()
	}
	defer func() {
		b.Lock()
		defer b.Unlock()
		if b.hosts[h.id] == h {
			delete(b.hosts, h.id)
		}
		if b.codes[h.code] == h {
			delete(b.codes, h.code)
		}
	}()
	for {
		ok := b.publish(h, v.Code)
		if reply(c, map[string]any{"op": "status", "ok": ok}) != nil {
			return
		}
		next, ok := read(c, 70*time.Second)
		if !ok || next.Op != "update" {
			return
		}
		v = next
	}
}
func (b *broker) open(c *websocket.Conn, v hello) {
	if !valid(v.ID) || (v.Media != "" && !valid(v.Media)) {
		return
	}
	var buf [32]byte
	rand.Read(buf[:])
	ticket := hex.EncodeToString(buf[:])
	b.Lock()
	h := b.hosts[v.ID]
	if h == nil || h.active >= 8 {
		b.Unlock()
		reply(c, map[string]string{"error": "offline"})
		return
	}
	h.active++
	l := &link{owner: h, ready: make(chan *websocket.Conn, 1), done: make(chan struct{})}
	b.pending[ticket] = l
	b.Unlock()
	defer func() {
		b.Lock()
		delete(b.pending, ticket)
		h.active--
		b.Unlock()
		close(l.done)
	}()
	if reply(h.ws, map[string]string{"op": "offer", "ticket": ticket, "media": v.Media}) != nil {
		return
	}
	select {
	case <-time.After(12 * time.Second):
		return
	case hostSocket := <-l.ready:
		if reply(c, map[string]bool{"ok": true}) != nil {
			return
		}
		bridge(c, hostSocket, v.Media != "")
	}
}
func bridge(a, b *websocket.Conn, media bool) {
	size := int64(128 * 1024)
	if media {
		size = 4096
	}
	a.SetReadLimit(size)
	b.SetReadLimit(size)
	ctx, cancel := context.WithTimeout(context.Background(), 12*time.Hour)
	defer cancel()
	pump := func(dst, src *websocket.Conn) {
		defer cancel()
		budget := rate.NewLimiter(5<<20, 2<<20)
		for {
			t, p, err := src.Read(ctx)
			if err != nil || t != websocket.MessageBinary || len(p) == 0 || budget.WaitN(ctx, len(p)) != nil || send(dst, t, p) != nil {
				return
			}
		}
	}
	go pump(a, b)
	pump(b, a)
}
func (b *broker) serve(w http.ResponseWriter, r *http.Request) {
	if r.URL.RawQuery != "" || r.Header.Get("Origin") != "" {
		http.Error(w, "forbidden", 403)
		return
	}
	ip, _, _ := net.SplitHostPort(r.RemoteAddr)
	if v := strings.Split(r.Header.Get("X-Forwarded-For"), ","); len(v) > 0 {
		if parsed := net.ParseIP(strings.TrimSpace(v[len(v)-1])); parsed != nil {
			ip = parsed.String()
		}
	}
	if !b.allow("all:"+ip, 160) {
		http.Error(w, "busy", 429)
		return
	}
	select {
	case b.slots <- struct{}{}:
		defer func() { <-b.slots }()
	default:
		http.Error(w, "busy", 503)
		return
	}
	c, err := websocket.Accept(w, r, nil)
	if err != nil {
		return
	}
	defer c.CloseNow()
	c.SetReadLimit(1024)
	v, ok := read(c, 7*time.Second)
	if !ok {
		return
	}
	switch v.Op {
	case "host":
		b.register(c, v)
	case "resolve":
		if !valid(v.Code) || !b.allow("lookup:"+ip, 10) || !b.lookups.Allow() {
			reply(c, map[string]string{"error": "slow"})
			return
		}
		b.Lock()
		h := b.codes[v.Code]
		if h != nil && time.Now().After(h.until) {
			delete(b.codes, v.Code)
			h = nil
		}
		b.Unlock()
		if h == nil {
			reply(c, map[string]string{"error": "unknown"})
			return
		}
		reply(c, map[string]string{"id": h.id, "pin": h.pin})
	case "open":
		b.open(c, v)
	case "accept":
		b.Lock()
		l := b.pending[v.Ticket]
		if l != nil && valid(v.Secret) && l.owner.id == digest(v.Secret) && b.hosts[l.owner.id] == l.owner {
			delete(b.pending, v.Ticket)
		} else {
			l = nil
		}
		b.Unlock()
		if l != nil {
			if reply(c, map[string]bool{"ok": true}) != nil {
				return
			}
			l.ready <- c
			<-l.done
		}
	}
}
func main() {
	b := newBroker()
	mux := http.NewServeMux()
	mux.HandleFunc("GET /v1", b.serve)
	mux.HandleFunc("GET /healthz", func(w http.ResponseWriter, r *http.Request) { fmt.Fprintln(w, "ok") })
	mux.HandleFunc("GET /{$}", func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "text/plain; charset=utf-8")
		fmt.Fprintln(w, "Hermes Screens · Remote support\n\nUse the Hermes Screens app to enter a pairing code. Only share a code with someone you trust. Never share a password or payment details.")
	})
	log.Fatal((&http.Server{Addr: ":8080", Handler: mux, MaxHeaderBytes: 8192, ReadHeaderTimeout: 5 * time.Second, IdleTimeout: 30 * time.Second}).ListenAndServe())
}
