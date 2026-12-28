package main

import (
	"context"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
	"time"

	"github.com/coder/websocket"
	"github.com/coder/websocket/wsjson"
)

func TestRelay(t *testing.T) {
	b := newBroker()
	srv := httptest.NewServer(http.HandlerFunc(b.serve))
	defer srv.Close()
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	open := func(v hello) *websocket.Conn {
		c, _, err := websocket.Dial(ctx, strings.Replace(srv.URL, "http", "ws", 1), nil)
		if err != nil {
			t.Fatal(err)
		}
		t.Cleanup(func() { c.CloseNow() })
		if err = wsjson.Write(ctx, c, v); err != nil {
			t.Fatal(err)
		}
		return c
	}
	readJSON := func(c *websocket.Conn) map[string]any {
		var m map[string]any
		if err := wsjson.Read(ctx, c, &m); err != nil {
			t.Fatal(err)
		}
		return m
	}
	secret := digest("host")
	code := digest("first")
	pin := digest("self signed")
	host := open(hello{Op: "host", Secret: secret, Pin: pin, Code: code})
	if readJSON(host)["ok"] != true {
		t.Fatal("registration")
	}
	lookup := func(code string) map[string]any { return readJSON(open(hello{Op: "resolve", Code: code})) }
	rec := lookup(code)
	if rec["pin"] != pin || rec["id"] != digest(secret) {
		t.Fatal("lookup")
	}
	if err := wsjson.Write(ctx, host, hello{Op: "update", Code: digest("second")}); err != nil {
		t.Fatal(err)
	}
	if readJSON(host)["ok"] != true || lookup(code)["error"] != "unknown" {
		t.Fatal("stale registration")
	}
	viewer := open(hello{Op: "open", ID: digest(secret), Media: digest("stream")})
	offer := readJSON(host)
	if offer["media"] != digest("stream") {
		t.Fatal("offer")
	}
	ticket := offer["ticket"].(string)
	peer := open(hello{Op: "accept", Secret: secret, Ticket: ticket})
	if readJSON(peer)["ok"] != true || readJSON(viewer)["ok"] != true {
		t.Fatal("pair")
	}
	for _, pair := range [][2]*websocket.Conn{{viewer, peer}, {peer, viewer}} {
		if err := pair[0].Write(ctx, websocket.MessageBinary, []byte("test")); err != nil {
			t.Fatal(err)
		}
		k, p, err := pair[1].Read(ctx)
		if err != nil || k != websocket.MessageBinary || string(p) != "test" {
			t.Fatal("frame", err)
		}
	}
	viewer.CloseNow()
	if _, _, err := peer.Read(ctx); err == nil || ctx.Err() != nil {
		t.Fatal("close not propagated")
	}
}
