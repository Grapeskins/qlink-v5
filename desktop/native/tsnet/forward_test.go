package main

import (
	"bytes"
	"context"
	"crypto/aes"
	"crypto/cipher"
	"encoding/binary"
	"encoding/hex"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/netip"
	"slices"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"
)

func TestTCPForwarderPassthrough(t *testing.T) {
	targetLn, err := net.Listen("tcp4", "127.0.0.1:0")
	if err != nil {
		t.Fatalf("listen target: %v", err)
	}
	defer targetLn.Close()

	go func() {
		for {
			c, err := targetLn.Accept()
			if err != nil {
				return
			}
			go func(conn net.Conn) {
				defer conn.Close()
				_, _ = io.Copy(conn, conn)
			}(c)
		}
	}()

	proxyLn, err := net.Listen("tcp4", "127.0.0.1:0")
	if err != nil {
		t.Fatalf("listen proxy: %v", err)
	}

	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	targetPort := targetLn.Addr().(*net.TCPAddr).Port
	fwd := NewTCPForwarder(ctx, proxyLn, targetPort)
	defer fwd.Close()

	client, err := net.DialTimeout("tcp4", proxyLn.Addr().String(), time.Second)
	if err != nil {
		t.Fatalf("dial proxy: %v", err)
	}
	defer client.Close()

	payload := []byte("hello-gamestream-tls")
	if _, err := client.Write(payload); err != nil {
		t.Fatalf("write payload: %v", err)
	}
	closeWrite(client)
	reply, err := io.ReadAll(client)
	if err != nil {
		t.Fatalf("read reply: %v", err)
	}
	if !bytes.Equal(reply, payload) {
		t.Fatalf("reply = %q, want %q", reply, payload)
	}
}

func TestUDPForwarderIsolatesPerClientAndReapsIdle(t *testing.T) {
	targetConn, err := net.ListenUDP("udp4", &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1), Port: 0})
	if err != nil {
		t.Fatalf("listen target udp: %v", err)
	}
	defer targetConn.Close()

	var seenMu sync.Mutex
	seenAddrs := map[string]string{}
	go func() {
		buf := make([]byte, 2048)
		for {
			n, addr, err := targetConn.ReadFromUDP(buf)
			if err != nil {
				return
			}
			msg := string(buf[:n])
			seenMu.Lock()
			seenAddrs[msg] = addr.String()
			seenMu.Unlock()
			_, _ = targetConn.WriteToUDP(append([]byte("ack:"), buf[:n]...), addr)
		}
	}()

	proxyPC, err := net.ListenPacket("udp4", "127.0.0.1:0")
	if err != nil {
		t.Fatalf("listen proxy udp: %v", err)
	}

	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	targetPort := targetConn.LocalAddr().(*net.UDPAddr).Port
	fwd := NewUDPForwarder(ctx, proxyPC, targetPort, 60*time.Millisecond)
	defer fwd.Close()

	proxyAddr := proxyPC.LocalAddr().(*net.UDPAddr)
	c1, err := net.DialUDP("udp4", nil, proxyAddr)
	if err != nil {
		t.Fatalf("dial c1: %v", err)
	}
	defer c1.Close()

	c2, err := net.DialUDP("udp4", nil, proxyAddr)
	if err != nil {
		t.Fatalf("dial c2: %v", err)
	}
	defer c2.Close()

	if _, err := c1.Write([]byte("client-one")); err != nil {
		t.Fatalf("c1 write: %v", err)
	}
	if _, err := c2.Write([]byte("client-two")); err != nil {
		t.Fatalf("c2 write: %v", err)
	}

	readReply := func(c *net.UDPConn) string {
		_ = c.SetReadDeadline(time.Now().Add(time.Second))
		buf := make([]byte, 256)
		n, err := c.Read(buf)
		if err != nil {
			t.Fatalf("read reply: %v", err)
		}
		return string(buf[:n])
	}
	if got := readReply(c1); got != "ack:client-one" {
		t.Fatalf("c1 got %q", got)
	}
	if got := readReply(c2); got != "ack:client-two" {
		t.Fatalf("c2 got %q", got)
	}

	seenMu.Lock()
	addr1 := seenAddrs["client-one"]
	addr2 := seenAddrs["client-two"]
	seenMu.Unlock()
	if addr1 == "" || addr2 == "" || addr1 == addr2 {
		t.Fatalf("expected distinct loopback sockets per client, got %q and %q", addr1, addr2)
	}

	deadline := time.Now().Add(500 * time.Millisecond)
	for time.Now().Before(deadline) {
		fwd.mu.Lock()
		remaining := len(fwd.sessions)
		fwd.mu.Unlock()
		if remaining == 0 {
			return
		}
		time.Sleep(20 * time.Millisecond)
	}
	t.Fatalf("expected idle UDP sessions to be reaped")
}

type mockStrictTsnetServer struct {
	mu          sync.Mutex
	tcpAddrs    []string
	udpAddrs    []string
	closedCount int
}

type noopListener struct {
	mu     *sync.Mutex
	closed *int
	ch     chan struct{}
}

func (l *noopListener) Accept() (net.Conn, error) {
	<-l.ch
	return nil, net.ErrClosed
}

func (l *noopListener) Close() error {
	l.mu.Lock()
	*l.closed++
	l.mu.Unlock()
	select {
	case <-l.ch:
	default:
		close(l.ch)
	}
	return nil
}

func (l *noopListener) Addr() net.Addr { return &net.TCPAddr{} }

type noopPacketConn struct {
	mu     *sync.Mutex
	closed *int
	ch     chan struct{}
}

func (p *noopPacketConn) ReadFrom([]byte) (int, net.Addr, error) {
	<-p.ch
	return 0, nil, net.ErrClosed
}

func (p *noopPacketConn) WriteTo(b []byte, _ net.Addr) (int, error) { return len(b), nil }

func (p *noopPacketConn) Close() error {
	p.mu.Lock()
	*p.closed++
	p.mu.Unlock()
	select {
	case <-p.ch:
	default:
		close(p.ch)
	}
	return nil
}

func (p *noopPacketConn) LocalAddr() net.Addr                { return &net.UDPAddr{} }
func (p *noopPacketConn) SetDeadline(time.Time) error      { return nil }
func (p *noopPacketConn) SetReadDeadline(time.Time) error  { return nil }
func (p *noopPacketConn) SetWriteDeadline(time.Time) error { return nil }

func (m *mockStrictTsnetServer) Listen(_ string, addr string) (net.Listener, error) {
	m.mu.Lock()
	m.tcpAddrs = append(m.tcpAddrs, addr)
	m.mu.Unlock()
	return &noopListener{mu: &m.mu, closed: &m.closedCount, ch: make(chan struct{})}, nil
}

func (m *mockStrictTsnetServer) ListenPacket(_ string, addr string) (net.PacketConn, error) {
	host, _, err := net.SplitHostPort(addr)
	if err != nil {
		return nil, err
	}
	if host == "" {
		return nil, fmt.Errorf("address must be a valid IP")
	}
	parsed, err := netip.ParseAddr(host)
	if err != nil || !parsed.IsValid() || parsed.IsUnspecified() {
		return nil, fmt.Errorf("address must be a valid IP")
	}
	m.mu.Lock()
	m.udpAddrs = append(m.udpAddrs, addr)
	m.mu.Unlock()
	return &noopPacketConn{mu: &m.mu, closed: &m.closedCount, ch: make(chan struct{})}, nil
}

func TestPortProxyBindsConcreteUDPAddresses(t *testing.T) {
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()

	mock := &mockStrictTsnetServer{}
	proxy := &PortProxy{}

	if err := proxy.Start(ctx, mock, 47989, nil); err == nil {
		t.Fatalf("expected error when bindIPs is empty")
	}

	if err := proxy.Start(ctx, mock, 47989, []string{"100.64.0.10", "100.64.0.10"}); err != nil {
		t.Fatalf("Start failed: %v", err)
	}
	if !slices.Equal(mock.tcpAddrs, []string{":47984", ":47989", ":48010", ":47980"}) {
		t.Fatalf("unexpected TCP listeners: %v", mock.tcpAddrs)
	}
	if !slices.Equal(mock.udpAddrs, []string{"100.64.0.10:47998", "100.64.0.10:47999", "100.64.0.10:48000"}) {
		t.Fatalf("unexpected UDP listeners: %v", mock.udpAddrs)
	}

	// Idempotent when called again with the same bind IPs.
	if err := proxy.Start(ctx, mock, 47989, []string{"100.64.0.10"}); err != nil {
		t.Fatalf("idempotent Start failed: %v", err)
	}
	if len(mock.udpAddrs) != 3 {
		t.Fatalf("expected idempotent Start not to rebind, got %d UDP binds", len(mock.udpAddrs))
	}

	// Rebinds cleanly when Tailscale IP changes.
	if err := proxy.Start(ctx, mock, 47989, []string{"100.64.0.20"}); err != nil {
		t.Fatalf("rebind Start failed: %v", err)
	}
	if len(mock.udpAddrs) != 6 || mock.closedCount != 7 {
		t.Fatalf("expected old 7 sockets closed and 3 new UDP sockets opened, got udp=%d closed=%d", len(mock.udpAddrs), mock.closedCount)
	}

	if err := proxy.Close(); err != nil {
		t.Fatalf("Close failed: %v", err)
	}
}

type chunkedReader struct {
	chunks [][]byte
	idx    int
}

func (r *chunkedReader) Read(p []byte) (int, error) {
	if r.idx >= len(r.chunks) {
		return 0, io.EOF
	}
	c := r.chunks[r.idx]
	r.idx++
	n := copy(p, c)
	return n, nil
}

func TestCopyWithRTSPServerPortRewriteSplitChunks(t *testing.T) {
	portMap := map[int]int{
		47998: 51001,
		47999: 51002,
		48000: 51003,
	}

	input := strings.Join([]string{
		"RTSP/1.0 200 OK\r\nCSeq: 2\r\nTransport: unicast;server_port=47998-47999;source=100.64.0.50\r\n\r\n",
		"RTSP/1.0 200 OK\r\nCSeq: 3\r\nTransport: unicast;server_port=47999\r\n\r\n",
		"RTSP/1.0 200 OK\r\nCSeq: 4\r\nTransport: unicast;server_port=48000;source=100.64.0.50\r\n\r\n",
		"RTSP/1.0 200 OK\r\nCSeq: 5\r\nTransport: unicast;server_port=12345;server_port=479980\r\n\r\n",
	}, "")

	want := strings.Join([]string{
		"RTSP/1.0 200 OK\r\nCSeq: 2\r\nTransport: unicast;server_port=51001-47999;source=100.64.0.50\r\n\r\n",
		"RTSP/1.0 200 OK\r\nCSeq: 3\r\nTransport: unicast;server_port=51002\r\n\r\n",
		"RTSP/1.0 200 OK\r\nCSeq: 4\r\nTransport: unicast;server_port=51003;source=100.64.0.50\r\n\r\n",
		"RTSP/1.0 200 OK\r\nCSeq: 5\r\nTransport: unicast;server_port=12345;server_port=479980\r\n\r\n",
	}, "")

	// Test 1-byte chunks, 3-byte chunks, 7-byte chunks, and full buffer.
	for _, chunkSize := range []int{1, 2, 3, 5, 7, 13, len(input)} {
		var chunks [][]byte
		raw := []byte(input)
		for i := 0; i < len(raw); i += chunkSize {
			end := i + chunkSize
			if end > len(raw) {
				end = len(raw)
			}
			chunks = append(chunks, raw[i:end])
		}
		var out bytes.Buffer
		if _, err := copyWithRTSPServerPortRewrite(&out, &chunkedReader{chunks: chunks}, portMap); err != nil {
			t.Fatalf("chunkSize=%d: unexpected error: %v", chunkSize, err)
		}
		if out.String() != want {
			t.Fatalf("chunkSize=%d:\ngot:  %q\nwant: %q", chunkSize, out.String(), want)
		}
	}
}

func TestOutboundProxyRewritesRTSPSetupServerPorts(t *testing.T) {
	rtspServer, err := net.Listen("tcp4", "127.0.0.1:0")
	if err != nil {
		t.Fatalf("listen mock rtsp: %v", err)
	}
	defer rtspServer.Close()

	go func() {
		conn, err := rtspServer.Accept()
		if err != nil {
			return
		}
		defer conn.Close()

		// Read client's RTSP SETUP request prefix.
		reqBuf := make([]byte, 256)
		_, _ = conn.Read(reqBuf)

		// Send responses split across awkward boundaries without closing early.
		chunks := []string{
			"RTSP/1.0 200 OK\r\nCSeq: 1\r\nTransport: unicast;serv",
			"er_port=479",
			"98\r\n\r\n",
			"RTSP/1.0 200 OK\r\nCSeq: 2\r\nTransport: unicast;server_port=47999;source=100.64.0.50\r\n\r\n",
			"RTSP/1.0 200 OK\r\nCSeq: 3\r\nTransport: unicast;server_port=48000-48001\r\n\r\n",
		}
		for _, ch := range chunks {
			_, _ = conn.Write([]byte(ch))
			time.Sleep(5 * time.Millisecond)
		}
	}()

	dialer := &fakeDialer{
		tcpPorts: map[string]string{
			"100.64.0.50:48010": rtspServer.Addr().String(),
		},
	}

	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()

	proxy := &OutboundProxy{}
	ports, err := proxy.SelectTarget(ctx, dialer, "100.64.0.50", 47989)
	if err != nil {
		t.Fatalf("SelectTarget failed: %v", err)
	}
	defer proxy.Close()

	client, err := net.DialTimeout("tcp4", fmt.Sprintf("127.0.0.1:%d", ports.RTSP), time.Second)
	if err != nil {
		t.Fatalf("dial local RTSP proxy: %v", err)
	}
	defer client.Close()

	if _, err := client.Write([]byte("SETUP streamid=video/0/0 RTSP/1.0\r\nCSeq: 1\r\n\r\n")); err != nil {
		t.Fatalf("write SETUP: %v", err)
	}
	_ = client.SetReadDeadline(time.Now().Add(2 * time.Second))
	gotBytes, err := io.ReadAll(client)
	if err != nil {
		t.Fatalf("read RTSP responses: %v", err)
	}
	got := string(gotBytes)

	wantVideo := fmt.Sprintf("server_port=%d\r\n", ports.Video)
	wantControl := fmt.Sprintf("server_port=%d;source=100.64.0.50", ports.Control)
	wantAudio := fmt.Sprintf("server_port=%d-48001", ports.Audio)

	if !strings.Contains(got, wantVideo) || !strings.Contains(got, wantControl) || !strings.Contains(got, wantAudio) {
		t.Fatalf("RTSP server_port rewrite mismatch:\ngot: %q\nwant video=%q control=%q audio=%q",
			got, wantVideo, wantControl, wantAudio)
	}
	if strings.Contains(got, "server_port=47998") || strings.Contains(got, "server_port=47999") || strings.Contains(got, "server_port=48000") {
		t.Fatalf("remote server_port leaked into RTSP response: %q", got)
	}
}

func sealHostRTSPFrame(t *testing.T, key []byte, seq uint32, plaintext string) []byte {
	t.Helper()
	block, err := aes.NewCipher(key)
	if err != nil {
		t.Fatalf("aes.NewCipher: %v", err)
	}
	gcm, err := cipher.NewGCM(block)
	if err != nil {
		t.Fatalf("cipher.NewGCM: %v", err)
	}
	iv := buildEncryptedRTSPIV(seq, 'H')
	sealed := gcm.Seal(nil, iv[:], []byte(plaintext), nil)
	ciphertext := sealed[:len(plaintext)]
	tag := sealed[len(plaintext):]

	frame := make([]byte, encryptedRTSPHeaderSize+len(ciphertext))
	binary.BigEndian.PutUint32(frame[0:4], encryptedRTSPBit|uint32(len(ciphertext)))
	binary.BigEndian.PutUint32(frame[4:8], seq)
	copy(frame[8:24], tag)
	copy(frame[24:], ciphertext)
	return frame
}

func unsealHostRTSPFrames(t *testing.T, key []byte, raw []byte) []string {
	t.Helper()
	block, err := aes.NewCipher(key)
	if err != nil {
		t.Fatalf("aes.NewCipher: %v", err)
	}
	gcm, err := cipher.NewGCM(block)
	if err != nil {
		t.Fatalf("cipher.NewGCM: %v", err)
	}

	var frames []string
	offset := 0
	for offset < len(raw) {
		if len(raw)-offset < encryptedRTSPHeaderSize {
			t.Fatalf("truncated encrypted RTSP header at offset %d", offset)
		}
		typeAndLen := binary.BigEndian.Uint32(raw[offset : offset+4])
		if typeAndLen&encryptedRTSPBit == 0 {
			t.Fatalf("expected ENCRYPTED_RTSP_BIT set at offset %d, got 0x%08x", offset, typeAndLen)
		}
		payloadLen := int(typeAndLen &^ encryptedRTSPBit)
		seq := binary.BigEndian.Uint32(raw[offset+4 : offset+8])
		tag := raw[offset+8 : offset+24]
		offset += encryptedRTSPHeaderSize
		if len(raw)-offset < payloadLen {
			t.Fatalf("truncated encrypted RTSP payload: need %d have %d", payloadLen, len(raw)-offset)
		}
		ciphertext := raw[offset : offset+payloadLen]
		offset += payloadLen

		iv := buildEncryptedRTSPIV(seq, 'H')
		combined := make([]byte, payloadLen+len(tag))
		copy(combined, ciphertext)
		copy(combined[payloadLen:], tag)
		plaintext, err := gcm.Open(nil, iv[:], combined, nil)
		if err != nil {
			t.Fatalf("decrypt frame seq=%d failed: %v", seq, err)
		}
		frames = append(frames, string(plaintext))
	}
	return frames
}

func TestCopyWithEncryptedRTSPServerPortRewriteLengthChanges(t *testing.T) {
	key, err := hex.DecodeString("00112233445566778899AABBCCDDEEFF")
	if err != nil {
		t.Fatalf("decode key: %v", err)
	}

	// Cover 5-digit -> 4-digit (shrink), 4-digit -> 5-digit (grow), same-length, and untouched DESCRIBE frame.
	portMap := map[int]int{
		47998: 5101,  // 5 -> 4 digits
		4799:  51002, // 4 -> 5 digits
		48000: 51003, // 5 -> 5 digits
	}

	plainFrames := []string{
		"RTSP/1.0 200 OK\r\nCSeq: 1\r\n\r\na=x-ss-general.featureFlags:1\n",
		"RTSP/1.0 200 OK\r\nCSeq: 2\r\nSession: DEADBEEFCAFE;timeout = 90\r\nTransport: server_port=47998\r\nX-SS-Ping-Payload: AAAA\r\n\r\n",
		"RTSP/1.0 200 OK\r\nCSeq: 3\r\nSession: DEADBEEFCAFE;timeout = 90\r\nTransport: server_port=4799\r\nX-SS-Connect-Data: 1234\r\n\r\n",
		"RTSP/1.0 200 OK\r\nCSeq: 4\r\nSession: DEADBEEFCAFE;timeout = 90\r\nTransport: server_port=48000\r\nX-SS-Ping-Payload: AAAA\r\n\r\n",
	}
	wantFrames := []string{
		plainFrames[0],
		"RTSP/1.0 200 OK\r\nCSeq: 2\r\nSession: DEADBEEFCAFE;timeout = 90\r\nTransport: server_port=5101\r\nX-SS-Ping-Payload: AAAA\r\n\r\n",
		"RTSP/1.0 200 OK\r\nCSeq: 3\r\nSession: DEADBEEFCAFE;timeout = 90\r\nTransport: server_port=51002\r\nX-SS-Connect-Data: 1234\r\n\r\n",
		"RTSP/1.0 200 OK\r\nCSeq: 4\r\nSession: DEADBEEFCAFE;timeout = 90\r\nTransport: server_port=51003\r\nX-SS-Ping-Payload: AAAA\r\n\r\n",
	}

	var wire bytes.Buffer
	for i, pf := range plainFrames {
		wire.Write(sealHostRTSPFrame(t, key, uint32(i+1), pf))
	}

	// Test across split TCP read boundaries (including splitting inside 24-byte header).
	for _, chunkSize := range []int{1, 5, 19, 64, wire.Len()} {
		raw := wire.Bytes()
		var chunks [][]byte
		for i := 0; i < len(raw); i += chunkSize {
			end := i + chunkSize
			if end > len(raw) {
				end = len(raw)
			}
			chunks = append(chunks, raw[i:end])
		}
		var out bytes.Buffer
		if _, err := copyWithRTSPServerPortRewriteOrEncrypted(&out, &chunkedReader{chunks: chunks}, portMap, func() []byte { return key }); err != nil {
			t.Fatalf("chunkSize=%d: unexpected error: %v", chunkSize, err)
		}
		gotFrames := unsealHostRTSPFrames(t, key, out.Bytes())
		if !slices.Equal(gotFrames, wantFrames) {
			t.Fatalf("chunkSize=%d:\ngot:  %#v\nwant: %#v", chunkSize, gotFrames, wantFrames)
		}
	}

	// Verify plaintext rtsp:// stream still falls back cleanly even when an AES key is configured.
	plaintextInput := "RTSP/1.0 200 OK\r\nCSeq: 2\r\nTransport: server_port=47998\r\n\r\n"
	var plainOut bytes.Buffer
	if _, err := copyWithRTSPServerPortRewriteOrEncrypted(&plainOut, strings.NewReader(plaintextInput), portMap, func() []byte { return key }); err != nil {
		t.Fatalf("plaintext fallback failed: %v", err)
	}
	if plainOut.String() != "RTSP/1.0 200 OK\r\nCSeq: 2\r\nTransport: server_port=5101\r\n\r\n" {
		t.Fatalf("unexpected plaintext fallback output: %q", plainOut.String())
	}
}

func TestOutboundProxyRewritesEncryptedRTSPSetupServerPorts(t *testing.T) {
	keyHex := "FEDCBA98765432100123456789ABCDEF"
	key, err := hex.DecodeString(keyHex)
	if err != nil {
		t.Fatalf("decode key: %v", err)
	}

	rtspServer, err := net.Listen("tcp4", "127.0.0.1:0")
	if err != nil {
		t.Fatalf("listen mock rtsp: %v", err)
	}
	defer rtspServer.Close()

	go func() {
		conn, err := rtspServer.Accept()
		if err != nil {
			return
		}
		defer conn.Close()

		reqBuf := make([]byte, 256)
		_, _ = conn.Read(reqBuf)

		msgs := []string{
			"RTSP/1.0 200 OK\r\nCSeq: 1\r\nTransport: server_port=47998\r\n\r\n",
			"RTSP/1.0 200 OK\r\nCSeq: 2\r\nTransport: server_port=47999\r\n\r\n",
			"RTSP/1.0 200 OK\r\nCSeq: 3\r\nTransport: server_port=48000\r\n\r\n",
		}
		for i, m := range msgs {
			_, _ = conn.Write(sealHostRTSPFrame(t, key, uint32(i+1), m))
		}
	}()

	dialer := &fakeDialer{
		tcpPorts: map[string]string{
			"100.64.0.50:48010": rtspServer.Addr().String(),
		},
	}

	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()

	proxy := &OutboundProxy{}
	ports, err := proxy.SelectTarget(ctx, dialer, "100.64.0.50", 47989)
	if err != nil {
		t.Fatalf("SelectTarget failed: %v", err)
	}
	defer proxy.Close()

	if err := proxy.SetRTSPKeyHex(keyHex); err != nil {
		t.Fatalf("SetRTSPKeyHex failed: %v", err)
	}

	client, err := net.DialTimeout("tcp4", fmt.Sprintf("127.0.0.1:%d", ports.RTSP), time.Second)
	if err != nil {
		t.Fatalf("dial local RTSP proxy: %v", err)
	}
	defer client.Close()

	if _, err := client.Write([]byte("SETUP")); err != nil {
		t.Fatalf("write SETUP: %v", err)
	}
	_ = client.SetReadDeadline(time.Now().Add(2 * time.Second))
	raw, err := io.ReadAll(client)
	if err != nil {
		t.Fatalf("read encrypted RTSP responses: %v", err)
	}
	gotFrames := unsealHostRTSPFrames(t, key, raw)
	wantFrames := []string{
		fmt.Sprintf("RTSP/1.0 200 OK\r\nCSeq: 1\r\nTransport: server_port=%d\r\n\r\n", ports.Video),
		fmt.Sprintf("RTSP/1.0 200 OK\r\nCSeq: 2\r\nTransport: server_port=%d\r\n\r\n", ports.Control),
		fmt.Sprintf("RTSP/1.0 200 OK\r\nCSeq: 3\r\nTransport: server_port=%d\r\n\r\n", ports.Audio),
	}
	if !slices.Equal(gotFrames, wantFrames) {
		t.Fatalf("encrypted RTSP rewrite mismatch:\ngot:  %#v\nwant: %#v", gotFrames, wantFrames)
	}
}

type realLoopbackDiscoveryServer struct {
	mu          sync.Mutex
	closedCount int
	discoveryLn net.Listener
	tcpAddrs    []string
}

func (s *realLoopbackDiscoveryServer) Listen(network, addr string) (net.Listener, error) {
	s.mu.Lock()
	s.tcpAddrs = append(s.tcpAddrs, addr)
	s.mu.Unlock()
	if addr == fmt.Sprintf(":%d", DiscoveryPort) {
		ln, err := net.Listen("tcp4", "127.0.0.1:0")
		if err != nil {
			return nil, err
		}
		s.mu.Lock()
		s.discoveryLn = ln
		s.mu.Unlock()
		return ln, nil
	}
	return &noopListener{mu: &s.mu, closed: &s.closedCount, ch: make(chan struct{})}, nil
}

func (s *realLoopbackDiscoveryServer) ListenPacket(network, addr string) (net.PacketConn, error) {
	return &noopPacketConn{mu: &s.mu, closed: &s.closedCount, ch: make(chan struct{})}, nil
}

type testDialerFunc func(ctx context.Context, network, address string) (net.Conn, error)

func (f testDialerFunc) Dial(ctx context.Context, network, address string) (net.Conn, error) {
	return f(ctx, network, address)
}

func TestPortProxyDiscoveryEndpointAndQuery(t *testing.T) {
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()

	srv := &realLoopbackDiscoveryServer{}
	proxy := &PortProxy{}
	if err := proxy.Start(ctx, srv, 48989, []string{"100.64.0.10"}); err != nil {
		t.Fatalf("Start failed: %v", err)
	}
	defer proxy.Close()

	srv.mu.Lock()
	discAddr := srv.discoveryLn.Addr().String()
	srv.mu.Unlock()

	dialer := testDialerFunc(func(ctx context.Context, network, address string) (net.Conn, error) {
		if address == fmt.Sprintf("100.64.0.10:%d", DiscoveryPort) {
			return net.DialTimeout("tcp4", discAddr, time.Second)
		}
		return nil, fmt.Errorf("unexpected dial %s", address)
	})

	port, err := QueryPeerBasePort(ctx, dialer, "100.64.0.10", time.Second)
	if err != nil {
		t.Fatalf("QueryPeerBasePort failed: %v", err)
	}
	if port != 48989 {
		t.Fatalf("QueryPeerBasePort = %d, want 48989", port)
	}

	// Colliding basePort (47985 -> HTTPS 47980 == DiscoveryPort) skips discovery cleanly without failing.
	srv2 := &realLoopbackDiscoveryServer{}
	if err := proxy.Start(ctx, srv2, 47985, []string{"100.64.0.10"}); err != nil {
		t.Fatalf("Start with colliding discovery port failed: %v", err)
	}
	srv2.mu.Lock()
	gotAddrs := append([]string(nil), srv2.tcpAddrs...)
	srv2.mu.Unlock()
	if !slices.Equal(gotAddrs, []string{":47980", ":47985", ":48006"}) {
		t.Fatalf("expected only 3 GameStream TCP listeners when colliding with DiscoveryPort, got %v", gotAddrs)
	}
	proxy.mu.Lock()
	hasDisc := proxy.discovery != nil
	proxy.mu.Unlock()
	if hasDisc {
		t.Fatalf("expected discovery server to be nil when basePort-5 == DiscoveryPort")
	}
}

func TestPortProxyConcurrentStartAndCloseNoRace(t *testing.T) {
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()

	proxy := &PortProxy{}
	var wg sync.WaitGroup
	for i := 0; i < 4; i++ {
		wg.Add(1)
		go func(idx int) {
			defer wg.Done()
			port := 48989 + idx*40
			for j := 0; j < 5; j++ {
				srv := &realLoopbackDiscoveryServer{}
				_ = proxy.Start(ctx, srv, port, []string{"100.64.0.10"})
				_ = proxy.Close()
			}
		}(i)
	}
	wg.Wait()
	_ = proxy.Close()
}

func TestExtractUniqueIDFromServerInfo(t *testing.T) {
	cases := []struct {
		name string
		xml  string
		want string
	}{
		{
			name: "standard sunshine serverinfo",
			xml:  `<?xml version="1.0" encoding="utf-8"?><root status_code="200"><hostname>StudioPC</hostname><uniqueid>ABCDEF12-3456-7890-ABCD-EF1234567890</uniqueid></root>`,
			want: "ABCDEF12-3456-7890-ABCD-EF1234567890",
		},
		{
			name: "non-ascii hostname before uniqueid preserves exact bytes and casing",
			xml:  `<root status_code="200"><hostname>我的台式机</hostname><UniqueID attr="1">  Host-Id-99  </UniqueID></root>`,
			want: "Host-Id-99",
		},
		{
			name: "skips similar tag prefix uniqueid2",
			xml:  `<root><uniqueid2>WRONG</uniqueid2><uniqueid>RIGHT-ID</uniqueid></root>`,
			want: "RIGHT-ID",
		},
		{
			name: "empty tag",
			xml:  `<root><uniqueid>   </uniqueid></root>`,
			want: "",
		},
		{
			name: "missing tag",
			xml:  `<root><hostname>PC</hostname></root>`,
			want: "",
		},
		{
			name: "control character rejected",
			xml:  "<root><uniqueid>abc\ndef</uniqueid></root>",
			want: "",
		},
		{
			name: "overlong uniqueId rejected",
			xml:  "<root><uniqueid>" + strings.Repeat("A", 129) + "</uniqueid></root>",
			want: "",
		},
	}

	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			if got := extractUniqueIDFromServerInfo([]byte(tc.xml)); got != tc.want {
				t.Fatalf("extractUniqueIDFromServerInfo = %q, want %q", got, tc.want)
			}
		})
	}
}

func TestLocalUniqueIDCacheTTLAndFallback(t *testing.T) {
	now := time.Date(2026, 1, 1, 0, 0, 0, 0, time.UTC)
	var calls atomic.Int32
	var returnID string
	var returnErr error

	cache := newLocalUniqueIDCache(47989, 30*time.Second, func(ctx context.Context, basePort int) (string, error) {
		calls.Add(1)
		return returnID, returnErr
	})
	cache.now = func() time.Time { return now }

	// When Sunshine is unavailable initially, returns empty without caching the failure.
	returnErr = errors.New("connection refused")
	if got := cache.Get(context.Background()); got != "" {
		t.Fatalf("expected empty uniqueId when unavailable, got %q", got)
	}
	if calls.Load() != 1 {
		t.Fatalf("expected 1 fetch call, got %d", calls.Load())
	}

	// Once Sunshine starts, next call immediately picks up uniqueId.
	returnErr = nil
	returnID = "  HOST-UID-001  "
	if got := cache.Get(context.Background()); got != "HOST-UID-001" {
		t.Fatalf("expected HOST-UID-001, got %q", got)
	}
	if calls.Load() != 2 {
		t.Fatalf("expected 2 fetch calls, got %d", calls.Load())
	}

	// Within TTL, cached value is returned without re-fetching.
	now = now.Add(10 * time.Second)
	returnID = "SHOULD-NOT-BE-READ"
	if got := cache.Get(context.Background()); got != "HOST-UID-001" {
		t.Fatalf("expected cached HOST-UID-001, got %q", got)
	}
	if calls.Load() != 2 {
		t.Fatalf("expected cache hit (2 calls), got %d", calls.Load())
	}

	// After TTL expires, fetches updated uniqueId.
	now = now.Add(25 * time.Second)
	returnID = "HOST-UID-002"
	if got := cache.Get(context.Background()); got != "HOST-UID-002" {
		t.Fatalf("expected refreshed HOST-UID-002, got %q", got)
	}
	if calls.Load() != 3 {
		t.Fatalf("expected 3 fetch calls after TTL expiry, got %d", calls.Load())
	}
}

func TestPortProxyDiscoveryAdvertisesUniqueIDFromLoopbackServerInfo(t *testing.T) {
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()

	// Bind a local mock Sunshine HTTP server on an ephemeral valid basePort.
	var mockLn net.Listener
	var basePort int
	for candidate := 49100; candidate < 49200; candidate++ {
		if containsPort([]int{candidate - 5, candidate, candidate + 21}, DiscoveryPort) {
			continue
		}
		ln, err := net.Listen("tcp4", fmt.Sprintf("127.0.0.1:%d", candidate))
		if err == nil {
			mockLn = ln
			basePort = candidate
			break
		}
	}
	if mockLn == nil {
		t.Fatalf("failed to bind local mock serverinfo port")
	}

	var serveEnabled atomic.Bool
	mockSrv := &http.Server{
		Handler: http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			if !serveEnabled.Load() || r.URL.Path != "/serverinfo" {
				w.WriteHeader(http.StatusServiceUnavailable)
				return
			}
			w.Header().Set("Content-Type", "application/xml")
			_, _ = io.WriteString(w, `<root status_code="200"><hostname>TestHost</hostname><uniqueid>SUNSHINE-UUID-ABC</uniqueid></root>`)
		}),
	}
	go func() { _ = mockSrv.Serve(mockLn) }()
	defer mockSrv.Close()

	srv := &realLoopbackDiscoveryServer{}
	proxy := &PortProxy{}
	if err := proxy.Start(ctx, srv, basePort, []string{"100.64.0.10"}); err != nil {
		t.Fatalf("Start failed: %v", err)
	}
	defer proxy.Close()

	srv.mu.Lock()
	discAddr := srv.discoveryLn.Addr().String()
	srv.mu.Unlock()

	dialer := testDialerFunc(func(ctx context.Context, network, address string) (net.Conn, error) {
		if address == fmt.Sprintf("100.64.0.10:%d", DiscoveryPort) {
			return net.DialTimeout("tcp4", discAddr, time.Second)
		}
		return nil, fmt.Errorf("unexpected dial %s", address)
	})

	// Before Sunshine is ready (503), discovery still succeeds with basePort and empty uniqueId.
	info1, err := QueryPeerDiscovery(ctx, dialer, "100.64.0.10", time.Second)
	if err != nil {
		t.Fatalf("QueryPeerDiscovery (unavailable serverinfo) failed: %v", err)
	}
	if info1.BasePort != basePort || info1.UniqueID != "" {
		t.Fatalf("got %+v, want BasePort=%d UniqueID=\"\"", info1, basePort)
	}

	// Once Sunshine serves /serverinfo, discovery includes uniqueId.
	serveEnabled.Store(true)
	info2, err := QueryPeerDiscovery(ctx, dialer, "100.64.0.10", time.Second)
	if err != nil {
		t.Fatalf("QueryPeerDiscovery (ready serverinfo) failed: %v", err)
	}
	if info2.BasePort != basePort || info2.UniqueID != "SUNSHINE-UUID-ABC" {
		t.Fatalf("got %+v, want BasePort=%d UniqueID=\"SUNSHINE-UUID-ABC\"", info2, basePort)
	}
}

func TestQueryPeerDiscoveryBackwardCompatibleWithLegacyJSON(t *testing.T) {
	ln, err := net.Listen("tcp4", "127.0.0.1:0")
	if err != nil {
		t.Fatalf("listen legacy discovery mock: %v", err)
	}
	defer ln.Close()

	go func() {
		conn, err := ln.Accept()
		if err != nil {
			return
		}
		defer conn.Close()
		buf := make([]byte, 256)
		_, _ = conn.Read(buf)
		_, _ = io.WriteString(conn, "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\n\r\n{\"basePort\":48989,\"version\":1}\n")
	}()

	dialer := testDialerFunc(func(ctx context.Context, network, address string) (net.Conn, error) {
		return net.DialTimeout("tcp4", ln.Addr().String(), time.Second)
	})

	info, err := QueryPeerDiscovery(context.Background(), dialer, "100.64.0.22", time.Second)
	if err != nil {
		t.Fatalf("QueryPeerDiscovery failed on legacy JSON: %v", err)
	}
	if info.BasePort != 48989 || info.UniqueID != "" {
		t.Fatalf("got %+v, want BasePort=48989 UniqueID=\"\"", info)
	}
}

func TestLocalUniqueIDCacheSingleFlightCoalescing(t *testing.T) {
	started := make(chan struct{})
	release := make(chan struct{})
	var calls atomic.Int32

	cache := newLocalUniqueIDCache(47989, 30*time.Second, func(ctx context.Context, basePort int) (string, error) {
		if calls.Add(1) == 1 {
			close(started)
		}
		<-release
		return "COALESCED-UID-1", nil
	})

	const concurrency = 12
	results := make([]string, concurrency)
	var wg sync.WaitGroup
	wg.Add(concurrency)
	for i := 0; i < concurrency; i++ {
		go func(idx int) {
			defer wg.Done()
			results[idx] = cache.Get(context.Background())
		}(i)
	}

	<-started
	// A cancelled waiter must return empty immediately without wedging the in-flight probe.
	cancelCtx, cancel := context.WithCancel(context.Background())
	cancel()
	if got := cache.Get(cancelCtx); got != "" {
		t.Fatalf("cancelled waiter got %q, want empty", got)
	}

	close(release)
	wg.Wait()

	if got := calls.Load(); got != 1 {
		t.Fatalf("fetch calls = %d, want 1", got)
	}
	for i, got := range results {
		if got != "COALESCED-UID-1" {
			t.Fatalf("caller %d got %q, want COALESCED-UID-1", i, got)
		}
	}

	// Panic safety: a panicking leader clears inFlight and unblocks waiters cleanly.
	panicStarted := make(chan struct{})
	panicRelease := make(chan struct{})
	var shouldPanic atomic.Bool
	shouldPanic.Store(true)
	panicCache := newLocalUniqueIDCache(47989, 30*time.Second, func(ctx context.Context, basePort int) (string, error) {
		if shouldPanic.Swap(false) {
			close(panicStarted)
			<-panicRelease
			panic("boom")
		}
		return "RECOVERED-UID", nil
	})

	var panicWG sync.WaitGroup
	panicWG.Add(2)
	go func() {
		defer panicWG.Done()
		defer func() { _ = recover() }()
		_ = panicCache.Get(context.Background())
	}()
	<-panicStarted
	waiterRes := make(chan string, 1)
	go func() {
		defer panicWG.Done()
		waiterRes <- panicCache.Get(context.Background())
	}()
	time.Sleep(15 * time.Millisecond)
	close(panicRelease)
	panicWG.Wait()

	if got := <-waiterRes; got != "" {
		t.Fatalf("waiter after leader panic got %q, want empty", got)
	}
	if got := panicCache.Get(context.Background()); got != "RECOVERED-UID" {
		t.Fatalf("subsequent Get after leader panic got %q, want RECOVERED-UID", got)
	}
}
