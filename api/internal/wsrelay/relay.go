// Package wsrelay bridges a browser WebSocket to one game server over UDP.
//
// The wasm engine cannot send UDP. Its net layer is patched to open a
// WebSocket per destination; this relay is the other end: one binary frame
// is one UDP datagram, in both directions. Each connection gets its own
// ephemeral UDP socket, so ReHLDS sees a normal LAN client.
//
// Protocol details that matter:
//   - Emscripten sends a 10-byte hello on a bound datagram socket
//     (0xffffffff "port" + u16). It is not game traffic and is dropped.
//   - Frames from browsers are masked; frames to browsers are not.
//   - Ping/pong is answered locally, close is honored.
//
// The relay is an allowlist: the path segment selects one of the configured
// servers by name, never an arbitrary upstream.
package wsrelay

import (
	"bufio"
	"crypto/sha1"
	"encoding/base64"
	"encoding/binary"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"strings"
	"sync"
	"time"

	"openstrike/server-api/internal/config"
)

// Limits keep one browser from turning into a bandwidth amplifier or a
// connection farm.
const (
	maxFrame    = 64 * 1024
	maxPeers    = 64
	perIPLimit  = 8
	udpQueue    = 256
	writeWait   = 5 * time.Second
	pingEvery   = 25 * time.Second
	readTimeout = 90 * time.Second
)

const wsGUID = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"

// ErrUnknownServer is returned when the path names a server that is not in
// the configured list.
var ErrUnknownServer = errors.New("wsrelay: unknown server")

// Relay is the handler. One instance per process.
type Relay struct {
	byName map[string]string // league code (upper) -> host:port
	mu     sync.Mutex
	peers  int
	perIP  map[string]int
}

// New builds a relay over the configured servers. The key is the league
// name when present, else the addr itself.
func New(servers []config.ServerSpec) *Relay {
	r := &Relay{byName: make(map[string]string, len(servers)), perIP: make(map[string]int)}
	for _, s := range servers {
		key := strings.ToUpper(s.Name)
		if key == "" {
			key = s.Addr
		}
		r.byName[key] = s.Addr
	}
	return r
}

// Handler serves GET /ws/game/{id}.
func (r *Relay) Handler() http.Handler {
	return http.HandlerFunc(r.serve)
}

func (r *Relay) serve(w http.ResponseWriter, req *http.Request) {
	id := strings.ToUpper(strings.TrimSpace(req.PathValue("id")))
	upstream, ok := r.byName[id]
	if !ok {
		http.Error(w, "unknown server", http.StatusNotFound)
		return
	}
	if !isUpgrade(req) {
		http.Error(w, "websocket upgrade required", http.StatusUpgradeRequired)
		return
	}
	if !originOK(req) {
		http.Error(w, "cross-origin websocket refused", http.StatusForbidden)
		return
	}
	ip := clientIP(req)
	if !r.admit(ip) {
		http.Error(w, "relay full", http.StatusServiceUnavailable)
		return
	}
	defer r.release(ip)

	conn, rw, err := http.NewResponseController(w).Hijack()
	if err != nil {
		http.Error(w, "hijack unsupported", http.StatusInternalServerError)
		return
	}
	defer conn.Close()

	if err := handshake(rw, req); err != nil {
		return
	}
	udp, err := net.ListenPacket("udp", "")
	if err != nil {
		return
	}
	defer udp.Close()

	ws := &wsConn{conn: conn, r: rw.Reader}
	addr, err := net.ResolveUDPAddr("udp", upstream)
	if err != nil {
		return
	}
	bridge(ws, udp, addr)
}

func (r *Relay) admit(ip string) bool {
	r.mu.Lock()
	defer r.mu.Unlock()
	if r.peers >= maxPeers || r.perIP[ip] >= perIPLimit {
		return false
	}
	r.peers++
	r.perIP[ip]++
	return true
}

func (r *Relay) release(ip string) {
	r.mu.Lock()
	defer r.mu.Unlock()
	r.peers--
	r.perIP[ip]--
	if r.perIP[ip] <= 0 {
		delete(r.perIP, ip)
	}
}

// Peers is the number of live relay sessions right now: browser clients
// currently bridged to a game server. It is the "playing now" count.
func (r *Relay) Peers() int {
	r.mu.Lock()
	defer r.mu.Unlock()
	return r.peers
}

func isUpgrade(req *http.Request) bool {
	return headerHas(req.Header, "Connection", "upgrade") &&
		headerHas(req.Header, "Upgrade", "websocket")
}

func headerHas(h http.Header, name, want string) bool {
	for _, v := range h.Values(name) {
		for _, part := range strings.Split(v, ",") {
			if strings.EqualFold(strings.TrimSpace(part), want) {
				return true
			}
		}
	}
	return false
}

// originOK: a browser sends Origin; a same-host origin is required so a
// random page cannot open game sockets through a visitor's browser.
func originOK(req *http.Request) bool {
	origin := req.Header.Get("Origin")
	if origin == "" {
		return true // non-browser client; the allowlist is what protects us
	}
	u, err := urlParse(origin)
	if err != nil {
		return false
	}
	return strings.EqualFold(u, req.Host)
}

func clientIP(req *http.Request) string {
	if host, _, err := net.SplitHostPort(req.RemoteAddr); err == nil {
		return host
	}
	return req.RemoteAddr
}

func handshake(rw *bufio.ReadWriter, req *http.Request) error {
	key := req.Header.Get("Sec-WebSocket-Key")
	if key == "" {
		return errors.New("wsrelay: missing key")
	}
	sum := sha1.Sum([]byte(key + wsGUID))
	accept := base64.StdEncoding.EncodeToString(sum[:])
	resp := "HTTP/1.1 101 Switching Protocols\r\n" +
		"Upgrade: websocket\r\n" +
		"Connection: Upgrade\r\n" +
		"Sec-WebSocket-Accept: " + accept + "\r\n"
	// The wasm engine requests the "binary" subprotocol and rejects a
	// handshake that does not echo it back.
	if proto := pickProtocol(req.Header.Values("Sec-WebSocket-Protocol")); proto != "" {
		resp += "Sec-WebSocket-Protocol: " + proto + "\r\n"
	}
	resp += "\r\n"
	if _, err := rw.WriteString(resp); err != nil {
		return err
	}
	return rw.Flush()
}

func pickProtocol(values []string) string {
	for _, v := range values {
		for _, part := range strings.Split(v, ",") {
			p := strings.TrimSpace(part)
			if strings.EqualFold(p, "binary") {
				return "binary"
			}
			if p != "" {
				return p
			}
		}
	}
	return ""
}

// wsConn wraps the hijacked TCP connection in the tiny frame subset the
// relay needs.
type wsConn struct {
	conn net.Conn
	r    *bufio.Reader
	wmu  sync.Mutex
}

func (c *wsConn) ReadMessage() (opcode byte, payload []byte, err error) {
	var whole []byte
	var first byte
	for {
		op, fin, data, err := c.readFrame()
		if err != nil {
			return 0, nil, err
		}
		if op >= 0x8 { // control frames are handled by the caller
			return op, data, nil
		}
		if first == 0 {
			first = op
		}
		whole = append(whole, data...)
		if fin {
			return first, whole, nil
		}
		if len(whole) > maxFrame {
			return 0, nil, errors.New("wsrelay: fragmented message too large")
		}
	}
}

func (c *wsConn) readFrame() (opcode byte, fin bool, payload []byte, err error) {
	var h [2]byte
	if _, err = io.ReadFull(c.r, h[:]); err != nil {
		return 0, false, nil, err
	}
	fin = h[0]&0x80 != 0
	opcode = h[0] & 0x0f
	masked := h[1]&0x80 != 0
	length := int(h[1] & 0x7f)
	switch length {
	case 126:
		var ext [2]byte
		if _, err = io.ReadFull(c.r, ext[:]); err != nil {
			return 0, false, nil, err
		}
		length = int(binary.BigEndian.Uint16(ext[:]))
	case 127:
		var ext [8]byte
		if _, err = io.ReadFull(c.r, ext[:]); err != nil {
			return 0, false, nil, err
		}
		n := binary.BigEndian.Uint64(ext[:])
		if n > maxFrame {
			return 0, false, nil, errors.New("wsrelay: frame too large")
		}
		length = int(n)
	}
	if length > maxFrame {
		return 0, false, nil, errors.New("wsrelay: frame too large")
	}
	var mask [4]byte
	if masked {
		if _, err = io.ReadFull(c.r, mask[:]); err != nil {
			return 0, false, nil, err
		}
	}
	payload = make([]byte, length)
	if _, err = io.ReadFull(c.r, payload); err != nil {
		return 0, false, nil, err
	}
	if masked {
		for i := range payload {
			payload[i] ^= mask[i%4]
		}
	}
	return opcode, fin, payload, nil
}

func (c *wsConn) WriteBinary(p []byte) error {
	return c.writeFrame(0x2, p)
}

func (c *wsConn) WritePong(p []byte) error {
	return c.writeFrame(0xA, p)
}

func (c *wsConn) WriteClose(code uint16, reason string) error {
	body := make([]byte, 2+len(reason))
	binary.BigEndian.PutUint16(body, code)
	copy(body[2:], reason)
	return c.writeFrame(0x8, body)
}

func (c *wsConn) writeFrame(opcode byte, payload []byte) error {
	if len(payload) > maxFrame {
		return errors.New("wsrelay: frame too large")
	}
	header := make([]byte, 0, 10)
	header = append(header, 0x80|opcode)
	switch {
	case len(payload) < 126:
		header = append(header, byte(len(payload)))
	case len(payload) <= 0xffff:
		header = append(header, 126, byte(len(payload)>>8), byte(len(payload)))
	default:
		header = append(header, 127)
		var ext [8]byte
		binary.BigEndian.PutUint64(ext[:], uint64(len(payload)))
		header = append(header, ext[:]...)
	}
	c.wmu.Lock()
	defer c.wmu.Unlock()
	if err := c.conn.SetWriteDeadline(time.Now().Add(writeWait)); err != nil {
		return err
	}
	if _, err := c.conn.Write(append(header, payload...)); err != nil {
		return err
	}
	return nil
}

// bridge pumps datagrams both ways until either side closes.
func bridge(ws *wsConn, udp net.PacketConn, upstream net.Addr) {
	done := make(chan struct{})
	var once sync.Once
	stop := func() { once.Do(func() { close(done) }) }
	go func() { // udp -> ws
		buf := make([]byte, maxFrame)
		for {
			n, from, err := udp.ReadFrom(buf)
			if err != nil {
				stop()
				return
			}
			if !sameAddr(from, upstream) {
				continue
			}
			if err := ws.WriteBinary(buf[:n]); err != nil {
				stop()
				return
			}
		}
	}()

	go func() { // keepalive
		t := time.NewTicker(pingEvery)
		defer t.Stop()
		for {
			select {
			case <-done:
				return
			case <-t.C:
				if err := ws.WritePong(nil); err != nil {
					stop()
					return
				}
			}
		}
	}()

	for {
		_ = ws.conn.SetReadDeadline(time.Now().Add(readTimeout))
		op, payload, err := ws.ReadMessage()
		if err != nil {
			stop()
			return
		}
		switch op {
		case 0x2: // binary: one datagram
			if isPortHello(payload) {
				continue
			}
			if _, err := udp.WriteTo(payload, upstream); err != nil {
				stop()
				return
			}
		case 0x8: // close
			_ = ws.WriteClose(1000, "")
			stop()
			return
		case 0x9: // ping
			_ = ws.WritePong(payload)
		}
	}
}

func sameAddr(a, b net.Addr) bool {
	ua, ok := a.(*net.UDPAddr)
	if !ok {
		return false
	}
	ub, ok := b.(*net.UDPAddr)
	if !ok {
		return false
	}
	return ua.Port == ub.Port && ua.IP.Equal(ub.IP)
}

// isPortHello matches Emscripten's 10-byte local-port announcement.
func isPortHello(p []byte) bool {
	return len(p) == 10 &&
		p[0] == 0xff && p[1] == 0xff && p[2] == 0xff && p[3] == 0xff &&
		string(p[4:8]) == "port"
}

// urlParse extracts the host (with port) of an Origin header without
// pulling in net/url for one field.
func urlParse(origin string) (string, error) {
	rest := origin
	if i := strings.Index(rest, "://"); i >= 0 {
		rest = rest[i+3:]
	}
	if i := strings.IndexByte(rest, '/'); i >= 0 {
		rest = rest[:i]
	}
	if rest == "" {
		return "", fmt.Errorf("wsrelay: bad origin %q", origin)
	}
	return rest, nil
}
