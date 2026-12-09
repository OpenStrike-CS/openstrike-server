package a2s

import (
	"bytes"
	"context"
	"net"
	"testing"
	"time"
)

const (
	testHost   = "OpenStrike test server"
	testMap    = "de_dust2"
	testFolder = "cstrike"
	testGame   = "Counter-Strike"
)

func putStr(b *bytes.Buffer, s string) {
	b.WriteString(s)
	b.WriteByte(0x00)
}

func putU16(b *bytes.Buffer, v uint16) { b.Write([]byte{byte(v), byte(v >> 8)}) }

func putU32(b *bytes.Buffer, v uint32) {
	b.Write([]byte{byte(v), byte(v >> 8), byte(v >> 16), byte(v >> 24)})
}

// goldSrcPacket builds a complete S2A_INFO datagram in the GoldSrc shape.
func goldSrcPacket() []byte {
	var b bytes.Buffer
	b.Write([]byte{0xFF, 0xFF, 0xFF, 0xFF, headerInfo})
	putStr(&b, "10.0.0.1:27015")
	putStr(&b, testHost)
	putStr(&b, testMap)
	putStr(&b, testFolder)
	putStr(&b, testGame)
	b.WriteByte(7)  // players
	b.WriteByte(16) // maxplayers
	b.WriteByte(48) // protocol
	b.WriteByte('d')
	b.WriteByte('l')
	b.WriteByte(0) // visibility
	b.WriteByte(0) // mod
	b.WriteByte(1) // secure
	b.WriteByte(2) // bots
	return b.Bytes()
}

// goldSrcModPacket is the same reply with a full mod description block.
func goldSrcModPacket() []byte {
	var b bytes.Buffer
	b.Write([]byte{0xFF, 0xFF, 0xFF, 0xFF, headerInfo})
	putStr(&b, "10.0.0.1:27015")
	putStr(&b, testHost)
	putStr(&b, testMap)
	putStr(&b, testFolder)
	putStr(&b, testGame)
	b.WriteByte(3)
	b.WriteByte(12)
	b.WriteByte(48)
	b.WriteByte('d')
	b.WriteByte('w')
	b.WriteByte(1) // visibility
	b.WriteByte(1) // mod
	putStr(&b, "http://mod.example/info")
	putStr(&b, "http://mod.example/dl")
	b.WriteByte(0)
	putU32(&b, 7)    // version
	putU32(&b, 4096) // size
	b.WriteByte(0)   // server only
	b.WriteByte(0)   // custom dll
	b.WriteByte(0)   // secure
	b.WriteByte(4)   // bots
	return b.Bytes()
}

func sourcePacket() []byte {
	var b bytes.Buffer
	b.Write([]byte{0xFF, 0xFF, 0xFF, 0xFF, headerInfo})
	b.WriteByte(sourceProto)
	putStr(&b, testHost)
	putStr(&b, testMap)
	putStr(&b, testFolder)
	putStr(&b, testGame)
	putU16(&b, 10) // app id
	b.WriteByte(9)
	b.WriteByte(20)
	b.WriteByte(1) // bots
	b.WriteByte('d')
	b.WriteByte('l')
	b.WriteByte(0)
	b.WriteByte(1)
	return b.Bytes()
}

func TestRequestShape(t *testing.T) {
	want := append([]byte{0xFF, 0xFF, 0xFF, 0xFF, 0x54}, []byte("Source Engine Query")...)
	want = append(want, 0x00)
	if !bytes.Equal(Request, want) {
		t.Fatalf("Request = %x, want %x", Request, want)
	}
}

func TestParseGoldSrc(t *testing.T) {
	info, err := Parse(goldSrcPacket())
	if err != nil {
		t.Fatalf("Parse: %v", err)
	}
	want := Info{
		Hostname: testHost, Map: testMap, Folder: testFolder, Game: testGame,
		Players: 7, MaxPlayers: 16, Bots: 2,
	}
	if info != want {
		t.Fatalf("Info = %+v, want %+v", info, want)
	}
}

func TestParseGoldSrcWithModBlock(t *testing.T) {
	info, err := Parse(goldSrcModPacket())
	if err != nil {
		t.Fatalf("Parse: %v", err)
	}
	if info.Players != 3 || info.MaxPlayers != 12 || info.Bots != 4 {
		t.Fatalf("counters = %d/%d bots=%d", info.Players, info.MaxPlayers, info.Bots)
	}
}

func TestParseGoldSrcWithoutBotsByte(t *testing.T) {
	pkt := goldSrcPacket()
	pkt = pkt[:len(pkt)-1] // old builds stop after the secure byte
	info, err := Parse(pkt)
	if err != nil {
		t.Fatalf("Parse: %v", err)
	}
	if info.Bots != 0 {
		t.Fatalf("Bots = %d, want 0", info.Bots)
	}
	if info.Hostname != testHost {
		t.Fatalf("Hostname = %q", info.Hostname)
	}
}

func TestParseSource(t *testing.T) {
	info, err := Parse(sourcePacket())
	if err != nil {
		t.Fatalf("Parse: %v", err)
	}
	want := Info{
		Hostname: testHost, Map: testMap, Folder: testFolder, Game: testGame,
		Players: 9, MaxPlayers: 20, Bots: 1,
	}
	if info != want {
		t.Fatalf("Info = %+v, want %+v", info, want)
	}
}

func TestParseErrors(t *testing.T) {
	good := goldSrcPacket()
	badPrefix := append([]byte{}, good...)
	badPrefix[0] = 0x00
	badType := append([]byte{}, good...)
	badType[4] = 0x41
	truncatedStrings := good[:20]
	garbage := []byte{0x01, 0x02, 0x03}

	cases := []struct {
		name string
		pkt  []byte
	}{
		{"nil", nil},
		{"too short", []byte{0xFF, 0xFF, 0xFF, 0xFF, 0x49}},
		{"garbage", garbage},
		{"bad prefix", badPrefix},
		{"wrong type", badType},
		{"truncated strings", truncatedStrings},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			if _, err := Parse(tc.pkt); err == nil {
				t.Fatalf("Parse(%x) = nil error", tc.pkt)
			}
		})
	}
}

// TestParseEveryTruncation walks every prefix length of a valid packet: each
// truncation must either fail or yield a partial-but-valid Info, never panic.
func TestParseEveryTruncation(t *testing.T) {
	full := goldSrcModPacket()
	for n := 0; n < len(full); n++ {
		pkt := full[:n]
		_, _ = Parse(pkt) // must not panic
		if n >= 5 && n < len(full)-6 {
			if _, err := Parse(pkt); err == nil {
				t.Fatalf("Parse of %d/%d bytes succeeded unexpectedly", n, len(full))
			}
		}
	}
}

// fakeServer is a minimal UDP A2S responder. reply returns nil to stay
// silent (used for timeout tests).
type fakeServer struct {
	pc    net.PacketConn
	reply func(query []byte) []byte
}

func newFakeServer(t *testing.T, reply func(query []byte) []byte) *fakeServer {
	t.Helper()
	pc, err := net.ListenPacket("udp", "127.0.0.1:0")
	if err != nil {
		t.Fatalf("ListenPacket: %v", err)
	}
	fs := &fakeServer{pc: pc, reply: reply}
	t.Cleanup(func() { _ = pc.Close() })
	go func() {
		buf := make([]byte, 2048)
		for {
			n, from, err := pc.ReadFrom(buf)
			if err != nil {
				return
			}
			out := fs.reply(append([]byte(nil), buf[:n]...))
			if out == nil {
				continue
			}
			_, _ = pc.WriteTo(out, from)
		}
	}()
	return fs
}

func (f *fakeServer) addr() string { return f.pc.LocalAddr().String() }

func TestQueryUp(t *testing.T) {
	fs := newFakeServer(t, func(query []byte) []byte {
		if !bytes.Equal(query, Request) {
			t.Errorf("query = %x, want A2S_INFO", query)
		}
		return goldSrcPacket()
	})
	info, err := Query(context.Background(), fs.addr(), 2*time.Second)
	if err != nil {
		t.Fatalf("Query: %v", err)
	}
	if info.Hostname != testHost || info.Map != testMap || info.Players != 7 {
		t.Fatalf("Info = %+v", info)
	}
}

func TestQueryChallenge(t *testing.T) {
	fs := newFakeServer(t, func(query []byte) []byte {
		if len(query) == len(Request)+4 {
			return goldSrcPacket()
		}
		return []byte{0xFF, 0xFF, 0xFF, 0xFF, headerChallen, 0x01, 0x02, 0x03, 0x04}
	})
	info, err := Query(context.Background(), fs.addr(), 2*time.Second)
	if err != nil {
		t.Fatalf("Query: %v", err)
	}
	if info.MaxPlayers != 16 {
		t.Fatalf("Info = %+v", info)
	}
}

func TestQueryTimeout(t *testing.T) {
	fs := newFakeServer(t, func([]byte) []byte { return nil })
	start := time.Now()
	_, err := Query(context.Background(), fs.addr(), 100*time.Millisecond)
	if err == nil {
		t.Fatal("Query = nil error for silent server")
	}
	if elapsed := time.Since(start); elapsed > 2*time.Second {
		t.Fatalf("timeout took %v", elapsed)
	}
}

func TestQueryGarbageReplyBecomesError(t *testing.T) {
	fs := newFakeServer(t, func([]byte) []byte { return []byte{0x00, 0x01} })
	if _, err := Query(context.Background(), fs.addr(), time.Second); err == nil {
		t.Fatal("Query = nil error for garbage reply")
	}
}

func TestQueryContextDeadline(t *testing.T) {
	fs := newFakeServer(t, func([]byte) []byte { return nil })
	ctx, cancel := context.WithTimeout(context.Background(), 50*time.Millisecond)
	defer cancel()
	if _, err := Query(ctx, fs.addr(), time.Minute); err == nil {
		t.Fatal("Query = nil error after context deadline")
	}
}

func TestQueryClosedPort(t *testing.T) {
	pc, err := net.ListenPacket("udp", "127.0.0.1:0")
	if err != nil {
		t.Fatalf("ListenPacket: %v", err)
	}
	addr := pc.LocalAddr().String()
	_ = pc.Close()
	if _, err := Query(context.Background(), addr, 100*time.Millisecond); err == nil {
		t.Fatal("Query to closed port = nil error")
	}
}

func TestParseSourceTruncation(t *testing.T) {
	full := sourcePacket()
	for n := 6; n < len(full)-4; n++ {
		if _, err := Parse(full[:n]); err == nil {
			t.Fatalf("Parse of %d/%d source bytes succeeded unexpectedly", n, len(full))
		}
	}
}

func TestQueryChallengeThenSilence(t *testing.T) {
	fs := newFakeServer(t, func(query []byte) []byte {
		if len(query) == len(Request)+4 {
			return nil
		}
		return []byte{0xFF, 0xFF, 0xFF, 0xFF, headerChallen, 0x09, 0x08, 0x07, 0x06}
	})
	if _, err := Query(context.Background(), fs.addr(), 150*time.Millisecond); err == nil {
		t.Fatal("Query = nil error when challenge answer never arrives")
	}
}

func TestQueryCanceledContext(t *testing.T) {
	ctx, cancel := context.WithCancel(context.Background())
	cancel()
	if _, err := Query(ctx, "127.0.0.1:27015", time.Second); err == nil {
		t.Fatal("Query with canceled context = nil error")
	}
}

func TestQueryBadAddress(t *testing.T) {
	if _, err := Query(context.Background(), "definitely-not-a-host:27015", 50*time.Millisecond); err == nil {
		t.Fatal("Query to bad address = nil error")
	}
}

// modernGoldSrcPacket is what ReHLDS 48 actually sends today: the 0x49 body
// starts with the protocol byte 0x30, then name/map/folder/game, a u16 appid,
// and the player counters. The legacy address-first body above is a fallback.
func modernGoldSrcPacket() []byte {
	var b bytes.Buffer
	b.Write([]byte{0xFF, 0xFF, 0xFF, 0xFF, headerInfo})
	b.WriteByte(goldsrcProto)
	putStr(&b, testHost)
	putStr(&b, testMap)
	putStr(&b, testFolder)
	putStr(&b, testGame)
	putU16(&b, 10)  // appid (HLDS)
	b.WriteByte(3)  // players
	b.WriteByte(16) // maxplayers
	b.WriteByte(2)  // bots
	b.WriteByte('d')
	b.WriteByte('l')
	b.WriteByte(0) // visibility
	return b.Bytes()
}

func TestParseModernGoldSrc(t *testing.T) {
	info, err := Parse(modernGoldSrcPacket())
	if err != nil {
		t.Fatalf("Parse: %v", err)
	}
	want := Info{
		Hostname: testHost, Map: testMap, Folder: testFolder, Game: testGame,
		Players: 3, MaxPlayers: 16, Bots: 2,
	}
	if info != want {
		t.Fatalf("Parse = %+v, want %+v", info, want)
	}
}
