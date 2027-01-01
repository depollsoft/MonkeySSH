# dartssh2 (vendored)

> **Vendored fork.** This is a copy of [`dartssh2`](https://pub.dev/packages/dartssh2)
> **4.5.1** from pub.dev (`vicajilau/dartssh2`), with local patches.
> Upstream is MIT licensed. See [`LICENSE`](LICENSE). The upstream tests,
> examples and tooling live in the upstream repository.

MonkeySSH lets a host use the phone's keys through agent forwarding. Upstream
4.5.1 lets a process on that host stall the app and exhaust its memory through
`$SSH_AUTH_SOCK`, and makes every session after the first on an OpenSSH
connection fail once forwarding is on. The patch fixes both and should go
upstream; replace this directory with the released package once it does.

## Patch

`SSHClient.negotiatedAlgorithms` publishes names after NEWKEYS, including
rekeys. `SSHClient.authenticationMethods` records successful factors (including
partial successes) and exposes them only after login. Neither includes key
material, usernames, or failed attempts.

`SftpClient.silenceOf` tells a slow server from one that is stuck.

`ssh-mldsa44-ed25519` follows [OpenSSH 10.6](https://github.com/openssh/openssh-portable/blob/V_10_6_P1/ssh-mldsa-eddsa.c)
and [the SSH composite signatures draft](https://datatracker.ietf.org/doc/draft-ietf-sshm-composite-sigs/).
The library combines `pqcrypto` ML-DSA-44 with PineNaCl Ed25519 and requires
both signatures. OpenSSH key files store two 32-byte seeds. Parsing derives
the public key and checks it against both copies in the file. Client and
forwarded-agent signing use `signForAuthentication` to keep ML-DSA work off
the calling isolate. The plain host key is preferred when available. As for
other host certificates, `ssh-mldsa44-ed25519-cert` requires explicit opt-in.

The SFTP batch uploader uses two additions in `lib/src/sftp/sftp_client.dart`.
`createPrivateFile` requests owner-only permissions at exclusive creation.
The caller verifies them on the handle before writing. On servers advertising
version 1 of `hardlink@openssh.com`, `hardLink` publishes a completed file
without replacing a destination created by another client. Its request
payload lives in `sftp_packet_ext.dart`.

`SftpClient.withRequestTimeout` limits how long the requests of an operation
wait for a silent server. The time starts again with each answer to a request
in front, because a slow link can need minutes for the data sent before.
The client notes the order in which requests are sent, so the request counter
can wrap without changing which deadlines advance.
`requestWithTimeout` does the same and also covers test doubles.

`lib/src/sftp/sftp_window.dart` limits the file data under way on a client, to
2 MiB of writes and 8 MiB of reads at most. A server answers the requests of a
client in order, so on a slow link a folder listing sent behind a transfer
waited for all of that. The window starts at 1 MiB, grows while answers come
within 200 ms of the quickest one, and shrinks to what the link delivers in
that time, but not below 192 KiB. If answers are late even then, it grows again
in case the way has become longer, and goes back if that brings no more speed.
Data that waits for room keeps the limit it has under `withRequestTimeout`,
takes turns with the data of other files, and is dropped when its file is
closed. `SftpFile.writeBytes`, `read` and the downloads go through it without a
change to their own limits.

While `SSHClient.transfersLeaveRoom` says so, transfers leave more room for
everything else. After a pause, uploads start with 64 KiB instead of 1 MiB, and
add to that while answers come soon. Once a file has moved its first MiB, its
reads or writes are cut into pieces of at least 8 KiB, and it keeps only as much
under way as the link moves in a round trip and 60 ms. A piece is a quarter of
that, so a server that needs up to 60 ms for each request still keeps the link
busy. A single small piece measures the round trip. The caller still gets each
read, and the result of each write, as a whole.

`lib/src/ssh_agent.dart`, `SSHAgentChannel`:

- Input goes into a buffer that grows geometrically and is parsed at an
  offset. Upstream copied the rest of the buffer for every frame, which is
  quadratic in the number of frames; a plain append-and-copy is still
  quadratic when one frame arrives as many tiny writes.
- One request is handled at a time, and the channel yields to the event loop
  before the next. Upstream drained a burst of frames in one go, so a flood
  blocked timers, input and rendering for as long as it lasted (about a minute
  for one 2 MiB window of 5-byte frames on a laptop).
- The channel closes when more than `maxBufferedInputBytes` of requests wait
  unanswered (a client that waits for each reply never has more than one
  frame outstanding), or when more than `maxPendingReplyBytes` of replies
  wait for the peer to read them. Upstream queued replies without limit.
- At most `maxChannelsPerHandler` (32) agent channels are served at once for
  one handler. `SSHClient` refuses further channel opens with
  `SSH_OPEN_RESOURCE_SHORTAGE` before allocating anything for them (patched
  in `lib/src/ssh_client.dart`). Each `ssh` run on the server holds one
  while it authenticates, so this caps simultaneous onward sign-ins, not
  onward connections. A channel keeps its slot until `SSHClient` drops it.
  After an abort that means until the server answers the CHANNEL_CLOSE, so a
  server that never answers cannot make the client hold more agent channels
  than the cap.
- When the peer sends EOF, the requests it already sent are still answered,
  as upstream does; the slot is released when the channel closes.

The reply cap relies on the server's sshd honouring channel windows, as
OpenSSH does: once the agent client stops reading, sshd stops granting window,
replies wait in `pendingOutputBytes`, and the cap closes the channel. A
server that grants window without reading its socket is not bounded by this
patch; that would need backpressure on the transport's socket writes.

`lib/src/ssh_channel.dart`:

- `SSHChannel.pendingOutputBytes` counts bytes passed to `addData` that the
  upload loop has not sent yet, so the agent channel can tell when the peer
  stops reading.
- `SSHChannel.released` completes once the client drops the channel, which
  `SSHClient` reports through `SSHChannelController.markReleased` when the
  peer's CHANNEL_CLOSE arrives and when the connection ends. `done` completes
  earlier when this side closes first.
- `sendAgentForwardingRequest` sends `auth-agent-req@openssh.com` with
  `want_reply` false and does not wait, as `ssh(1)` does. OpenSSH's sshd sets
  forwarding up for the first request on a connection and refuses the rest,
  although every later session still gets `SSH_AUTH_SOCK`; waiting for that
  refusal failed each later session with `Failed to request agent forwarding`.

`lib/src/ssh_client.dart`:

- `authenticatedPublicKey` exposes the public key blob from the signed request
  that completed login. MonkeySSH uses it to replace the right authorized key
  even when several identities were tried or a password was available.
- `_setUpSession` and `subsystem` call `destroy()` instead of `close()` when a
  required setup request fails (`env`, `pty-req`, `exec`, `shell`,
  `subsystem`). `close()` only sends `SSH_MSG_CHANNEL_EOF` when the remote side
  is still open, so OpenSSH kept unstarted session channels open until
  disconnect and burned `MaxSessions` slots (for example when Windows OpenSSH
  refused `AcceptEnv`).
- `_cancelRemotePort` closes `forward._connections` immediately (so incoming
  `forwarded-tcpip` channels are rejected with `SSH_Message_Channel_Open_Failure`)
  and throws `SSHForwardError` if the server rejects `cancel-tcpip-forward`
  while the connection is still open. Together with `PortForwardBase.close`
  clearing its in-flight future on error (`lib/src/forward/socket_tunnel_io.dart`),
  callers can retry `close()` until the server accepts or the connection ends.

`lib/src/forward/socket_tunnel_io.dart`:

- `joinSocket` observes `socket.done` with `.ignore()` so a peer reset during a
  write does not leave an uncaught asynchronous error outside `addStream`.

`lib/src/ssh_known_hosts.dart`, `lib/src/ssh_certificate.dart`, and `lib/src/hostkey/hostkey_*.dart`:

- `SSHEd25519PublicKey.decode`, `SSHRsaPublicKey.decode`, and
  `SSHEcdsaPublicKey.decode` reject trailing bytes after the key fields, and
  `SSHKnownHosts` compares canonical public-key encodings (normalizing ECDSA
  points between compressed and uncompressed forms and matching trailing-byte
  blobs against `@revoked` entries so revoked keys cannot fall through as
  `unknown`).
- `_isValidHostCertificate` checks `signatureIsValid` before reading
  `signatureAlgorithm` so malformed/empty certificate signatures return `false`
  instead of throwing.
- `SSHCertificateIdentity._check` parses the complete certificate layout with
  `OpenSSHCertificate.parse` so certificates truncated after the certificate
  type fail at construction with `SSHKeyDecodeError`.

`lib/src/sftp/sftp_listing.dart` (new; `sftp_client.dart` and `ssh_client.dart`
call it):

- `listdir` and `listdirWithPageTimeout` keep 8 to 64 READDIR requests in
  flight. Upstream waits a round trip for every 100 names. sshfs does the same
  with up to 32, lftp with up to 16. `readdir` still asks for one chunk at a
  time.
- A server that fails, drops or answers such requests twice is asked again one
  request at a time, and `SftpServerTraits` remembers that for every SFTP
  client of the connection. A name that merely comes twice repeats only that
  listing one by one, because a file may have been replaced meanwhile. So do
  names behind the end of the folder.
- Silence counts against the SFTP server only if the SSH server answers a ping
  meanwhile. Otherwise the link was lost.
- `listdirWithPageTimeout` stops once its `stillWanted` returns false, and
  gives up after the server was silent for `pageTimeout`.
- `SftpName.identity` tells names apart that differ only in bytes that aren't
  valid UTF-8.
- `package:clock` measures how long replies wait for each other, so that tests
  can do so on a fake clock.

When a channel open or request write throws, `SSHClient._openChannel` cancels
its private waiter and `SSHChannelController._sendRequest` observes the reply
it abandons while failing the queue. The caller receives the write error once.
See `test/domain/services/ssh_transport_perf_cases.dart`.

The app's agent forwarding regression tests live in
`test/domain/services/ssh_agent_channel_flood_cases.dart` and the opt-in
`test/integration/ssh_agent_forwarding_sshd_e2e_test.dart`.
