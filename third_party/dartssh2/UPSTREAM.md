# Upstream source

Vendored from the `dartssh2` 4.2.0 archive on pub.dev
(sha256 `ea87fd9d8ef39556d9f9302fde82a7002d3e326fccf247ff4399c907f521dbda`,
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
does not have those members.
