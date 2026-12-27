# MonkeySSH Privacy Policy

MonkeySSH is a local-first SSH client. The app is designed to help you connect to servers you configure, manage SSH keys, browse remote files, run coding agents on those servers in native chat or terminal windows, and resume terminal workflows without requiring a MonkeySSH cloud account.

## Information you provide

MonkeySSH stores the connection details you choose to save, such as host names, ports, usernames, labels, snippets, port-forwarding rules, trusted host keys, and SSH keys. These records are stored on your device so the app can connect to your hosts and restore your workspace.

When you connect to a server, your device sends the information required by SSH, SFTP, and port-forwarding protocols directly to the server you selected. MonkeySSH does not operate an SSH proxy for these connections.

## Credentials and keys

Saved credentials and private keys are stored locally using platform security features where available. MonkeySSH supports PIN and biometric app unlock to help protect local app data. You are responsible for the servers, accounts, and keys you add to the app.

## Desktop updates

MonkeySSH Direct for Mac and the Windows and Linux builds from GitHub Releases
check GitHub for a stable release
by default. GitHub and its download providers see the network address and the
requested release files. When verifying a download, the updater also requests
public signing metadata from Sigstore. No saved hosts, SSH credentials, session
content or account identifiers are sent. Turn off future automatic checks in
**Settings → About**. You can still check and update manually.

## Nearby sync

If you enable nearby sync, MonkeySSH advertises a temporary service name and port
on your local network while the app is open and unlocked. Devices on that network
can see the advertisement, network addresses and any local host name published by the operating system. Paired devices exchange encrypted
copies of hosts, passwords, SSH keys and passphrases, snippets, folders, forwarding
rules and their change history directly. Each group member can read and change
those records. Paired devices also share Pro access. They exchange a group-specific
device identifier, a revision number and the remaining time for shared access.
They do not exchange store receipts, payment details or account identifiers.
While library sync is paused for lack of Pro, paired devices can still discover
each other and check for renewed access. MonkeySSH operates no relay or storage
for this feature.

When you preview a group, the joining device receives encrypted copies from
responding members to compare the libraries locally. It sends none of its
records during the preview. Canceling leaves the device unpaired.

The pairing QR code and its text equivalent contain the same group secret.
Protect them like a private key. Stop screen sharing and recording before
pairing on a Mac. The app hides pairing information when the window loses focus.
Leaving the group deletes the pairing information on that device. Other devices
keep their copies. If the code is exposed, form a new group on your trusted devices.
An encrypted backup saved through Files is stored by the destination you choose.

## Files and clipboard

If you use SFTP, remote editing, transfer bundles, clipboard sync, agent attachments, or document import/export features, MonkeySSH processes the files or text you select to complete that action. File and clipboard data is handled for the requested transfer, attachment, or edit operation and is not sent to MonkeySSH-operated cloud services.

## Coding agents

Native agent windows and terminal launches run coding agents that are installed and signed in on your own server. Prompts, attachments you add, permission decisions, and the agent's responses travel over your SSH connection between your device and that server. The agent and its provider handle model requests under their own terms; MonkeySSH does not relay agent conversations through MonkeySSH-operated services.

When you run a command in a native chat, `!` sends the command, exit status and visible terminal text to the agent when the command finishes. Use `!!` to run it on the same server without sending it to the agent. Both modes save an encrypted text snapshot on this device for that chat window. Resuming an agent session in a new window does not carry over those snapshots. Snapshots can include sensitive output. MonkeySSH keeps up to 20 runs per chat and 200 across the device, excludes them from migration transfers, and removes them when you delete the chat or its saved host.

MonkeySSH saves an encrypted copy of your native chats on this device, so that a chat shows at once when you open the app again and your server sends only what is new. A copy holds the conversation, including tool output and attachments shown in it. MonkeySSH keeps up to 64 MB of copies, each for up to seven days after it was last updated. They stay on this device, and backups and migration transfers leave them out. MonkeySSH removes a copy when you close, archive or delete the chat on this device, or delete its saved host.

While an agent runs in a native window, MonkeyMux keeps the older part of a long conversation in files on your own server, in `~/.monkeyssh/history`, so that you can scroll back to the first message. These files are not encrypted. Only your account on that server can read them. They take up to 512 MB for each running agent, and past that the oldest messages are dropped. MonkeyMux deletes them when the agent ends. If it was interrupted before it could, the next agent that needs such files deletes what was left.

Agent Management runs package-manager commands (npm, pipx, Homebrew, or the agent's own update command) on your server over SSH to install, repair, or update agents. Those commands download packages from the corresponding registries from your server, not from your device. Version checks query the same registries from your server. When you open an agent's changelog, your device reads that agent's public release notes from GitHub or the agent's own website. As with any web request, that site sees your device's IP address.

## Purchases

If you purchase MonkeySSH Pro, Apple or Google processes the transaction through the applicable app store. MonkeySSH receives purchase entitlement information from the store so it can unlock Pro features. Payment details are handled by Apple or Google, not by MonkeySSH.

## Diagnostics and analytics

MonkeySSH does not include third-party advertising SDKs. Analytics and crash reporting are off by default. If you enable "Share analytics and crash reports" in Settings, MonkeySSH uses Firebase Analytics and Firebase Crashlytics to collect anonymous feature usage events and sanitized crash reports. This data helps understand which broad app areas are used, where setup or connection flows fail, how often terminal/SFTP/window-switching/agent-launch features are used, and where crashes happen.

Analytics events use coarse labels and buckets, such as feature names, auth-method category, error category, duration bucket, file-count bucket, size bucket, multiplexer backend, agent tool type, and purchase result category. Analytics and crash reports do not include hostnames, usernames, IP addresses you configure, commands, terminal output, remote file paths, file names, tmux session or window names, clipboard contents, passwords, passphrases, private keys, tokens, or raw SSH/SFTP/tmux data. You can turn sharing off in Settings; when it is off, MonkeySSH disables analytics and crash collection in the app.

App store platforms may also provide aggregate crash, purchase, and usage information to developers under their own privacy policies.

## Push notifications

"Notify me when the app is closed" is off by default, and until you turn it on the app does not contact Firebase Cloud Messaging or Firebase App Check. When you turn it on, your device gets a push token from Google Firebase Cloud Messaging. It sends that token, its platform (iOS or Android) and a one-time app attestation from Apple App Attest or DeviceCheck, or Google Play Integrity, to a MonkeySSH Firebase Function, which can therefore see your device's IP address. The function returns the token in sealed form (encrypted with a key only the function holds) together with a random device identifier; this is renewed about once a week. Your device gives the servers you connect to the sealed token, the device identifier, a public encryption key and an opaque reference for each saved server. While connected it also tells each server whether you are looking at it, and, on Android while the app keeps running in the background, which alerts the app is showing itself, so the server does not notify you twice. When an agent on one of those servers needs you, the server sends the sealed token, a coarse event kind (such as "approval needed" or "turn finished"), and a payload encrypted to your device to the function, which forwards it through Google Firebase Cloud Messaging and, on iPhone and iPad, Apple Push Notification service. Only your device can decrypt the payload: it holds the server reference, the multiplexer session name and window number to open, the event kind, the time, the coding agent's name when known, and the window's title as the app's window list shows it, so the notification can say which window it is about. A window title is whatever the agent, the program or you named the window, such as an agent's short summary of its task or a folder's name. No prompts, agent replies, or terminal output are included. The function and these push services can see the sealed token, the event kind, the time, and the server's IP address. The function keeps no database. Google Cloud keeps its request logs, which include IP addresses, for no more than 30 days, and the function's own logs record only the outcome, the event kind, the platform and push-service error codes, for up to 30 days. Servers drop a registration they have not seen refreshed for 30 days, and the function stops accepting a sealed token after 90 days. Turning the feature off removes your registration from servers that are reachable (and from the others the next time you connect to them), deletes the push token (retrying if you are offline), and deletes the key needed to read any notification still in flight.

When push is on and an SSH Live Activity is running on iOS, the app can also send its temporary update token to the same function. The function seals it in the ticket and uses it to forward the same encrypted event to the Live Activity. The SSH server cannot read this token. The Live Activity can show the agent, window title, saved server label and workspace on your Lock Screen and Dynamic Island. Working and waiting counts are calculated on your device and stay there.

## Permissions

MonkeySSH may request device permissions only when needed for a feature you choose to use, such as:

- biometric authentication for unlocking the app
- files, documents, or photo library access for import, export, upload, download, transfer packages, and agent attachments
- camera access to scan a nearby sync pairing code, and local network access to find and sync with paired devices
- camera, microphone, and location access for pages in the in-app browser that you explicitly allow
- the current Wi-Fi network name, only when a host is configured to skip its jump host on networks you list
- notifications or Live Activities for connection status, terminal alerts, and agent activity such as a finished turn or a pending permission request

You can manage these permissions in your device settings.

## Data deletion

You can remove saved hosts, keys, snippets, settings, transfer bundles, and other local app data from within the app or by deleting the app from your device. Data stored on remote servers must be managed on those servers.

## Contact

For privacy or support questions, open an issue at:

https://github.com/depollsoft/MonkeySSH/issues
