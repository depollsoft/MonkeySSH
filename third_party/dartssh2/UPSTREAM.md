# Upstream source

Vendored from the `dartssh2` 4.5.1 archive on pub.dev
(sha256 `c9adc044f62646bda97e288d0f8f28d12284615aa7f0aa33788e8e9f00302a50`,
https://github.com/vicajilau/dartssh2). See `README.md` for local changes to
agent forwarding, channel cleanup and error handling. Preserve these patches
until equivalent fixes ship upstream.

## Updating

Merge a new release three ways (`git merge-file` with the previous release's
archive as the base) so the patches carry over. 4.2.0 added
`SSHTransportTestHooks` for upstream's own tests; the accessors for
`_localCipherKey`, `_remoteCipherKey`, `_localIV`, `_remoteIV` and
`_nonceForSequence` are left out here because the AES-GCM path in this copy
uses `FastAesGcm` for nonce derivation and portable fallback. Because
`FastAesGcm` replaces PointyCastle AES-GCM, `default_cipher_types_io.dart`
keeps AES-GCM ahead of ChaCha20-Poly1305 on all native platforms.
