// Local stand-in for the Cloudflare Worker: same /room/<id>?role=mac|phone protocol, and serves ../../web.
// Use for development and offline testing:  go run . -addr :8787
package main

import (
	"flag"
	"log"
	"net/http"
	"regexp"
	"sync"
	"time"

	"github.com/gorilla/websocket"
)

type conn struct {
	ws *websocket.Conn
	mu sync.Mutex
}

func (c *conn) send(v any) {
	c.mu.Lock()
	defer c.mu.Unlock()
	c.ws.WriteJSON(v)
}

type room struct{ peers map[string]*conn }

var (
	mu      sync.Mutex
	rooms   = map[string]*room{}
	roomRe  = regexp.MustCompile(`^/room/([a-z0-9]{6,32})$`)
	upgrade = websocket.Upgrader{CheckOrigin: func(*http.Request) bool { return true }}
	other   = map[string]string{"mac": "phone", "phone": "mac"}
)

type envelope struct {
	T  string `json:"t"`
	Up *bool  `json:"up,omitempty"`
	IV string `json:"iv,omitempty"`
	CT string `json:"ct,omitempty"`
}

func peerMsg(up bool) envelope { return envelope{T: "peer", Up: &up} }

func handleRoom(w http.ResponseWriter, r *http.Request, id string) {
	role := r.URL.Query().Get("role")
	if other[role] == "" {
		http.Error(w, "role=mac|phone required", 426)
		return
	}
	ws, err := upgrade.Upgrade(w, r, nil)
	if err != nil {
		return
	}
	ws.SetReadLimit(65536)
	c := &conn{ws: ws}

	mu.Lock()
	rm := rooms[id]
	if rm == nil {
		rm = &room{peers: map[string]*conn{}}
		rooms[id] = rm
	}
	if old := rm.peers[role]; old != nil {
		old.mu.Lock()
		old.ws.WriteControl(websocket.CloseMessage, websocket.FormatCloseMessage(4000, "replaced"), timeoutNow())
		old.mu.Unlock()
		old.ws.Close()
	}
	rm.peers[role] = c
	peer := rm.peers[other[role]]
	mu.Unlock()

	c.send(peerMsg(peer != nil))
	if peer != nil {
		peer.send(peerMsg(true))
	}
	log.Printf("room %s: %s joined", id, role)

	for {
		var e envelope
		if err := ws.ReadJSON(&e); err != nil {
			break
		}
		if e.T == "ping" { // same keepalive answer as the Cloudflare relay
			c.send(envelope{T: "pong"})
			continue
		}
		if e.T != "msg" {
			continue
		}
		mu.Lock()
		p := rm.peers[other[role]]
		mu.Unlock()
		if p != nil {
			p.send(envelope{T: "msg", IV: e.IV, CT: e.CT})
		}
	}

	mu.Lock()
	if rm.peers[role] == c {
		delete(rm.peers, role)
		if p := rm.peers[other[role]]; p != nil {
			go p.send(peerMsg(false))
		}
		if len(rm.peers) == 0 {
			delete(rooms, id)
		}
	}
	mu.Unlock()
	ws.Close()
	log.Printf("room %s: %s left", id, role)
}

func main() {
	addr := flag.String("addr", ":8787", "listen address")
	web := flag.String("web", "../../web", "static phone client directory")
	flag.Parse()
	files := http.FileServer(http.Dir(*web))
	http.HandleFunc("/", func(w http.ResponseWriter, r *http.Request) {
		if m := roomRe.FindStringSubmatch(r.URL.Path); m != nil {
			handleRoom(w, r, m[1])
			return
		}
		w.Header().Set("Cache-Control", "no-store")
		files.ServeHTTP(w, r)
	})
	log.Printf("AirMic dev signaling + web on %s (serving %s)", *addr, *web)
	log.Fatal(http.ListenAndServe(*addr, nil))
}

func timeoutNow() time.Time { return time.Now().Add(time.Second) }
