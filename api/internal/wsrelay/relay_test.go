package wsrelay

import (
	"bufio"
	"bytes"
	"crypto/rand"
	"encoding/base64"
	"encoding/binary"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/http/httptest"
	"testing"
	"time"

	"openstrike/server-api/internal/config"
)

func echoUDP(t *testing.T) string {
	t.Helper()
	pc, err := net.ListenPacket("udp", "127.0.0.1:0")
	if err != nil {
		t.Fatalf("ListenPacket: %v", err)
	}
	t.Cleanup(func() { _ = pc.Close() })
	go func() {
		buf := make([]byte, 2048)
		for {
			n, from, err := pc.ReadFrom(buf)
			if err != nil {
				return
			}
			_, _ = pc.WriteTo(buf[:n], from)
		}
	}()
	return pc.LocalAddr().String()
}

func dialWS(t *testing.T, rawURL, path string) (net.Conn, *bufio.Reader) {
	t.Helper()
	u := rawURL[len("http://"):]
	conn, err := net.Dial("tcp", u)
	if err != nil {
		t.Fatalf("dial: %v", err)
	}
	t.Cleanup(func() { _ = conn.Close() })
	_ = conn.SetReadDeadline(time.Now().Add(5 * time.Second))
	keyBytes := make([]byte, 16)
	_, _ = rand.Read(keyBytes)
	key := base64.StdEncoding.EncodeToString(keyBytes)
	req := fmt.Sprintf("GET %s HTTP/1.1\r\nHost: %s\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Key: %s\r\nSec-WebSocket-Version: 13\r\n\r\n", path, u, key)
	if _, err := conn.Write([]byte(req)); err != nil {
		t.Fatalf("write handshake: %v", err)
	}
	r := bufio.NewReader(conn)
	line, err := r.ReadString('\n')
	if err != nil {
		t.Fatalf("read status: %v", err)
	}
	if !bytes.Contains([]byte(line), []byte("101")) {
		t.Fatalf("status = %q", line)
	}
	for {
		h, err := r.ReadString('\n')
		if err != nil {
			t.Fatalf("read header: %v", err)
		}
		if h == "\r\n" {
			break
		}
	}
	return conn, r
}

func writeMasked(t *testing.T, w io.Writer, payload []byte) {
	t.Helper()
	header := []byte{0x82} // FIN + binary
	switch {
	case len(payload) < 126:
		header = append(header, 0x80|byte(len(payload)))
	case len(payload) <= 0xffff:
		header = append(header, 0x80|126, byte(len(payload)>>8), byte(len(payload)))
	default:
		var ext [8]byte
		binary.BigEndian.PutUint64(ext[:], uint64(len(payload)))
		header = append(header, 0x80|127)
		header = append(header, ext[:]...)
	}
	mask := []byte{1, 2, 3, 4}
	header = append(header, mask...)
	masked := make([]byte, len(payload))
	for i := range payload {
		masked[i] = payload[i] ^ mask[i%4]
	}
	if _, err := w.Write(append(header, masked...)); err != nil {
		t.Fatalf("write frame: %v", err)
	}
}

func readServerFrame(t *testing.T, r *bufio.Reader) []byte {
	t.Helper()
	var h [2]byte
	if _, err := io.ReadFull(r, h[:]); err != nil {
		t.Fatalf("read frame header: %v", err)
	}
	if h[0]&0x0f != 0x2 {
		t.Fatalf("opcode = %x, want binary", h[0]&0x0f)
	}
	n := int(h[1] & 0x7f)
	switch n {
	case 126:
		var ext [2]byte
		_, _ = io.ReadFull(r, ext[:])
		n = int(binary.BigEndian.Uint16(ext[:]))
	case 127:
		var ext [8]byte
		_, _ = io.ReadFull(r, ext[:])
		n = int(binary.BigEndian.Uint64(ext[:]))
	}
	body := make([]byte, n)
	if _, err := io.ReadFull(r, body); err != nil {
		t.Fatalf("read frame body: %v", err)
	}
	return body
}

func TestRelayEcho(t *testing.T) {
	upstream := echoUDP(t)
	relay := New([]config.ServerSpec{{Name: "MLB", Addr: upstream}})
	mux := http.NewServeMux()
	mux.Handle("GET /ws/game/{id}", relay.Handler())
	srv := httptest.NewServer(mux)
	defer srv.Close()

	conn, r := dialWS(t, srv.URL, "/ws/game/mlb")
	payload := []byte("hello udp")
	writeMasked(t, conn, payload)

	// First binary frame is the echo of the payload.
	if got := readServerFrame(t, r); !bytes.Equal(got, payload) {
		t.Fatalf("echo = %q, want %q", got, payload)
	}

	// The emscripten 10-byte port hello is swallowed, not forwarded.
	hello := []byte{0xff, 0xff, 0xff, 0xff, 'p', 'o', 'r', 't', 0x1f, 0x90}
	writeMasked(t, conn, hello)
	writeMasked(t, conn, []byte("after hello"))
	if got := readServerFrame(t, r); !bytes.Equal(got, []byte("after hello")) {
		t.Fatalf("after hello = %q", got)
	}
}

func TestRelayUnknownServer(t *testing.T) {
	relay := New([]config.ServerSpec{{Name: "MLB", Addr: "127.0.0.1:27015"}})
	mux := http.NewServeMux()
	mux.Handle("GET /ws/game/{id}", relay.Handler())
	srv := httptest.NewServer(mux)
	defer srv.Close()

	resp, err := http.Get(srv.URL + "/ws/game/nope")
	if err != nil {
		t.Fatalf("GET: %v", err)
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusNotFound {
		t.Fatalf("status = %d, want 404", resp.StatusCode)
	}
}

func TestRelayRejectsPlainHTTP(t *testing.T) {
	relay := New([]config.ServerSpec{{Name: "MLB", Addr: "127.0.0.1:27015"}})
	mux := http.NewServeMux()
	mux.Handle("GET /ws/game/{id}", relay.Handler())
	srv := httptest.NewServer(mux)
	defer srv.Close()

	resp, err := http.Get(srv.URL + "/ws/game/MLB")
	if err != nil {
		t.Fatalf("GET: %v", err)
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusUpgradeRequired {
		t.Fatalf("status = %d, want 426", resp.StatusCode)
	}
	if !isPortHello([]byte{0xff, 0xff, 0xff, 0xff, 'p', 'o', 'r', 't', 0, 1}) {
		t.Fatal("isPortHello = false for the emscripten hello")
	}
	if isPortHello([]byte("plain datagram")) {
		t.Fatal("isPortHello = true for a game datagram")
	}
}

func TestServerFrameRoundTrip(t *testing.T) {
	client, server := net.Pipe()
	defer client.Close()
	defer server.Close()
	ws := &wsConn{conn: server, r: bufio.NewReader(server)}
	payload := bytes.Repeat([]byte{0xAB}, 200) // forces the 126 length path
	go func() { _ = ws.WriteBinary(payload) }()
	got := readServerFrame(t, bufio.NewReader(client))
	if !bytes.Equal(got, payload) {
		t.Fatalf("roundtrip mismatch: %d bytes", len(got))
	}
}

func TestPlayAddrStillUsedByRelay(t *testing.T) {
	// Guard: the relay keys on the league name the API exposes.
	relay := New([]config.ServerSpec{{Name: "MLB", Addr: "a:1"}, {Addr: "b:2"}})
	if relay.byName["MLB"] != "a:1" || relay.byName["b:2"] != "b:2" {
		t.Fatalf("byName = %v", relay.byName)
	}
}
