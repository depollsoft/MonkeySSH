# Nearby sync and recovery

## Pair devices

Nearby sync is an opt-in MonkeySSH Pro feature on macOS, iOS, Android, Windows and Linux. It needs
no SSH host, MonkeySSH account, or cloud service. Each paired device keeps a
copy of your library. A phone can carry an edit from a tablet to a third device
even if those two devices are never open together.

1. If you have Pro and important data, use **Settings → Import & Export →
   Export app data** to save an encrypted backup. Keep its passphrase separately.
   On a device without a backup, use **Merge both libraries** to keep local items.
2. Connect both devices to the same local network over Wi-Fi or Ethernet.
   Keep MonkeySSH active and unlocked. In **Settings → Import & Export**,
   choose **Nearby sync → Start group** on a device with Pro. To add another
   device later, use **Pair another device** on any member.
3. On the other device, open **Nearby sync**. On Windows and Linux, use **Enter code**
   as described below. On a device with a camera, choose **Scan code** and
   scan the QR directly from your own device. Select **Preview libraries**.
   Allow camera and local network access when prompted. On Mac, stop screen
   sharing and recording before choosing **Show code** or **Use camera**.
4. Compare the item counts and choose which library to keep. Leave both apps
   open while MonkeySSH checks the counts and again when you confirm.
5. Tap **Sync now** to check the connection. A reply means another paired device
   committed an exchange. It only confirms that peer. Check each device if
   you have several.

### Share Pro across your own devices

Buy or restore Pro on an iPhone, iPad, Android device or the Mac App Store
version. Your other devices, including MonkeySSH Direct on Mac, can join
without buying again. The direct Mac build supports both camera and text
pairing. It keeps a separate library from the Mac App Store version.
Update both apps before pairing.
**Joining also shares your SSH credentials.** Only pair devices you control.

Each device with a store purchase shares access for up to 30 days after a
successful purchase check. Other devices can pass on the remaining time.
For example, if your laptop syncs with your phone today and with your PC
ten days later, the PC gets up to 20 days. It never needs to meet the phone
directly. A verified lifetime purchase also needs to stay in touch with the
group at least every 30 days.

If a purchase ends or its device leaves, the other devices stop counting that
source as the news reaches them. When a device leaves offline or is lost,
the last grant expires on its original schedule. A second active source
keeps access available. Leaving on a device that uses shared Pro removes
that access immediately. Your own store purchases stay yours.

If all sources expire, library sync pauses. Open MonkeySSH on a purchase
device with store access, then sync the paired devices again. **Check for Pro**
requests a refresh without having to pair again. Discovery and purchase checks
can continue while the library is paused, only while unlocked and in the
foreground.

### Pair without a camera

On the paired device, select **Show text code** below the QR. On the new device
choose **Enter code** and type the seven groups of eight characters. Spaces
and capitalization are optional. A checksum catches typing errors before
**Preview libraries**. Both devices need the text-code option for this method.
The QR works with existing groups. To read the code with VoiceOver or
TalkBack, use headphones, then choose **Screen reader access → Allow reading**.
You can navigate the seven groups individually. Access ends when you hide
the code or switch away from the app.

**Treat both forms of the code like a private key.** Each contains the reusable group secret.
Anyone who copies it can join the group and read or change your library when
reachable. Never scan a code sent to you by someone else. Don't save a screenshot
or include one in a bug report. Android requests screenshot protection on both the
QR display and the scanning device. On iOS the app hides both during detected screen recording or
mirroring, but a still screenshot can capture it. On Mac, Windows and Linux, screenshots and
recordings can include pairing information. Losing focus hides the code and
camera preview. Confirm again to show them after returning to the app.

### Choose what to keep on first sync

The joining device reads encrypted copies from nearby members without sending
any of its own records. **Initial sync** shows how many members replied, the
counts on each side and how many items match exactly. An exact match includes
the creation time, shared fields and links to other records. Separately created
or edited copies can appear twice, even when the names match.

- **Merge both libraries** keeps each exact match once and all other items
  from both sides. This is the default. Select **Join group** to proceed.
- **Use this device’s library** keeps the joining device's items and marks
  group-only items in the preview for deletion. Those deletions reach other
  devices as they sync.
- **Use the existing group’s library** replaces the synced items on the
  joining device. Items unique to that device are deleted locally without
  being shared.

For either replacement, select **Continue**, check the removal count and
confirm the replacement. Deleting a host also removes its local chat history
and drafts. Keep an encrypted backup on each affected device. You can cancel before
confirming and stay unpaired.

The preview covers the members that replied. A member that was offline can
bring additional items or conflicting edits later. For the most complete
preview, sync your existing devices with each other first. If no member
replies, try again with a paired device open and unlocked. MonkeySSH checks
both libraries again before joining and asks you to review any changes.
Already paired devices continue syncing normally.

## What moves

| Shared | Stays local |
| --- | --- |
| Hosts, project names and directories, folders, jump host links, passwords, SSH keys and saved key passphrases | Trusted SSH host fingerprints, agent forwarding grants, device security and app settings |
| Snippets, folders, connection commands, saved forwarding rules | Command approvals, snippet usage and last connection times, automatic forwarding approvals |
| Changes and deletions of those records | Sessions, agent chats and drafts, files, notification preferences, telemetry choices |

Each host's projects sync in order with its startup settings, including the
default project, light and dark theme selections, and the choice of Plain
SSH, tmux or MonkeyMux. Encrypted host exports and full backups include
the same list. Sync sends theme IDs, so a custom theme needs to be installed
on the other device. The directories refer
to paths on the remote host. Their files and running sessions stay there.
Update all paired devices to the version that supports projects before
syncing. Existing groups keep their pairing codes.

A received auto-connect command needs local review. Received snippets have
auto-execute off and received forwarding rules have auto-start off. If you
have enabled agent forwarding and another device changes that host's endpoint,
turn off forwarding locally before accepting the change.

If sync would change or delete a host while a session still uses its route,
the update waits. Disconnect affected sessions, including those using a changed
jump host, and tap **Sync now**. This preserves running terminals and prevents
a forwarding rule from using the old destination.

## Timing and conflicts

Opening or unlocking the app starts local discovery. A newly discovered peer
triggers an exchange. Changes trigger another check after a one-second pause.
During foreground use the app also retries every minute. **Sync now** requests
an exchange with discovered peers. Both checks restart discovery if the
local IP address changes. If no one replies, keep both apps open,
check local network permissions, and avoid guest Wi-Fi that isolates devices.
Nearby sync uses private IPv4 networks with Bonjour or Android network
service discovery. Locking the app or putting it in the background stops sync.
On Mac, Windows and Linux, keep the MonkeySSH window focused while syncing.
On Windows, use a physical Ethernet or Wi-Fi adapter and allow MonkeySSH
through the firewall on your trusted private network. Linux discovery uses
Avahi on the system bus and a private IPv4 address on a physical Wi-Fi or
Ethernet adapter. If no peers appear, check that `avahi-daemon` is running
and that the network permits multicast DNS. Keep your desktop keyring unlocked. If permission was
denied, check **System Settings → Privacy & Security → Local Network** and
**Camera**. You can use a text code without granting camera permission.

Different fields on the same item can merge. Rename a host on your phone and
update its password on a tablet, and both edits survive. If both devices change
the label differently, **Review conflicting edits** asks which label to keep.
Independent changes to other fields survive that choice.

Connection details travel together so a password change cannot silently go to
a concurrently edited address. SSH key material, startup settings and the
endpoints of a forwarding rule also stay together within their respective
records. Deleting an item that another device edited or still needs prompts
for a decision. Keep both devices open during resolution. A new change to
the disputed field invalidates an earlier choice. If two changes create a loop
in jump hosts or folders, choose which link to remove. The Import & Export
entry in Settings flags pending conflicts and sync problems.

A sync library must fit in a 5 MiB encrypted frame. If it gets too large,
save a recovery archive first, then remove unnecessary data. The limit
includes deletion markers. A preview holds up to 10 MiB of distinct records
and their revisions across all replies. When that limit is reached, sync
the existing devices with each other before trying again.
If enough old markers accumulate, create a fresh
group after every device has caught up and you have saved a backup.

## Recovery and leaving

Backups are separate, passphrase-encrypted `.monkeysshx` archives. Use
**Export app data** and save a dated copy in Files, iCloud Drive, Google Drive,
or another destination available in the system picker. The export is manual.
Synced deletions can reach every paired device, so keep older backups.

Use **Import app data** to recover an archive. Replacing the library removes
this device's sync enrollment. Merging into a paired device can propagate
restored records. Archives never grant membership in a sync group.

**Leave sync group** removes this installation's pairing secret and version
history, keeping its library. Other devices remain paired. If a device or code
is lost, leave the old group on all remaining devices, then create a fresh group
and pair them again. There is no remote wipe.

## Implementation and verification

The app advertises `_monkeyssh._tcp` with a fresh random name and truncated
HMAC per foreground session. The operating system may also advertise its
mDNS host name. The listener binds to a private address on a supported
Wi-Fi or Ethernet interface. Discovery filters likely peers. Authentication
happens on the TCP connection. Both sides generate ephemeral X25519 keys,
reject an all-zero shared secret, and use HKDF-SHA256 over the shared secret
and random 256-bit group key. The ordered public keys and advertised name bind
the session. Each side sends a small authenticated proof with the sync schema
version before opening the library. Both versions must match, and complete
records must have the agreed columns. Update both apps if they disagree.
The proof deadline is four seconds. The transfer gets another 20 seconds. AES-256-GCM frames use fresh nonces and bind the role and protocol step
as associated data. A complete encrypted snapshot is limited to 5 MiB.
During pairing the joining device only browses. Its authenticated proof
requests a preview and it sends an empty library frame. The responding device
skips the merge. Older versions can safely merge the empty frame. Current
versions exclude preview receipts from the last successful sync time.
Regular sync receipts follow committed transactions. Keep deletion markers so devices that
have been offline can distinguish deleted records from new ones. Each exchange
sends the full library. This protocol should receive an independent security
audit before general release.

An optional `p: 1` in the authenticated proof negotiates a separate source
exchange before the library. Peers without it can still sync with devices
that already have Pro. Each source uses its group writer ID and advances its
own revision on renewal or withdrawal. Relays forward remaining milliseconds,
never more than 30 days. A zero duration withdraws the grant. A newer
revision takes precedence and equal revisions can only shorten access.
The encrypted device-local map keeps expired revisions to reject stale
updates. Neither receipts nor store identifiers travel. The protocol trusts
paired members to report purchases honestly. It does not independently
validate another device’s purchase with the store.

Both sides must confirm access before sending libraries. A preview sends
no grants. The joining device rechecks access before committing the reviewed
library and its source map together. Backups exclude both membership and
billing state.

The device stores enrollment and per-row metadata under the existing encrypted
database secret mechanism. A stable portable identity maps to installation-local
SQLite IDs. A version vector tracks each independent field or related set of
fields. A record-wide vector orders deletions against edits. Snapshots from
the same schema without field history use that record-wide vector for each field.
Encrypted field hashes detect changes without storing a second set of credentials.
Deletion markers propagate through other members. Merge runs against a fresh
local read inside a Drift transaction. Unresolved conflicts, missing dependencies and
unreadable secrets abort the transaction.

Before release, test with macOS, iOS, Android, Windows and Linux devices using disposable
credentials. Check pairing in each direction, denied permissions, background
and lock during transfer, rejoining after restarting both apps, concurrent
edit versus delete, and a third device catching up through the second. Restore
an archive to a clean installation and verify it needs a new pairing.
