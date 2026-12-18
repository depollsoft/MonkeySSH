# Sharing to MonkeySSH

Share one screenshot, file, link or text selection. On Android choose MonkeySSH
in the system share sheet. On iOS tap **Save on this device**, then open the
same edition of MonkeySSH within an hour. The [Share extension](https://developer.apple.com/library/archive/documentation/General/Conceptual/ExtensibilityPG/ExtensionOverview.html)
finishes in the source app. It never opens a connection or shows account data.

After unlocking, review the item and its expiry time. If you have no saved
SSH host, tap **Add Host**. Saving a host or cancelling the editor returns you
to the same item. **Discard** removes it. Demo hosts are excluded.

Choose an active or recent agent, or start a new session. Hiding an agent on
a host removes its recent suggestions there. Tracked chats remain accessible.
Locking the app or reaching expiry dismisses prompts for an automatic chat
reconnect. An existing SSH connection stays open and you can still reconnect
manually.

Host preset prompts are skipped when starting a session from a share. A terminal opened
for sharing skips host startup commands and holds automatic port forwarding.
The picker keeps videos and files that exceed the combined draft budget
available for **Upload file with SFTP**. Choose the host and folder yourself.
For a new chat, wait for the agent to assign its session ID. If the chat
becomes unavailable, use **Choose agent** to select a different destination.
**Add to draft** appends to the existing composer. Review it and tap **Send**
when ready. If the agent cannot embed the file, change destinations. Sharing
doesn't start a remote upload as a fallback. A text share can also go through
**Review in terminal**. Check the endpoint, active pane and text before pasting.

For a file, **Upload file with SFTP** opens Files or uses the visible folder
on the chosen host. On a wide screen you can browse folders next to an open
document. Tap **Upload here**, review the endpoint and full remote path, then
tap **Upload**. Cancelling the review keeps the file staged for another choice.
Existing files are preserved.
If the file isn’t valid UTF-8 text or the agent can’t embed it, you can still
upload the original bytes with SFTP. If a file with that name already exists,
choose another folder and retry. Use a folder under your home directory with
private staging support. The server must report file ownership and permissions.
Each directory in the path must belong to root or your SSH account. Pick a
path without symlinks or directories writable by a group or by everyone.
Hidden characters appear as escapes in the review. If the upload times out, tap **Reconnect** if shown and check
the directory before retrying in case the server already published the file.
A successful upload is never offered again,
even if the app locked during the transfer.

## Storage and expiry

- The limits are one file up to 10 MiB and 64 KiB of UTF-8 text. Sender file
  names are display metadata. The receiver rejects paths and control characters.
- Android reads a granted content URI on a worker while the grant is valid.
  At most two shares can be pending natively. They live only in process memory.
  A provider has 30 seconds to return the file. Text can proceed independently.
- The iOS extension writes up to three protected records in the flavor's App
  Group cache. Runner removes each record as it takes it into memory after
  unlock. The app and extension prune expired records on access, including app
  launch and foreground entry. iOS can purge cache files sooner. Neither process
  runs a background service to wake up for expiry.
- The one-hour timeout includes native staging time. Locking closes share
  reviews and requires a fresh destination choice after unlock.
- Discarding a pending share leaves the composer untouched. Accepted drafts
  follow normal chat persistence rules. In-memory file bytes do not survive
  process termination, including during setup. No shared content is put into deep links or analytics.

## Signing follow-up for maintainers

Register both Share extension App IDs and create the matching [App Groups](https://developer.apple.com/documentation/technologyoverviews/app-extensions).
Enable App Groups on each Runner and Share ID, assigning only its own group.

| Scheme | Runner App ID | Share App ID | App Group |
| --- | --- | --- | --- |
| Private | `xyz.depollsoft.monkeyssh.private` | `xyz.depollsoft.monkeyssh.private.Share` | `group.xyz.depollsoft.monkeyssh.private.share` |
| Production | `xyz.depollsoft.monkeyssh` | `xyz.depollsoft.monkeyssh.Share` | `group.xyz.depollsoft.monkeyssh.share` |

After assigning the groups, run **Regenerate iOS Provisioning Profiles** from a
trusted revision whose iOS Fastfile includes `ShareExtension`. Select both
schemes and run once with `appstore` for TestFlight and releases, then with
`adhoc` for Firebase previews. The workflow can register a missing ID, but the
group assignments must be in place before the final profile refresh.

PR Preview iOS builds an unsigned IPA. Firebase Distribution then re-signs
it using readonly match and the Fastfile from the default branch. That
Fastfile must recognize the Share extension or it will reject the IPA even
with valid profiles. Check that Runner and Share have the matching group in
the signed app and that the Share extension has no push keychain entitlement.

No credential migration is needed. Runner's bundle-specific keychain group
stays first, the existing push group stays second, and the notification
extension keeps only the push group. The Share extension has no need for SSH
credentials, the database key, or the push key.

## Verification

Run the Swift storage tests on a Mac from the repository root.

```sh
mkdir -p build/share-tests
xcrun swiftc ios/ShareExtension/ShareInbox.swift ios/ShareExtensionTests/main.swift -o build/share-tests/inbox
build/share-tests/inbox
```

The standalone macOS test exercises the inbox with normal macOS temporary
file protection. Runner and the extension use Complete Protection on iOS.

For each platform, test once from a terminated app and again while it is in
the background. Share a screenshot from Photos into an image-capable chat
with an existing draft. Verify lock precedes the picker, the old draft remains,
and there is no prompt until Send. Repeat with a text-only agent and cancel.
Share a URL and multiline text, cancel terminal review, and check the terminal
is unchanged. Share a file, browse to a folder with a name collision and check
the existing file is unchanged. Reopen the app to check for replay.
