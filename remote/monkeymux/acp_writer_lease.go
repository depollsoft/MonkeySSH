package main

import (
	"bufio"
	"net"
	"regexp"
	"slices"
	"strings"
	"time"
	"unicode"
	"unicode/utf8"
)

// acpWriterLeaseCapability is advertised in every bridge hello. A client that
// lists it in its own hello is told who holds the input lease, can ask to take
// it over, and receives a `lease` frame when another client takes it.
const acpWriterLeaseCapability = "writer_lease"

// A notification answer names the original output sequence as well as
// the provider's reusable JSON-RPC id.
const acpSequencedAnswerCapability = "sequenced_answer"

// Both peers opt in. Only the originating writer receives this confirmation,
// after the bridge successfully forwards the exact answer.
const acpAnswerReceiptCapability = "answer_receipt"

// capabilities is what the bridge's hello advertises.
func (b *acpBridge) capabilities() []string {
	if b.offersHandoff() {
		return []string{acpWriterLeaseCapability, acpSharedAttachCapability, acpSharedQueueCapability, acpAgentHandoffCapability, acpBackgroundWorkCapability, acpOpenURLCapability, acpSessionSetupCapability, acpSequencedAnswerCapability, acpAnswerReceiptCapability}
	}
	return []string{acpWriterLeaseCapability, acpSharedAttachCapability, acpSharedQueueCapability, acpBackgroundWorkCapability, acpOpenURLCapability, acpSessionSetupCapability, acpSequencedAnswerCapability, acpAnswerReceiptCapability}
}

const acpDeviceLabelMaxRunes = 48

// acpWriterStaleAfter bounds how long a writer may stay silent before another
// attach takes its lease without asking. Lease-aware clients send a heartbeat
// well inside it, so only a writer whose connection is gone (a sleeping device,
// a half-open TCP session) goes quiet this long. TCP keepalives on the SSH
// connection can take far longer to notice.
const acpWriterStaleAfter = 90 * time.Second

// acpLeaseLinger is how long the bridge keeps a connection that holds no lease
// open for the client to read its last frame and close it. Closing first could
// make the client see the channel drop before it reads the frame.
const acpLeaseLinger = 10 * time.Second

var acpClientTokenPattern = regexp.MustCompile(`^[A-Za-z0-9_-]{16,128}$`)

// acpWriterInfo describes the client that holds the input lease. Label is the
// short device description that client supplied (for example "iPad"), never a
// hostname or user name. IdleSeconds counts from its last input, measured on
// the bridge so the reader needs no clock agreement with the host.
type acpWriterInfo struct {
	Label       string `json:"label,omitempty"`
	IdleSeconds int64  `json:"idleSeconds"`
	// Stale marks a writer silent long enough that the next attach takes
	// its lease without asking.
	Stale bool `json:"stale,omitempty"`
	// Shared marks a writer that shares the chat: a client that shares too
	// attaches beside it instead of taking over. See acp_shared_attach.go.
	Shared bool `json:"shared,omitempty"`
}

// acpLeaseRequest is the lease part of an attach hello, already sanitized.
type acpLeaseRequest struct {
	aware    bool
	label    string
	token    string
	takeover bool
	// shared is set for a client that attaches beside others. It needs a
	// token, which is how the bridge tells the devices apart.
	shared bool
	// previousClientID is the client's last connection whose hello it read.
	previousClientID string
}

func acpLeaseRequestFromHello(hello acpWireMessage) acpLeaseRequest {
	request := acpLeaseRequest{label: sanitizeAcpDeviceLabel(hello.DeviceLabel)}
	for _, capability := range hello.Capabilities {
		if capability == acpWriterLeaseCapability {
			request.aware = true
			break
		}
	}
	if acpClientTokenPattern.MatchString(hello.ClientToken) {
		request.token = hello.ClientToken
	}
	// Client ids are minted like bridge ids.
	if validAcpBridgeID(hello.PreviousClientID) {
		request.previousClientID = hello.PreviousClientID
	}
	// Only a client that can be told it lost the lease may take one over.
	request.takeover = request.aware && hello.Takeover
	request.shared = request.aware && request.token != "" &&
		slices.Contains(hello.Capabilities, acpSharedAttachCapability)
	return request
}

// sanitizeAcpDeviceLabel keeps a short single-line printable label and drops
// anything else, so a reader never displays arbitrary client data.
func sanitizeAcpDeviceLabel(label string) string {
	if !utf8.ValidString(label) {
		return ""
	}
	label = strings.Join(strings.Fields(label), " ")
	if utf8.RuneCountInString(label) > acpDeviceLabelMaxRunes {
		return ""
	}
	for _, r := range label {
		if !unicode.IsPrint(r) {
			return ""
		}
	}
	return label
}

func (b *acpBridge) clock() time.Time {
	if b.now != nil {
		return b.now()
	}
	return time.Now()
}

func (b *acpBridge) leaseLingerDuration() time.Duration {
	if b.leaseLinger > 0 {
		return b.leaseLinger
	}
	return acpLeaseLinger
}

func (b *acpBridge) setWriterLocked(client *acpBridgeClient, now time.Time) {
	b.writerClientID = client.id
	b.writerLastInput = now
	b.lastWriterLabel = client.label
	b.lastWriterToken = client.token
	b.leaseEverHeld = true
}

// resumeNeedsFreshAttachLocked reports whether a lease-aware client resuming
// from an earlier position must not continue from it, because another client
// held the lease since. That client may have answered provider requests the
// replay still contains, so the resuming one could act on them again. It is
// told who held the lease instead, and takes the chat back with a fresh
// attach that replays only requests still pending.
func (b *acpBridge) resumeNeedsFreshAttachLocked(
	hello acpWireMessage,
	request acpLeaseRequest,
) bool {
	if request.shared {
		// Its replay leaves out what other devices answered and announces
		// what they sent. Input from a client that does not share is not
		// announced, so a replay across it would show replies to a prompt
		// the client never saw.
		return hello.LastAck > 0 && b.exclusiveInput &&
			hello.LastAck <= b.exclusiveInputSeq
	}
	// Without a token the bridge cannot tell who wrote last, so it assumes
	// someone else did.
	return request.aware && hello.LastAck > 0 && b.leaseEverHeld &&
		(request.token == "" || request.token != b.lastWriterToken)
}

func (b *acpBridge) wouldClaimWriterOnAttachLocked(
	client *acpBridgeClient,
	request acpLeaseRequest,
	now time.Time,
) bool {
	current := b.clients[b.writerClientID]
	switch {
	case current == nil:
		// A free lease may be kept for the device that just dropped, while
		// another device is here to see it come back.
		if reserved := b.primaryReservedLocked(now); client.shared &&
			len(b.clients) > 0 && reserved != "" && reserved != client.identity() {
			return false
		}
		return true
	case client.shared && current.shared:
		return request.token == current.token || b.writerStaleLocked(current, now)
	case request.takeover:
		return true
	case request.token != "" && request.token == current.token:
		return true
	case b.writerStaleLocked(current, now):
		return true
	default:
		return false
	}
}

// claimWriterOnAttachLocked decides whether an attaching client takes the
// input lease and returns the writer it displaced, if any. The lease moves
// when it is free, when the client asks to take it over, when the same app
// process reattaches (its old connection may be half-open), or when the
// writer has been silent past acpWriterStaleAfter.
//
// Clients that share the chat do not take the lease from each other: the
// one attaching joins the holder, and takes the lease only when it is free
// or held by an earlier connection of its own app process.
func (b *acpBridge) claimWriterOnAttachLocked(
	client *acpBridgeClient,
	request acpLeaseRequest,
	now time.Time,
) *acpBridgeClient {
	if !b.wouldClaimWriterOnAttachLocked(client, request, now) {
		return nil
	}
	current := b.clients[b.writerClientID]
	b.setWriterLocked(client, now)
	return current
}

// writerStaleLocked reports whether writer has been silent long enough that
// the next attach may take its lease without asking. Only lease-aware writers
// send heartbeats; an older app is quiet while its user reads, so it keeps
// the lease until someone takes it over explicitly.
func (b *acpBridge) writerStaleLocked(writer *acpBridgeClient, now time.Time) bool {
	return writer.leaseAware && now.Sub(writer.lastSeen) >= acpWriterStaleAfter
}

// displaceWriterLocked detaches old, which just lost the lease to writer. It
// stops receiving output at once: its writer goroutine sends the lease notice
// next, ahead of any queued output or replay, and the connection closes after
// acpLeaseLinger even if a sleeping device never reads it. Any other client is
// returned for the caller to disconnect after releasing b.mu, so it reattaches
// and learns the lease is held elsewhere. Pending provider requests and
// in-flight turns are bridge state, not client state, so they carry over to
// the new writer untouched.
func (b *acpBridge) displaceWriterLocked(
	old *acpBridgeClient,
	writer *acpBridgeClient,
) *acpBridgeClient {
	b.rememberAcceptedInputsLocked(old)
	delete(b.clients, old.id)
	if !old.leaseAware || old.displaced == nil {
		return old
	}
	accepted := old.acceptedInputs
	old.leaseNotice = &acpWireMessage{
		Version:        acpBridgeProtocolVersion,
		Type:           "lease",
		BridgeID:       b.id,
		Writer:         &acpWriterInfo{Label: writer.label},
		AcceptedInputs: &accepted,
	}
	close(old.displaced)
	time.AfterFunc(b.leaseLingerDuration(), old.cancel)
	return nil
}

// writeLeaseNotice sends a displaced client its lease notice, once.
func writeLeaseNotice(client *acpBridgeClient) {
	if client.leaseNotice != nil {
		_ = writeAcpWireFrame(
			acpDeadlineWriter{conn: client.conn, timeout: socketTimeout},
			*client.leaseNotice,
		)
	}
}

// writerInfoLocked describes the attached writer, or nil when there is none.
func (b *acpBridge) writerInfoLocked(now time.Time) *acpWriterInfo {
	writer := b.clients[b.writerClientID]
	if writer == nil {
		return nil
	}
	return &acpWriterInfo{
		Label:       writer.label,
		IdleSeconds: b.writerIdleSecondsLocked(now),
		Stale:       b.writerStaleLocked(writer, now),
		Shared:      writer.shared,
	}
}

// lastWriterInfoLocked describes the attached writer, or the last one when the
// lease is free.
func (b *acpBridge) lastWriterInfoLocked(now time.Time) *acpWriterInfo {
	if info := b.writerInfoLocked(now); info != nil {
		return info
	}
	return &acpWriterInfo{
		Label:       b.lastWriterLabel,
		IdleSeconds: b.writerIdleSecondsLocked(now),
	}
}

func (b *acpBridge) writerIdleSecondsLocked(now time.Time) int64 {
	idle := now.Sub(b.writerLastInput)
	if idle < 0 {
		idle = 0
	}
	return int64(idle / time.Second)
}

// touchClient records that clientID is still alive, which keeps its lease
// from going stale. A frame from one client is also when the bridge notices
// that another one sharing the chat has gone silent or stayed away.
func (b *acpBridge) touchClient(clientID string) {
	now := b.clock()
	b.mu.Lock()
	if client := b.clients[clientID]; client != nil {
		client.lastSeen = now
	}
	stale := b.reapStaleSharedLocked(now, nil)
	b.expireDetachedLocked(now)
	queued := len(b.notices) > 0 || len(b.providerReplies) > 0 || len(b.queuesChanged) > 0
	b.mu.Unlock()
	for _, client := range stale {
		client.cancel()
	}
	if queued {
		b.flushSettled()
	}
}

// answerLeaseProbe tells a lease-aware client that cannot write who holds the
// lease, then waits for it to close. It is never registered as a reader: it
// reattaches with takeover to continue, and that attach replays any pending
// provider requests to it.
func answerLeaseProbe(
	conn net.Conn,
	reader *bufio.Reader,
	hello acpWireMessage,
	linger time.Duration,
) {
	_ = conn.SetDeadline(time.Now().Add(linger))
	if writeAcpWireFrame(conn, hello) != nil {
		return
	}
	for {
		if _, err := readAcpWireFrame(reader); err != nil {
			return
		}
	}
}

// acpAcceptedInputsMemory bounds the per-connection counts kept for
// reattaching clients. A client asks only about its own last connection, so
// the newest few are enough.
const acpAcceptedInputsMemory = 64

// acpAcceptedInputs is the input count of a lease-aware connection that left,
// with the token of the app process that made it.
type acpAcceptedInputs struct {
	token string
	count uint64
}

// rememberAcceptedInputsLocked keeps the input count of a lease-aware
// client's connection as it leaves, so that client's next hello can tell it
// which prompts the bridge took before the connection dropped. Counts are
// kept per connection: a later connection of the same process whose hello
// never reached the app must not replace the count the app still needs.
func (b *acpBridge) rememberAcceptedInputsLocked(client *acpBridgeClient) {
	if !client.leaseAware || client.token == "" {
		return
	}
	if b.acceptedByClient == nil {
		b.acceptedByClient = map[string]acpAcceptedInputs{}
	}
	if _, known := b.acceptedByClient[client.id]; !known {
		for len(b.acceptedOrder) >= acpAcceptedInputsMemory {
			delete(b.acceptedByClient, b.acceptedOrder[0])
			b.acceptedOrder = b.acceptedOrder[1:]
		}
		b.acceptedOrder = append(b.acceptedOrder, client.id)
	}
	b.acceptedByClient[client.id] = acpAcceptedInputs{
		token: client.token,
		count: client.acceptedInputs,
	}
}

// previousAcceptedInputsLocked is the count remembered for the connection
// request names, when the same app process made it.
func (b *acpBridge) previousAcceptedInputsLocked(request acpLeaseRequest) *uint64 {
	if request.token == "" || request.previousClientID == "" {
		return nil
	}
	record, known := b.acceptedByClient[request.previousClientID]
	if !known || record.token != request.token {
		return nil
	}
	count := record.count
	return &count
}

func (b *acpBridge) noteActivity() {
	b.mu.Lock()
	b.lastActivity = time.Now()
	b.mu.Unlock()
}
