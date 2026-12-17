package main

import (
	"bufio"
	"bytes"
	"context"
	"crypto/aes"
	"crypto/cipher"
	"encoding/binary"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"log"
	"net"
	"net/http"
	"net/netip"
	"reflect"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"syscall"
	"time"
)

const (
	udpBufferSize       = 65536
	udpSocketBufferSize = 4 << 20 // 4 MiB
	defaultUDPIdle      = 120 * time.Second
	tcpDialTimeout      = 5 * time.Second
	outboundDialTimeout = 10 * time.Second
)

// PacketListener abstracts tsnet.Server.ListenPacket and Listen for testing.
type PacketListener interface {
	Listen(network, addr string) (net.Listener, error)
	ListenPacket(network, addr string) (net.PacketConn, error)
}

// Dialer abstracts tsnet.Server.Dial for unit testing and outbound forwarding.
type Dialer interface {
	Dial(ctx context.Context, network, address string) (net.Conn, error)
}

// TCPForwarder forwards inbound L4 TCP connections from a listener directly to 127.0.0.1:targetPort.
type TCPForwarder struct {
	listener   net.Listener
	targetPort int
	ctx        context.Context
	cancel     context.CancelFunc
	wg         sync.WaitGroup
}

// NewTCPForwarder starts accepting connections on listener and forwarding to loopback targetPort.
func NewTCPForwarder(parent context.Context, listener net.Listener, targetPort int) *TCPForwarder {
	ctx, cancel := context.WithCancel(parent)
	f := &TCPForwarder{
		listener:   listener,
		targetPort: targetPort,
		ctx:        ctx,
		cancel:     cancel,
	}
	f.wg.Add(1)
	go f.acceptLoop()
	return f
}

func (f *TCPForwarder) acceptLoop() {
	defer f.wg.Done()
	for {
		clientConn, err := f.listener.Accept()
		if err != nil {
			return
		}
		f.wg.Add(1)
		go func(src net.Conn) {
			defer f.wg.Done()
			f.handleConn(src)
		}(clientConn)
	}
}

func (f *TCPForwarder) handleConn(src net.Conn) {
	defer src.Close()
	if tcpConn, ok := src.(*net.TCPConn); ok {
		_ = tcpConn.SetNoDelay(true)
	}

	dialer := net.Dialer{Timeout: tcpDialTimeout}
	dst, err := dialer.DialContext(f.ctx, "tcp4", fmt.Sprintf("127.0.0.1:%d", f.targetPort))
	if err != nil {
		return
	}
	defer dst.Close()
	if tcpConn, ok := dst.(*net.TCPConn); ok {
		_ = tcpConn.SetNoDelay(true)
	}

	relayTCP(f.ctx, src, dst)
}

func relayTCP(ctx context.Context, src, dst net.Conn) {
	relayTCPWithServerCopy(ctx, src, dst, nil)
}

func relayTCPWithServerCopy(
	ctx context.Context,
	src, dst net.Conn,
	serverToClientCopy func(dst io.Writer, src io.Reader) (int64, error),
) {
	done := make(chan struct{}, 2)
	stopWatch := make(chan struct{})
	go func() {
		select {
		case <-ctx.Done():
			_ = src.Close()
			_ = dst.Close()
		case <-stopWatch:
		}
	}()
	go func() {
		_, _ = io.Copy(dst, src)
		closeWrite(dst)
		done <- struct{}{}
	}()
	go func() {
		if serverToClientCopy != nil {
			_, _ = serverToClientCopy(src, dst)
		} else {
			_, _ = io.Copy(src, dst)
		}
		closeWrite(src)
		done <- struct{}{}
	}()
	<-done
	<-done
	close(stopWatch)
}

const (
	rtspServerPortPrefix    = "server_port="
	encryptedRTSPBit uint32 = 0x80000000
	encryptedRTSPHeaderSize = 24
	maxEncryptedRTSPSize    = 1024 * 1024
)

func buildEncryptedRTSPIV(seq uint32, source byte) [12]byte {
	var iv [12]byte
	binary.LittleEndian.PutUint32(iv[0:4], seq)
	iv[10] = source // 'H' for host->client, 'C' for client->host
	iv[11] = 'R'    // RTSP stream
	return iv
}

func rewriteRTSPServerPortsBytes(data []byte, portMap map[int]int) []byte {
	if len(portMap) == 0 || len(data) == 0 {
		return data
	}
	var out bytes.Buffer
	out.Grow(len(data))
	_, _ = copyWithRTSPServerPortRewrite(&out, bytes.NewReader(data), portMap)
	return out.Bytes()
}

// copyWithRTSPServerPortRewriteOrEncrypted handles both plaintext rtsp:// and
// AES-128-GCM encrypted rtspenc:// host->client RTSP streams. When a 16-byte key
// is active and the stream begins with an encrypted RTSP frame (MSB set on
// typeAndLength), each frame is decrypted, its server_port= tokens rewritten,
// and re-encrypted with the original sequence number and updated payload length.
func copyWithRTSPServerPortRewriteOrEncrypted(
	dst io.Writer,
	src io.Reader,
	portMap map[int]int,
	getKey func() []byte,
) (int64, error) {
	if len(portMap) == 0 {
		return io.Copy(dst, src)
	}
	var key []byte
	if getKey != nil {
		key = getKey()
	}
	if len(key) != 16 {
		return copyWithRTSPServerPortRewrite(dst, src, portMap)
	}

	br := bufio.NewReaderSize(src, 32*1024)
	peek, err := br.Peek(1)
	if err != nil {
		if errors.Is(err, io.EOF) {
			return 0, nil
		}
		return 0, err
	}
	// Plaintext RTSP responses begin with ASCII (MSB 0); encrypted frames set 0x80000000 (MSB 1).
	if peek[0]&0x80 == 0 {
		return copyWithRTSPServerPortRewrite(dst, br, portMap)
	}

	block, err := aes.NewCipher(key)
	if err != nil {
		return 0, err
	}
	gcm, err := cipher.NewGCM(block)
	if err != nil {
		return 0, err
	}

	var written int64
	writeAll := func(b []byte) error {
		if len(b) == 0 {
			return nil
		}
		n, err := dst.Write(b)
		written += int64(n)
		if err != nil {
			return err
		}
		if n != len(b) {
			return io.ErrShortWrite
		}
		return nil
	}

	for {
		var hdr [encryptedRTSPHeaderSize]byte
		if _, err := io.ReadFull(br, hdr[:]); err != nil {
			if errors.Is(err, io.EOF) {
				return written, nil
			}
			return written, err
		}

		typeAndLen := binary.BigEndian.Uint32(hdr[0:4])
		if typeAndLen&encryptedRTSPBit == 0 {
			return written, errors.New("unexpected unencrypted frame in encrypted RTSP stream")
		}
		payloadLen := typeAndLen &^ encryptedRTSPBit
		if payloadLen > maxEncryptedRTSPSize {
			return written, fmt.Errorf("encrypted RTSP payload length %d exceeds limit %d", payloadLen, maxEncryptedRTSPSize)
		}
		seq := binary.BigEndian.Uint32(hdr[4:8])
		tag := hdr[8:24]

		ciphertext := make([]byte, payloadLen)
		if _, err := io.ReadFull(br, ciphertext); err != nil {
			return written, err
		}

		iv := buildEncryptedRTSPIV(seq, 'H')
		combined := make([]byte, int(payloadLen)+len(tag))
		copy(combined, ciphertext)
		copy(combined[payloadLen:], tag)

		plaintext, err := gcm.Open(nil, iv[:], combined, nil)
		if err != nil {
			return written, fmt.Errorf("decrypt RTSP frame seq=%d: %w", seq, err)
		}

		rewritten := rewriteRTSPServerPortsBytes(plaintext, portMap)
		if bytes.Equal(rewritten, plaintext) {
			if err := writeAll(hdr[:]); err != nil {
				return written, err
			}
			if err := writeAll(ciphertext); err != nil {
				return written, err
			}
			continue
		}

		sealed := gcm.Seal(nil, iv[:], rewritten, nil)
		newLen := len(rewritten)
		newCiphertext := sealed[:newLen]
		newTag := sealed[newLen:]

		var outHdr [encryptedRTSPHeaderSize]byte
		binary.BigEndian.PutUint32(outHdr[0:4], encryptedRTSPBit|uint32(newLen))
		binary.BigEndian.PutUint32(outHdr[4:8], seq)
		copy(outHdr[8:24], newTag)

		if err := writeAll(outHdr[:]); err != nil {
			return written, err
		}
		if err := writeAll(newCiphertext); err != nil {
			return written, err
		}
	}
}

func longestPrefixMatchSuffix(data []byte, prefix string) int {
	maxLen := len(prefix) - 1
	if len(data) < maxLen {
		maxLen = len(data)
	}
	for n := maxLen; n > 0; n-- {
		match := true
		offset := len(data) - n
		for i := 0; i < n; i++ {
			if data[offset+i] != prefix[i] {
				match = false
				break
			}
		}
		if match {
			return n
		}
	}
	return 0
}

// copyWithRTSPServerPortRewrite copies an RTSP server->client byte stream from src to dst,
// rewriting matching "server_port=<remotePort>" tokens to their local loopback proxy ports
// safely across arbitrary TCP chunk boundaries.
func copyWithRTSPServerPortRewrite(dst io.Writer, src io.Reader, portMap map[int]int) (int64, error) {
	if len(portMap) == 0 {
		return io.Copy(dst, src)
	}

	var written int64
	writeOut := func(b []byte) error {
		if len(b) == 0 {
			return nil
		}
		n, err := dst.Write(b)
		written += int64(n)
		if err != nil {
			return err
		}
		if n != len(b) {
			return io.ErrShortWrite
		}
		return nil
	}

	prefixBytes := []byte(rtspServerPortPrefix)
	buf := make([]byte, 32*1024)
	var pending []byte

	process := func(eof bool) error {
		for len(pending) > 0 {
			idx := indexBytes(pending, prefixBytes)
			if idx < 0 {
				keep := 0
				if !eof {
					keep = longestPrefixMatchSuffix(pending, rtspServerPortPrefix)
				}
				flushLen := len(pending) - keep
				if err := writeOut(pending[:flushLen]); err != nil {
					return err
				}
				if keep > 0 {
					copy(pending[:keep], pending[flushLen:])
					pending = pending[:keep]
				} else {
					pending = pending[:0]
				}
				return nil
			}

			if idx > 0 {
				if err := writeOut(pending[:idx]); err != nil {
					return err
				}
				pending = pending[idx:]
			}

			rest := pending[len(prefixBytes):]
			d := 0
			for d < len(rest) && rest[d] >= '0' && rest[d] <= '9' {
				d++
			}
			// Wait for more bytes if the port digits may still be incomplete at chunk end.
			if d == len(rest) && !eof && d <= 5 {
				// Compact to avoid unbounded backing-array growth across chunks.
				compacted := make([]byte, len(pending))
				copy(compacted, pending)
				pending = compacted
				return nil
			}

			tokenLen := len(prefixBytes) + d
			rewritten := false
			if d >= 1 && d <= 5 {
				if remotePort, err := strconv.Atoi(string(rest[:d])); err == nil {
					if localPort, ok := portMap[remotePort]; ok {
						replacement := rtspServerPortPrefix + strconv.Itoa(localPort)
						if err := writeOut([]byte(replacement)); err != nil {
							return err
						}
						rewritten = true
					}
				}
			}
			if !rewritten {
				if err := writeOut(pending[:tokenLen]); err != nil {
					return err
				}
			}
			pending = pending[tokenLen:]
		}
		return nil
	}

	for {
		n, readErr := src.Read(buf)
		if n > 0 {
			pending = append(pending, buf[:n]...)
			if err := process(false); err != nil {
				return written, err
			}
		}
		if readErr != nil {
			if errors.Is(readErr, io.EOF) {
				if err := process(true); err != nil {
					return written, err
				}
				return written, nil
			}
			_ = process(true)
			return written, readErr
		}
	}
}

func indexBytes(haystack, needle []byte) int {
	if len(needle) == 0 {
		return 0
	}
	if len(needle) > len(haystack) {
		return -1
	}
	first := needle[0]
	limit := len(haystack) - len(needle)
	for i := 0; i <= limit; i++ {
		if haystack[i] != first {
			continue
		}
		match := true
		for j := 1; j < len(needle); j++ {
			if haystack[i+j] != needle[j] {
				match = false
				break
			}
		}
		if match {
			return i
		}
	}
	return -1
}

func closeWrite(conn net.Conn) {
	if cw, ok := conn.(interface{ CloseWrite() error }); ok {
		if err := cw.CloseWrite(); err == nil {
			return
		}
	}
	_ = conn.Close()
}

// Close stops accepting new connections and waits for active transfers to exit.
func (f *TCPForwarder) Close() error {
	f.cancel()
	err := f.listener.Close()
	f.wg.Wait()
	return err
}

var monotonicEpoch = time.Now()

func monotonicStamp(now time.Time) int64 {
	return int64(now.Sub(monotonicEpoch)) + 1
}

func monotonicSince(now time.Time, stamp int64) time.Duration {
	if stamp == 0 {
		return 0
	}
	return now.Sub(monotonicEpoch) - time.Duration(stamp-1)
}

type udpSession struct {
	key        string
	remoteAddr net.Addr
	localConn  *net.UDPConn
	lastActive atomic.Int64
}

func (s *udpSession) touch(now time.Time) {
	s.lastActive.Store(monotonicStamp(now))
}

func (s *udpSession) idleFor(now time.Time) time.Duration {
	return monotonicSince(now, s.lastActive.Load())
}

// UDPForwarder relays datagrams between remote Tailscale peers and per-client loopback UDP sockets.
type UDPForwarder struct {
	packetConn  net.PacketConn
	targetAddr  *net.UDPAddr
	idleTimeout time.Duration
	ctx         context.Context
	cancel      context.CancelFunc

	mu       sync.Mutex
	sessions map[string]*udpSession
	wg       sync.WaitGroup
}

// NewUDPForwarder binds a PacketConn to 127.0.0.1:targetPort with per-remote-address loopback sockets.
func NewUDPForwarder(parent context.Context, packetConn net.PacketConn, targetPort int, idleTimeout time.Duration) *UDPForwarder {
	if idleTimeout <= 0 {
		idleTimeout = defaultUDPIdle
	}
	logNetstackUDPBufTuning("inbound", packetConn, udpSocketBufferSize)
	ctx, cancel := context.WithCancel(parent)
	f := &UDPForwarder{
		packetConn:  packetConn,
		targetAddr:  &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1), Port: targetPort},
		idleTimeout: idleTimeout,
		ctx:         ctx,
		cancel:      cancel,
		sessions:    make(map[string]*udpSession),
	}
	f.wg.Add(2)
	go f.readLoop()
	go f.reapLoop()
	return f
}

func (f *UDPForwarder) readLoop() {
	defer f.wg.Done()
	buf := make([]byte, udpBufferSize)
	for {
		n, remoteAddr, err := f.packetConn.ReadFrom(buf)
		if err != nil {
			return
		}
		sess, err := f.getOrCreateSession(remoteAddr)
		if err == nil && n > 0 {
			sess.touch(time.Now())
			_, _ = sess.localConn.Write(buf[:n])
		}
	}
}

func (f *UDPForwarder) getOrCreateSession(remoteAddr net.Addr) (*udpSession, error) {
	key := remoteAddr.String()
	f.mu.Lock()
	if existing, ok := f.sessions[key]; ok {
		f.mu.Unlock()
		return existing, nil
	}
	if f.ctx.Err() != nil {
		f.mu.Unlock()
		return nil, f.ctx.Err()
	}
	localConn, err := net.DialUDP("udp4", nil, f.targetAddr)
	if err != nil {
		f.mu.Unlock()
		return nil, err
	}
	_ = localConn.SetReadBuffer(udpSocketBufferSize)
	_ = localConn.SetWriteBuffer(udpSocketBufferSize)
	disableUDPConnReset(localConn)

	sess := &udpSession{
		key:        key,
		remoteAddr: remoteAddr,
		localConn:  localConn,
	}
	sess.touch(time.Now())
	f.sessions[key] = sess
	f.wg.Add(1)
	go f.replyLoop(sess)
	f.mu.Unlock()
	return sess, nil
}

func (f *UDPForwarder) replyLoop(sess *udpSession) {
	defer f.wg.Done()
	defer f.removeSession(sess)
	buf := make([]byte, udpBufferSize)
	for {
		n, err := sess.localConn.Read(buf)
		if err != nil {
			return
		}
		if n > 0 {
			sess.touch(time.Now())
			_, _ = f.packetConn.WriteTo(buf[:n], sess.remoteAddr)
		}
	}
}

func (f *UDPForwarder) removeSession(sess *udpSession) {
	_ = sess.localConn.Close()
	f.mu.Lock()
	if cur, ok := f.sessions[sess.key]; ok && cur == sess {
		delete(f.sessions, sess.key)
	}
	f.mu.Unlock()
}

func (f *UDPForwarder) reapLoop() {
	defer f.wg.Done()
	interval := f.idleTimeout / 2
	if interval < 25*time.Millisecond {
		interval = 25 * time.Millisecond
	}
	ticker := time.NewTicker(interval)
	defer ticker.Stop()
	for {
		select {
		case <-f.ctx.Done():
			return
		case now := <-ticker.C:
			var stale []*udpSession
			f.mu.Lock()
			for _, sess := range f.sessions {
				if sess.idleFor(now) > f.idleTimeout {
					stale = append(stale, sess)
				}
			}
			f.mu.Unlock()
			for _, sess := range stale {
				_ = sess.localConn.Close()
			}
		}
	}
}

// Close closes the packet listener and all active per-client UDP sessions.
func (f *UDPForwarder) Close() error {
	f.cancel()
	err := f.packetConn.Close()
	f.mu.Lock()
	for _, sess := range f.sessions {
		_ = sess.localConn.Close()
	}
	f.mu.Unlock()
	f.wg.Wait()
	return err
}

// PortProxy binds and manages all inbound whitelisted GameStream TCP/UDP forwarders
// plus an optional Tailnet-only discovery endpoint advertising the active basePort.
type PortProxy struct {
	mu        sync.Mutex
	boundKey  string
	tcps      []*TCPForwarder
	udps      []*UDPForwarder
	discovery *http.Server
	discDone  chan struct{}
}

type hostDiscoveryInfo struct {
	BasePort int    `json:"basePort"`
	Version  int    `json:"version"`
	UniqueID string `json:"uniqueId,omitempty"`
}

// PeerDiscoveryInfo holds the metadata advertised by a SideLantern host on DiscoveryPort (47980).
type PeerDiscoveryInfo struct {
	BasePort int
	UniqueID string
}

const (
	serverInfoFetchTimeout = 500 * time.Millisecond
	maxServerInfoBodyBytes = 64 * 1024
	uniqueIDCacheTTL       = 30 * time.Second
	maxUniqueIDLength      = 128
)

var localServerInfoHTTPClient = &http.Client{
	Transport: &http.Transport{
		DisableKeepAlives: true,
		DialContext: (&net.Dialer{
			Timeout: serverInfoFetchTimeout,
		}).DialContext,
	},
}

func sanitizeUniqueID(raw string) string {
	trimmed := strings.TrimSpace(raw)
	if trimmed == "" || len(trimmed) > maxUniqueIDLength {
		return ""
	}
	for i := 0; i < len(trimmed); i++ {
		b := trimmed[i]
		if b < 0x20 || b == 0x7f {
			return ""
		}
	}
	return trimmed
}

// asciiToLower converts ASCII uppercase bytes to lowercase while keeping all other
// bytes untouched so byte offsets remain 1:1 with the input string.
func asciiToLower(s string) string {
	b := []byte(s)
	for i, c := range b {
		if c >= 'A' && c <= 'Z' {
			b[i] = c + ('a' - 'A')
		}
	}
	return string(b)
}

func extractUniqueIDFromServerInfo(body []byte) string {
	if len(body) == 0 {
		return ""
	}
	text := string(body)
	lower := asciiToLower(text)
	const openTag = "<uniqueid"
	const closeTag = "</uniqueid>"

	searchFrom := 0
	for {
		rel := strings.Index(lower[searchFrom:], openTag)
		if rel < 0 {
			return ""
		}
		start := searchFrom + rel
		afterTag := start + len(openTag)
		if afterTag >= len(lower) {
			return ""
		}
		nextCh := lower[afterTag]
		if nextCh != '>' && nextCh != ' ' && nextCh != '\t' && nextCh != '\r' && nextCh != '\n' {
			searchFrom = afterTag
			continue
		}
		openEndRel := strings.IndexByte(lower[afterTag:], '>')
		if openEndRel < 0 {
			return ""
		}
		valStart := afterTag + openEndRel + 1
		closeRel := strings.Index(lower[valStart:], closeTag)
		if closeRel < 0 {
			return ""
		}
		return sanitizeUniqueID(text[valStart : valStart+closeRel])
	}
}

func fetchLocalServerUniqueID(parent context.Context, basePort int) (string, error) {
	reqCtx, cancel := context.WithTimeout(parent, serverInfoFetchTimeout)
	defer cancel()
	url := fmt.Sprintf("http://127.0.0.1:%d/serverinfo", basePort)
	req, err := http.NewRequestWithContext(reqCtx, http.MethodGet, url, nil)
	if err != nil {
		return "", err
	}
	resp, err := localServerInfoHTTPClient.Do(req)
	if err != nil {
		return "", err
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		return "", fmt.Errorf("serverinfo status %d", resp.StatusCode)
	}
	body, err := io.ReadAll(io.LimitReader(resp.Body, maxServerInfoBodyBytes))
	if err != nil {
		return "", err
	}
	return extractUniqueIDFromServerInfo(body), nil
}

type uniqueIDCall struct {
	done chan struct{}
	id   string
}

type localUniqueIDCache struct {
	mu        sync.Mutex
	basePort  int
	ttl       time.Duration
	now       func() time.Time
	fetch     func(ctx context.Context, basePort int) (string, error)
	cachedID  string
	fetchedAt time.Time
	inFlight  *uniqueIDCall
}

func newLocalUniqueIDCache(
	basePort int,
	ttl time.Duration,
	fetch func(ctx context.Context, basePort int) (string, error),
) *localUniqueIDCache {
	if ttl <= 0 {
		ttl = uniqueIDCacheTTL
	}
	if fetch == nil {
		fetch = fetchLocalServerUniqueID
	}
	return &localUniqueIDCache{
		basePort: basePort,
		ttl:      ttl,
		now:      time.Now,
		fetch:    fetch,
	}
}

func (c *localUniqueIDCache) Get(ctx context.Context) string {
	now := c.now()
	c.mu.Lock()
	if c.cachedID != "" && now.Sub(c.fetchedAt) < c.ttl {
		id := c.cachedID
		c.mu.Unlock()
		return id
	}
	if call := c.inFlight; call != nil {
		c.mu.Unlock()
		select {
		case <-call.done:
			return call.id
		case <-ctx.Done():
			return ""
		}
	}
	call := &uniqueIDCall{done: make(chan struct{})}
	c.inFlight = call
	c.mu.Unlock()

	var id string
	defer func() {
		c.mu.Lock()
		if id != "" {
			c.cachedID = id
			c.fetchedAt = c.now()
		}
		call.id = id
		if c.inFlight == call {
			c.inFlight = nil
		}
		c.mu.Unlock()
		close(call.done)
	}()

	raw, err := c.fetch(ctx, c.basePort)
	if err == nil {
		id = sanitizeUniqueID(raw)
	}
	return id
}

func containsPort(ports []int, target int) bool {
	for _, p := range ports {
		if p == target {
			return true
		}
	}
	return false
}

func normalizeBindIPs(raw []string) ([]string, error) {
	var v4 []string
	var v6 []string
	seen := make(map[string]struct{}, len(raw))
	for _, s := range raw {
		addr, err := netip.ParseAddr(strings.TrimSpace(s))
		if err != nil || !addr.IsValid() || addr.IsUnspecified() {
			continue
		}
		canonical := addr.String()
		if _, exists := seen[canonical]; exists {
			continue
		}
		seen[canonical] = struct{}{}
		if addr.Is4() {
			v4 = append(v4, canonical)
		} else {
			v6 = append(v6, canonical)
		}
	}
	ordered := append(v4, v6...)
	if len(ordered) == 0 {
		return nil, errors.New("tailscale node has no valid IP address to bind UDP listeners")
	}
	return ordered, nil
}

// Start binds all GameStream ports on srv and forwards them to 127.0.0.1.
func (p *PortProxy) Start(ctx context.Context, srv PacketListener, basePort int, bindIPs []string) error {
	spec, err := AllowedPorts(basePort)
	if err != nil {
		return err
	}
	ips, err := normalizeBindIPs(bindIPs)
	if err != nil {
		return err
	}
	key := fmt.Sprintf("%d|%s", basePort, strings.Join(ips, ","))

	p.mu.Lock()
	defer p.mu.Unlock()
	if p.boundKey == key && (len(p.tcps) > 0 || len(p.udps) > 0) {
		return nil
	}

	cleanup := func() {
		if p.discovery != nil {
			disc := p.discovery
			done := p.discDone
			p.discovery = nil
			p.discDone = nil
			_ = disc.Close()
			if done != nil {
				<-done
			}
		}
		for _, f := range p.tcps {
			_ = f.Close()
		}
		for _, f := range p.udps {
			_ = f.Close()
		}
		p.tcps = nil
		p.udps = nil
		p.boundKey = ""
	}
	if len(p.tcps) > 0 || len(p.udps) > 0 || p.discovery != nil {
		cleanup()
	}

	for _, port := range spec.TCP {
		ln, err := srv.Listen("tcp", fmt.Sprintf(":%d", port))
		if err != nil {
			cleanup()
			return fmt.Errorf("listen tcp:%d: %w", port, err)
		}
		p.tcps = append(p.tcps, NewTCPForwarder(ctx, ln, port))
	}

	for _, port := range spec.UDP {
		boundForPort := 0
		var lastErr error
		for i, ip := range ips {
			addr := net.JoinHostPort(ip, strconv.Itoa(port))
			pc, err := srv.ListenPacket("udp", addr)
			if err != nil {
				lastErr = err
				if i > 0 && boundForPort > 0 {
					log.Printf("tsnet secondary UDP listen skipped (%s): %v", addr, err)
					continue
				}
				cleanup()
				return fmt.Errorf("listen udp:%s: %w", addr, err)
			}
			p.udps = append(p.udps, NewUDPForwarder(ctx, pc, port, defaultUDPIdle))
			boundForPort++
		}
		if boundForPort == 0 && lastErr != nil {
			cleanup()
			return fmt.Errorf("listen udp:%d: %w", port, lastErr)
		}
	}

	if !containsPort(spec.TCP, DiscoveryPort) {
		if discLn, err := srv.Listen("tcp", fmt.Sprintf(":%d", DiscoveryPort)); err == nil {
			uidCache := newLocalUniqueIDCache(basePort, uniqueIDCacheTTL, nil)
			mux := http.NewServeMux()
			mux.HandleFunc("/", func(w http.ResponseWriter, r *http.Request) {
				if r.Method != http.MethodGet && r.Method != http.MethodHead {
					w.WriteHeader(http.StatusMethodNotAllowed)
					return
				}
				payload, _ := json.Marshal(hostDiscoveryInfo{
					BasePort: basePort,
					Version:  1,
					UniqueID: uidCache.Get(r.Context()),
				})
				payload = append(payload, '\n')
				w.Header().Set("Content-Type", "application/json")
				w.Header().Set("Cache-Control", "no-store")
				w.WriteHeader(http.StatusOK)
				if r.Method == http.MethodGet {
					_, _ = w.Write(payload)
				}
			})
			discSrv := &http.Server{
				Handler:           mux,
				ReadHeaderTimeout: 2 * time.Second,
				WriteTimeout:      2 * time.Second,
				IdleTimeout:       2 * time.Second,
			}
			done := make(chan struct{})
			p.discovery = discSrv
			p.discDone = done
			go func() {
				defer close(done)
				_ = discSrv.Serve(discLn)
			}()
		} else {
			log.Printf("tsnet discovery port %d listen skipped: %v", DiscoveryPort, err)
		}
	}

	p.boundKey = key
	return nil
}

// Active reports whether inbound hosting listeners are currently bound.
func (p *PortProxy) Active() bool {
	p.mu.Lock()
	defer p.mu.Unlock()
	return len(p.tcps) > 0 || len(p.udps) > 0
}

// Close closes every active inbound TCP and UDP forwarder.
func (p *PortProxy) Close() error {
	p.mu.Lock()
	tcps := p.tcps
	udps := p.udps
	disc := p.discovery
	discDone := p.discDone
	p.tcps = nil
	p.udps = nil
	p.discovery = nil
	p.discDone = nil
	p.boundKey = ""
	p.mu.Unlock()

	var errs []error
	if disc != nil {
		if err := disc.Close(); err != nil {
			errs = append(errs, err)
		}
		if discDone != nil {
			<-discDone
		}
	}
	for _, f := range tcps {
		if err := f.Close(); err != nil {
			errs = append(errs, err)
		}
	}
	for _, f := range udps {
		if err := f.Close(); err != nil {
			errs = append(errs, err)
		}
	}
	return errors.Join(errs...)
}

// OutboundTCPForwarder accepts loopback TCP connections on 127.0.0.1 and dials targetAddr via Dialer.
type OutboundTCPForwarder struct {
	listener           net.Listener
	dialer             Dialer
	network            string
	targetAddr         string
	serverToClientCopy func(dst io.Writer, src io.Reader) (int64, error)
	ctx                context.Context
	cancel             context.CancelFunc
	alive              atomic.Bool
	wg                 sync.WaitGroup
}

// NewOutboundTCPForwarder starts accepting TCP connections on listener and forwarding to targetAddr.
func NewOutboundTCPForwarder(parent context.Context, listener net.Listener, dialer Dialer, network, targetAddr string) *OutboundTCPForwarder {
	return newOutboundTCPForwarder(parent, listener, dialer, network, targetAddr, nil)
}

// NewOutboundRTSPForwarder starts an outbound TCP forwarder that rewrites RTSP SETUP
// server_port=<remotePort> responses (plaintext or AES-128-GCM encrypted) to the bound
// local loopback UDP proxy ports.
func NewOutboundRTSPForwarder(
	parent context.Context,
	listener net.Listener,
	dialer Dialer,
	network, targetAddr string,
	rtspServerPortMap map[int]int,
	getRTSPKey func() []byte,
) *OutboundTCPForwarder {
	portMapCopy := make(map[int]int, len(rtspServerPortMap))
	for k, v := range rtspServerPortMap {
		portMapCopy[k] = v
	}
	var copyFn func(dst io.Writer, src io.Reader) (int64, error)
	if len(portMapCopy) > 0 {
		copyFn = func(dst io.Writer, src io.Reader) (int64, error) {
			return copyWithRTSPServerPortRewriteOrEncrypted(dst, src, portMapCopy, getRTSPKey)
		}
	}
	return newOutboundTCPForwarder(parent, listener, dialer, network, targetAddr, copyFn)
}

func newOutboundTCPForwarder(
	parent context.Context,
	listener net.Listener,
	dialer Dialer,
	network, targetAddr string,
	serverToClientCopy func(dst io.Writer, src io.Reader) (int64, error),
) *OutboundTCPForwarder {
	if network == "" {
		network = "tcp4"
	}
	ctx, cancel := context.WithCancel(parent)
	f := &OutboundTCPForwarder{
		listener:           listener,
		dialer:             dialer,
		network:            network,
		targetAddr:         targetAddr,
		serverToClientCopy: serverToClientCopy,
		ctx:                ctx,
		cancel:             cancel,
	}
	f.alive.Store(true)
	f.wg.Add(1)
	go f.acceptLoop()
	return f
}

// Port returns the bound local TCP port.
func (f *OutboundTCPForwarder) Port() int {
	if addr, ok := f.listener.Addr().(*net.TCPAddr); ok {
		return addr.Port
	}
	return 0
}

// IsAlive reports whether the listener accept loop is still running.
func (f *OutboundTCPForwarder) IsAlive() bool {
	return f.alive.Load()
}

func (f *OutboundTCPForwarder) acceptLoop() {
	defer f.wg.Done()
	defer f.alive.Store(false)
	for {
		src, err := f.listener.Accept()
		if err != nil {
			f.alive.Store(false)
			return
		}
		f.wg.Add(1)
		go func(c net.Conn) {
			defer f.wg.Done()
			f.handleConn(c)
		}(src)
	}
}

func (f *OutboundTCPForwarder) handleConn(src net.Conn) {
	defer src.Close()
	if tcpConn, ok := src.(*net.TCPConn); ok {
		_ = tcpConn.SetNoDelay(true)
	}

	dialCtx, cancel := context.WithTimeout(f.ctx, outboundDialTimeout)
	dst, err := f.dialer.Dial(dialCtx, f.network, f.targetAddr)
	cancel()
	if err != nil {
		return
	}
	defer dst.Close()
	if tcpConn, ok := dst.(*net.TCPConn); ok {
		_ = tcpConn.SetNoDelay(true)
	}

	relayTCPWithServerCopy(f.ctx, src, dst, f.serverToClientCopy)
}

// Close stops accepting connections and waits for active relays to exit.
func (f *OutboundTCPForwarder) Close() error {
	f.alive.Store(false)
	f.cancel()
	err := f.listener.Close()
	f.wg.Wait()
	return err
}

type outboundUDPSession struct {
	key        string
	clientAddr *net.UDPAddr
	remoteConn net.Conn
	lastActive atomic.Int64
}

func (s *outboundUDPSession) touch(now time.Time) {
	s.lastActive.Store(monotonicStamp(now))
}

func (s *outboundUDPSession) idleFor(now time.Time) time.Duration {
	return monotonicSince(now, s.lastActive.Load())
}

// OutboundUDPForwarder relays UDP datagrams between 127.0.0.1 and a remote Tailscale peer via Dialer.
type OutboundUDPForwarder struct {
	localConn   *net.UDPConn
	dialer      Dialer
	network     string
	targetAddr  string
	idleTimeout time.Duration
	ctx         context.Context
	cancel      context.CancelFunc
	alive       atomic.Bool

	mu       sync.Mutex
	sessions map[string]*outboundUDPSession
	wg       sync.WaitGroup
}

// NewOutboundUDPForwarder binds a local UDP socket and forwards per-client sessions to targetAddr.
func NewOutboundUDPForwarder(
	parent context.Context,
	localConn *net.UDPConn,
	dialer Dialer,
	network string,
	targetAddr string,
	idleTimeout time.Duration,
) *OutboundUDPForwarder {
	if network == "" {
		network = "udp4"
	}
	if idleTimeout <= 0 {
		idleTimeout = defaultUDPIdle
	}
	_ = localConn.SetReadBuffer(udpSocketBufferSize)
	_ = localConn.SetWriteBuffer(udpSocketBufferSize)
	disableUDPConnReset(localConn)

	ctx, cancel := context.WithCancel(parent)
	f := &OutboundUDPForwarder{
		localConn:   localConn,
		dialer:      dialer,
		network:     network,
		targetAddr:  targetAddr,
		idleTimeout: idleTimeout,
		ctx:         ctx,
		cancel:      cancel,
		sessions:    make(map[string]*outboundUDPSession),
	}
	f.alive.Store(true)
	f.wg.Add(2)
	go f.readLoop()
	go f.reapLoop()
	return f
}

// Port returns the bound local UDP port.
func (f *OutboundUDPForwarder) Port() int {
	if addr, ok := f.localConn.LocalAddr().(*net.UDPAddr); ok {
		return addr.Port
	}
	return 0
}

// IsAlive reports whether the UDP read loop is still running.
func (f *OutboundUDPForwarder) IsAlive() bool {
	return f.alive.Load()
}

func (f *OutboundUDPForwarder) readLoop() {
	defer f.wg.Done()
	defer f.alive.Store(false)
	buf := make([]byte, udpBufferSize)
	for {
		n, clientAddr, err := f.localConn.ReadFromUDP(buf)
		if err != nil {
			if f.ctx.Err() != nil || errors.Is(err, net.ErrClosed) {
				f.alive.Store(false)
				return
			}
			// Ignore transient per-packet socket errors (e.g. Windows WSAECONNRESET) while active.
			continue
		}
		sess, err := f.getOrCreateSession(clientAddr)
		if err == nil && n > 0 {
			sess.touch(time.Now())
			_, _ = sess.remoteConn.Write(buf[:n])
		}
	}
}

func (f *OutboundUDPForwarder) getOrCreateSession(clientAddr *net.UDPAddr) (*outboundUDPSession, error) {
	key := clientAddr.String()
	f.mu.Lock()
	if existing, ok := f.sessions[key]; ok {
		f.mu.Unlock()
		return existing, nil
	}
	if f.ctx.Err() != nil {
		f.mu.Unlock()
		return nil, f.ctx.Err()
	}
	f.mu.Unlock()

	dialCtx, cancel := context.WithTimeout(f.ctx, outboundDialTimeout)
	remoteConn, err := f.dialer.Dial(dialCtx, f.network, f.targetAddr)
	cancel()
	if err != nil {
		return nil, err
	}
	logNetstackUDPBufTuning("outbound", remoteConn, udpSocketBufferSize)

	f.mu.Lock()
	if existing, ok := f.sessions[key]; ok {
		f.mu.Unlock()
		_ = remoteConn.Close()
		return existing, nil
	}
	if f.ctx.Err() != nil {
		f.mu.Unlock()
		_ = remoteConn.Close()
		return nil, f.ctx.Err()
	}
	sess := &outboundUDPSession{
		key:        key,
		clientAddr: clientAddr,
		remoteConn: remoteConn,
	}
	sess.touch(time.Now())
	f.sessions[key] = sess
	f.wg.Add(1)
	go f.replyLoop(sess)
	f.mu.Unlock()
	return sess, nil
}

func (f *OutboundUDPForwarder) replyLoop(sess *outboundUDPSession) {
	defer f.wg.Done()
	defer f.removeSession(sess)
	buf := make([]byte, udpBufferSize)
	for {
		n, err := sess.remoteConn.Read(buf)
		if err != nil {
			return
		}
		if n > 0 {
			sess.touch(time.Now())
			_, _ = f.localConn.WriteToUDP(buf[:n], sess.clientAddr)
		}
	}
}

func (f *OutboundUDPForwarder) removeSession(sess *outboundUDPSession) {
	_ = sess.remoteConn.Close()
	f.mu.Lock()
	if cur, ok := f.sessions[sess.key]; ok && cur == sess {
		delete(f.sessions, sess.key)
	}
	f.mu.Unlock()
}

func (f *OutboundUDPForwarder) reapLoop() {
	defer f.wg.Done()
	interval := f.idleTimeout / 2
	if interval < 25*time.Millisecond {
		interval = 25 * time.Millisecond
	}
	ticker := time.NewTicker(interval)
	defer ticker.Stop()
	for {
		select {
		case <-f.ctx.Done():
			return
		case now := <-ticker.C:
			var stale []*outboundUDPSession
			f.mu.Lock()
			for _, sess := range f.sessions {
				if sess.idleFor(now) > f.idleTimeout {
					stale = append(stale, sess)
				}
			}
			f.mu.Unlock()
			for _, sess := range stale {
				_ = sess.remoteConn.Close()
			}
		}
	}
}

// ResetSessions closes active UDP sessions so subsequent packets dial fresh remote connections.
func (f *OutboundUDPForwarder) ResetSessions() {
	f.mu.Lock()
	sessions := make([]*outboundUDPSession, 0, len(f.sessions))
	for _, sess := range f.sessions {
		sessions = append(sessions, sess)
	}
	clear(f.sessions)
	f.mu.Unlock()

	for _, sess := range sessions {
		_ = sess.remoteConn.Close()
	}
}

// Close stops the local UDP listener and closes all active sessions.
func (f *OutboundUDPForwarder) Close() error {
	f.alive.Store(false)
	f.cancel()
	err := f.localConn.Close()
	f.mu.Lock()
	for _, sess := range f.sessions {
		_ = sess.remoteConn.Close()
	}
	f.mu.Unlock()
	f.wg.Wait()
	return err
}

// OutboundProxy manages 6 dynamically bound 127.0.0.1:0 forwarders targeting one remote Tailnet peer.
type OutboundProxy struct {
	mu             sync.Mutex
	targetIP       string
	targetBasePort int
	localPorts     LocalPorts
	dialer         Dialer
	tcps           []*OutboundTCPForwarder
	udps           []*OutboundUDPForwarder

	rtspKeyMu sync.RWMutex
	rtspKey   []byte
}

func zeroBytes(b []byte) {
	for i := range b {
		b[i] = 0
	}
}

// SetRTSPKeyHex configures (or clears when empty) the 16-byte AES-128-GCM key used to
// decrypt, rewrite server_port=, and re-encrypt rtspenc:// host->client frames.
func (p *OutboundProxy) SetRTSPKeyHex(rawHex string) error {
	trimmed := strings.TrimSpace(rawHex)
	var decoded []byte
	if trimmed != "" {
		var err error
		decoded, err = hex.DecodeString(trimmed)
		if err != nil || len(decoded) != 16 {
			zeroBytes(decoded)
			return errors.New("riKeyHex must be exactly 32 hexadecimal characters")
		}
	}
	p.rtspKeyMu.Lock()
	zeroBytes(p.rtspKey)
	p.rtspKey = decoded
	p.rtspKeyMu.Unlock()
	return nil
}

func (p *OutboundProxy) clearRTSPKey() {
	p.rtspKeyMu.Lock()
	zeroBytes(p.rtspKey)
	p.rtspKey = nil
	p.rtspKeyMu.Unlock()
}

func (p *OutboundProxy) rtspKeyCopy() []byte {
	p.rtspKeyMu.RLock()
	defer p.rtspKeyMu.RUnlock()
	if len(p.rtspKey) != 16 {
		return nil
	}
	cp := make([]byte, 16)
	copy(cp, p.rtspKey)
	return cp
}

func validateTargetIP(raw string) (netip.Addr, error) {
	parsed, err := netip.ParseAddr(strings.TrimSpace(raw))
	if err != nil || !parsed.IsValid() || parsed.IsUnspecified() {
		return netip.Addr{}, fmt.Errorf("invalid target IP address %q", raw)
	}
	return parsed.Unmap(), nil
}

// SelectTarget binds 6 ephemeral 127.0.0.1 loopback listeners/sockets forwarding the whitelisted
// GameStream ports to targetIP:basePort over dialer. Management port (basePort + 1) is never forwarded.
func (p *OutboundProxy) SelectTarget(ctx context.Context, dialer Dialer, targetIP string, basePort int) (LocalPorts, error) {
	addr, err := validateTargetIP(targetIP)
	if err != nil {
		return LocalPorts{}, err
	}
	if basePort == 0 {
		basePort = DefaultBasePort
	}
	spec, err := AllowedPorts(basePort)
	if err != nil {
		return LocalPorts{}, err
	}
	if dialer == nil {
		return LocalPorts{}, errors.New("tailscale dialer is not ready")
	}

	canonicalIP := addr.String()
	tcpNet, udpNet := "tcp4", "udp4"
	if addr.Is6() {
		tcpNet, udpNet = "tcp6", "udp6"
	}

	p.mu.Lock()
	defer p.mu.Unlock()

	if p.targetIP == canonicalIP &&
		p.targetBasePort == basePort &&
		sameDialer(p.dialer, dialer) &&
		p.allAliveLocked(len(spec.TCP), len(spec.UDP)) {
		return p.localPorts, nil
	}

	p.closeLocked()

	// Bind UDP forwarders first so the RTSP TCP proxy can rewrite remote server_port=
	// values in SETUP responses to the ephemeral loopback UDP ports.
	udpPorts := make([]int, 0, len(spec.UDP))
	for _, remotePort := range spec.UDP {
		pc, err := net.ListenUDP("udp4", &net.UDPAddr{IP: net.IPv4(127, 0, 0, 1), Port: 0})
		if err != nil {
			p.closeLocked()
			return LocalPorts{}, fmt.Errorf("listen loopback udp for remote %d: %w", remotePort, err)
		}
		targetAddr := net.JoinHostPort(canonicalIP, strconv.Itoa(remotePort))
		fwd := NewOutboundUDPForwarder(ctx, pc, dialer, udpNet, targetAddr, defaultUDPIdle)
		p.udps = append(p.udps, fwd)
		udpPorts = append(udpPorts, fwd.Port())
	}

	rtspPortMap := map[int]int{
		spec.UDP[0]: udpPorts[0], // video
		spec.UDP[1]: udpPorts[1], // control
		spec.UDP[2]: udpPorts[2], // audio
	}

	tcpPorts := make([]int, 0, len(spec.TCP))
	for _, remotePort := range spec.TCP {
		ln, err := net.Listen("tcp4", "127.0.0.1:0")
		if err != nil {
			p.closeLocked()
			return LocalPorts{}, fmt.Errorf("listen loopback tcp for remote %d: %w", remotePort, err)
		}
		targetAddr := net.JoinHostPort(canonicalIP, strconv.Itoa(remotePort))
		var fwd *OutboundTCPForwarder
		if remotePort == basePort+21 {
			fwd = NewOutboundRTSPForwarder(ctx, ln, dialer, tcpNet, targetAddr, rtspPortMap, p.rtspKeyCopy)
		} else {
			fwd = NewOutboundTCPForwarder(ctx, ln, dialer, tcpNet, targetAddr)
		}
		p.tcps = append(p.tcps, fwd)
		tcpPorts = append(tcpPorts, fwd.Port())
	}

	p.targetIP = canonicalIP
	p.targetBasePort = basePort
	p.dialer = dialer
	p.localPorts = LocalPorts{
		HTTPS:   tcpPorts[0],
		HTTP:    tcpPorts[1],
		RTSP:    tcpPorts[2],
		Video:   udpPorts[0],
		Control: udpPorts[1],
		Audio:   udpPorts[2],
	}
	return p.localPorts, nil
}

// Active reports whether an outbound target is currently active and all 6 forwarders are alive.
func (p *OutboundProxy) Active() bool {
	p.mu.Lock()
	defer p.mu.Unlock()
	if p.targetIP == "" || p.targetBasePort == 0 {
		return false
	}
	spec, err := AllowedPorts(p.targetBasePort)
	if err != nil {
		return false
	}
	return p.allAliveLocked(len(spec.TCP), len(spec.UDP))
}

func (p *OutboundProxy) allAliveLocked(wantTCP, wantUDP int) bool {
	if len(p.tcps) != wantTCP || len(p.udps) != wantUDP {
		return false
	}
	for _, f := range p.tcps {
		if f == nil || !f.IsAlive() {
			return false
		}
	}
	for _, f := range p.udps {
		if f == nil || !f.IsAlive() {
			return false
		}
	}
	return true
}

func sameDialer(a, b Dialer) bool {
	if a == nil || b == nil {
		return a == nil && b == nil
	}
	ta, tb := reflect.TypeOf(a), reflect.TypeOf(b)
	if ta != tb || !ta.Comparable() {
		return false
	}
	return a == b
}

func (p *OutboundProxy) closeLocked() {
	for _, f := range p.tcps {
		_ = f.Close()
	}
	for _, f := range p.udps {
		_ = f.Close()
	}
	p.tcps = nil
	p.udps = nil
	p.targetIP = ""
	p.targetBasePort = 0
	p.localPorts = LocalPorts{}
	p.dialer = nil
	p.clearRTSPKey()
}

// Close closes all active outbound loopback TCP and UDP forwarders.
func (p *OutboundProxy) Close() error {
	p.mu.Lock()
	tcps := p.tcps
	udps := p.udps
	p.tcps = nil
	p.udps = nil
	p.targetIP = ""
	p.targetBasePort = 0
	p.localPorts = LocalPorts{}
	p.dialer = nil
	p.mu.Unlock()
	p.clearRTSPKey()

	var errs []error
	for _, f := range tcps {
		if err := f.Close(); err != nil {
			errs = append(errs, err)
		}
	}
	for _, f := range udps {
		if err := f.Close(); err != nil {
			errs = append(errs, err)
		}
	}
	return errors.Join(errs...)
}

// ProbeTCP verifies TCP reachability of a remote peer's GameStream basePort over dialer.
func ProbeTCP(parent context.Context, dialer Dialer, targetIP string, basePort int, timeout time.Duration) error {
	addr, err := validateTargetIP(targetIP)
	if err != nil {
		return err
	}
	if basePort == 0 {
		basePort = DefaultBasePort
	}
	if _, err := AllowedPorts(basePort); err != nil {
		return err
	}
	if dialer == nil {
		return errors.New("tailscale dialer is not ready")
	}
	if timeout <= 0 {
		timeout = 3 * time.Second
	}
	if timeout < 200*time.Millisecond {
		timeout = 200 * time.Millisecond
	}
	if timeout > 30*time.Second {
		timeout = 30 * time.Second
	}

	network := "tcp4"
	if addr.Is6() {
		network = "tcp6"
	}
	probeCtx, cancel := context.WithTimeout(parent, timeout)
	defer cancel()
	conn, err := dialer.Dial(probeCtx, network, net.JoinHostPort(addr.String(), strconv.Itoa(basePort)))
	if err != nil {
		return err
	}
	_ = conn.Close()
	return nil
}

var errDiscoveryInvalidResponse = errors.New("invalid discovery response")

func isActiveDiscoveryRefusal(err error) bool {
	if err == nil {
		return false
	}
	if errors.Is(err, syscall.ECONNREFUSED) || errors.Is(err, errDiscoveryInvalidResponse) {
		return true
	}
	lower := strings.ToLower(err.Error())
	return strings.Contains(lower, "connection refused")
}

// QueryPeerDiscovery queries a SideLantern Tailscale peer's discovery endpoint (DiscoveryPort)
// to learn its configured GameStream basePort and optional Sunshine uniqueId.
// Backward-compatible with older hosts that omit uniqueId.
func QueryPeerDiscovery(parent context.Context, dialer Dialer, targetIP string, timeout time.Duration) (PeerDiscoveryInfo, error) {
	addr, err := validateTargetIP(targetIP)
	if err != nil {
		return PeerDiscoveryInfo{}, err
	}
	if dialer == nil {
		return PeerDiscoveryInfo{}, errors.New("tailscale dialer is not ready")
	}
	if timeout <= 0 {
		timeout = 1500 * time.Millisecond
	}
	network := "tcp4"
	if addr.Is6() {
		network = "tcp6"
	}
	queryCtx, cancel := context.WithTimeout(parent, timeout)
	defer cancel()
	conn, err := dialer.Dial(queryCtx, network, net.JoinHostPort(addr.String(), strconv.Itoa(DiscoveryPort)))
	if err != nil {
		return PeerDiscoveryInfo{}, err
	}
	defer conn.Close()
	if deadline, ok := queryCtx.Deadline(); ok {
		_ = conn.SetDeadline(deadline)
	}
	if _, err := io.WriteString(conn, "GET /info HTTP/1.0\r\nHost: sidelantern\r\nConnection: close\r\n\r\n"); err != nil {
		return PeerDiscoveryInfo{}, err
	}
	raw, err := io.ReadAll(io.LimitReader(conn, 4096))
	if err != nil {
		return PeerDiscoveryInfo{}, err
	}
	idx := bytes.Index(raw, []byte("\r\n\r\n"))
	body := raw
	if idx >= 0 {
		body = raw[idx+4:]
	} else if nlIdx := bytes.Index(raw, []byte("\n\n")); nlIdx >= 0 {
		body = raw[nlIdx+2:]
	}
	var info hostDiscoveryInfo
	if err := json.Unmarshal(bytes.TrimSpace(body), &info); err != nil {
		return PeerDiscoveryInfo{}, fmt.Errorf("%w: %v", errDiscoveryInvalidResponse, err)
	}
	if _, err := AllowedPorts(info.BasePort); err != nil {
		return PeerDiscoveryInfo{}, fmt.Errorf("%w: %v", errDiscoveryInvalidResponse, err)
	}
	return PeerDiscoveryInfo{
		BasePort: info.BasePort,
		UniqueID: sanitizeUniqueID(info.UniqueID),
	}, nil
}

// QueryPeerBasePort queries a SideLantern Tailscale peer's discovery endpoint (DiscoveryPort)
// to learn its configured GameStream basePort. Returns an error on older hosts or unreachable peers.
func QueryPeerBasePort(parent context.Context, dialer Dialer, targetIP string, timeout time.Duration) (int, error) {
	info, err := QueryPeerDiscovery(parent, dialer, targetIP, timeout)
	if err != nil {
		return 0, err
	}
	return info.BasePort, nil
}
