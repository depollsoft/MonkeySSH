# Upstream source

Vendored from the `dartssh2` 4.3.0 archive on pub.dev
(sha256 `46ed08b006a0d941d96f120a2448b7cea0015db3e04544f3822bcf3720104174`,
https://github.com/vicajilau/dartssh2). See `README.md` for the patch, which is
limited to `SSHAgentChannel` in `lib/src/ssh_agent.dart`, three additions in
`lib/src/ssh_channel.dart`, and in `lib/src/ssh_client.dart` the agent
channel-open check and the calls that mark a dropped channel released. Replace this directory with the released package
once an equivalent fix ships upstream.

## Updating

Merge a new release three ways (`git merge-file` with the previous release's
archive as the base) so the patches carry over. 4.2.0 added
`SSHTransportTestHooks` for upstream's own tests; the accessors for
`_localCipherKey`, `_remoteCipherKey`, `_localIV`, `_remoteIV` and
`_nonceForSequence` are left out here because the AES-GCM path in this copy
uses `FastAesGcm` for nonce derivation and portable fallback. Because
`FastAesGcm` replaces PointyCastle AES-GCM, `default_cipher_types_io.dart`
keeps AES-GCM ahead of ChaCha20-Poly1305 on all native platforms.
