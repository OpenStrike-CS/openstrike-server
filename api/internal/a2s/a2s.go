// Package a2s speaks the minimal subset of the Source/GoldSrc query
// protocol needed to show a live server list: A2S_INFO only.
//
// Wire shape used here:
//
//	request : FF FF FF FF 54 "Source Engine Query\0"
//	reply   : FF FF FF FF 49 <body>
//
// Two 0x49 bodies exist in the wild. GoldSrc (what this stack runs) puts an
// address string first and the bots count at the end. Source puts a protocol
// byte (0x11) first and the bots count right after maxplayers. Both are
// parsed; anything shorter than the fields below is an error, which the web
// renders as status "down" rather than an HTTP error.
package a2s

import (
	"bytes"
	"context"
	"encoding/binary"
	"errors"
	"fmt"
	"net"
	"time"
)

// Header values from the protocol.
const (
	prefixByte    = 0xFF // four of these start every packet
	headerInfo    = 0x49 // S2A_INFO
	headerChallen = 0x41 // S2A_INFO challenge
	sourceProto   = 0x11 // protocol byte of the Source-style 0x49 body
	goldsrcProto  = 0x30 // GoldSrc 48 uses the same body with protocol 0x30
)

// ErrShortReply means the datagram ended before a required field.
var ErrShortReply = errors.New("a2s: short reply")

// Request is the canonical A2S_INFO query.
var Request = []byte{
	0xFF, 0xFF, 0xFF, 0xFF,
	0x54, // 'T'
	'S', 'o', 'u', 'r', 'c', 'e', ' ', 'E', 'n', 'g', 'i', 'n', 'e', ' ',
	'Q', 'u', 'e', 'r', 'y',
	0x00,
}

// Info is the subset of the reply the landing shows.
type Info struct {
	Hostname   string
	Map        string
	Folder     string
	Game       string
	Players    int
	MaxPlayers int
	Bots       int
}

// Query sends one A2S_INFO to addr and parses the reply. A challenge reply
// (some builds require it) is answered once. timeout bounds the whole
// exchange; zero selects one second.
func Query(ctx context.Context, addr string, timeout time.Duration) (Info, error) {
	if timeout <= 0 {
		timeout = time.Second
	}
	deadline := time.Now().Add(timeout)
	if ctxDeadline, ok := ctx.Deadline(); ok && ctxDeadline.Before(deadline) {
		deadline = ctxDeadline
	}

	dialer := net.Dialer{Deadline: deadline}
	conn, err := dialer.DialContext(ctx, "udp", addr)
	if err != nil {
		return Info{}, err
	}
	defer conn.Close()
	if err := conn.SetDeadline(deadline); err != nil {
		return Info{}, err
	}

	if _, err := conn.Write(Request); err != nil {
		return Info{}, err
	}
	reply, err := readPacket(conn)
	if err != nil {
		return Info{}, err
	}

	if isChallenge(reply) {
		query := append(append([]byte{}, Request...), reply[5:9]...)
		if _, err := conn.Write(query); err != nil {
			return Info{}, err
		}
		if reply, err = readPacket(conn); err != nil {
			return Info{}, err
		}
	}
	return Parse(reply)
}

func readPacket(conn net.Conn) ([]byte, error) {
	buf := make([]byte, 2048)
	n, err := conn.Read(buf)
	if err != nil {
		return nil, err
	}
	return buf[:n], nil
}

func isChallenge(pkt []byte) bool {
	return len(pkt) >= 9 &&
		pkt[0] == prefixByte && pkt[1] == prefixByte &&
		pkt[2] == prefixByte && pkt[3] == prefixByte &&
		pkt[4] == headerChallen
}

// Parse decodes a complete reply datagram (prefix included).
func Parse(pkt []byte) (Info, error) {
	if len(pkt) < 6 {
		return Info{}, ErrShortReply
	}
	for i := 0; i < 4; i++ {
		if pkt[i] != prefixByte {
			return Info{}, fmt.Errorf("a2s: bad packet prefix")
		}
	}
	if pkt[4] != headerInfo {
		return Info{}, fmt.Errorf("a2s: unexpected packet type 0x%02x", pkt[4])
	}
	body := pkt[5:]
	if len(body) > 0 && (body[0] == sourceProto || body[0] == goldsrcProto) {
		return parseSource(body)
	}
	return parseGoldSrc(body)
}

// parseGoldSrc handles the deprecated but still universal GoldSrc body:
// address, hostname, map, folder, game, players, maxplayers, protocol,
// server type, environment, visibility, mod flag, [mod block], secure, bots.
func parseGoldSrc(body []byte) (Info, error) {
	r := &reader{b: body}

	if _, err := r.str(); err != nil { // server address
		return Info{}, err
	}
	hostname, err := r.str()
	if err != nil {
		return Info{}, err
	}
	mapName, err := r.str()
	if err != nil {
		return Info{}, err
	}
	folder, err := r.str()
	if err != nil {
		return Info{}, err
	}
	game, err := r.str()
	if err != nil {
		return Info{}, err
	}
	players, err := r.byte()
	if err != nil {
		return Info{}, err
	}
	maxPlayers, err := r.byte()
	if err != nil {
		return Info{}, err
	}
	for i := 0; i < 3; i++ { // protocol, server type, environment
		if _, err := r.byte(); err != nil {
			return Info{}, err
		}
	}
	if _, err := r.byte(); err != nil { // visibility
		return Info{}, err
	}
	mod, err := r.byte()
	if err != nil {
		return Info{}, err
	}
	if mod != 0 {
		if _, err := r.str(); err != nil { // mod url info
			return Info{}, err
		}
		if _, err := r.str(); err != nil { // mod url download
			return Info{}, err
		}
		if _, err := r.byte(); err != nil { // unused
			return Info{}, err
		}
		if _, err := r.u32(); err != nil { // mod version
			return Info{}, err
		}
		if _, err := r.u32(); err != nil { // mod size
			return Info{}, err
		}
		if _, err := r.byte(); err != nil { // mod server-only
			return Info{}, err
		}
		if _, err := r.byte(); err != nil { // mod custom dll
			return Info{}, err
		}
	}
	if _, err := r.byte(); err != nil { // VAC / secure
		return Info{}, err
	}
	bots := 0
	if r.remaining() > 0 { // old builds omit the trailing bots byte
		bots = int(r.b[r.i])
	}
	return Info{
		Hostname:   hostname,
		Map:        mapName,
		Folder:     folder,
		Game:       game,
		Players:    int(players),
		MaxPlayers: int(maxPlayers),
		Bots:       bots,
	}, nil
}

// parseSource handles a 0x49 body with the Source protocol byte:
// protocol, hostname, map, folder, game, appid (u16), players,
// maxplayers, bots, ...
func parseSource(body []byte) (Info, error) {
	// The protocol byte was sniffed by Parse, so start right after it.
	r := &reader{b: body, i: 1}
	hostname, err := r.str()
	if err != nil {
		return Info{}, err
	}
	mapName, err := r.str()
	if err != nil {
		return Info{}, err
	}
	folder, err := r.str()
	if err != nil {
		return Info{}, err
	}
	game, err := r.str()
	if err != nil {
		return Info{}, err
	}
	if _, err := r.u16(); err != nil { // app id
		return Info{}, err
	}
	players, err := r.byte()
	if err != nil {
		return Info{}, err
	}
	maxPlayers, err := r.byte()
	if err != nil {
		return Info{}, err
	}
	bots, err := r.byte()
	if err != nil {
		return Info{}, err
	}
	return Info{
		Hostname:   hostname,
		Map:        mapName,
		Folder:     folder,
		Game:       game,
		Players:    int(players),
		MaxPlayers: int(maxPlayers),
		Bots:       int(bots),
	}, nil
}

// reader walks the byte body with bounds checks instead of panics.
type reader struct {
	b []byte
	i int
}

func (r *reader) remaining() int { return len(r.b) - r.i }

func (r *reader) byte() (byte, error) {
	if r.remaining() < 1 {
		return 0, ErrShortReply
	}
	v := r.b[r.i]
	r.i++
	return v, nil
}

func (r *reader) u16() (uint16, error) {
	if r.remaining() < 2 {
		return 0, ErrShortReply
	}
	v := binary.LittleEndian.Uint16(r.b[r.i:])
	r.i += 2
	return v, nil
}

func (r *reader) u32() (uint32, error) {
	if r.remaining() < 4 {
		return 0, ErrShortReply
	}
	v := binary.LittleEndian.Uint32(r.b[r.i:])
	r.i += 4
	return v, nil
}

func (r *reader) str() (string, error) {
	end := bytes.IndexByte(r.b[r.i:], 0x00)
	if end < 0 {
		return "", ErrShortReply
	}
	s := string(r.b[r.i : r.i+end])
	r.i += end + 1
	return s, nil
}
