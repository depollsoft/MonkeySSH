# Agent account usage

Agent Management starts account usage checks as soon as installed agents are
discovered, alongside upstream version checks. Windows version probes and
upstream metadata lookups run with up to four workers per batch. POSIX version
probes and usage readers also run concurrently. Usage
checks do not block installation or update controls. Refreshing the screen or
re-checking a runtime requests usage again. In Agent Management, usage is shown only for
agent CLI rows; ACP adapters show installation and version information. These
are account allowances, not usage attributed to an individual conversation.
Overlapping usage requests for the same installed rows and executable paths
share one in-flight check, including retryable failures. Changed selections wait
for the active check and then request their own results. Cached usage is reused
only for the same SSH session and agent executable path. Agent Management does not
ask ACP adapters for usage. A native chat does, see
[Limits an agent reports in its chat](#limits-an-agent-reports-in-its-chat).

Every supported agent has a reader:

| Agent | Source and reported information |
| --- | --- |
| Claude Code | Existing host OAuth credentials and the account usage endpoint. Reports the plan's five-hour session limit when it has one, weekly, and model-specific windows, including Fable weekly allowances and banked resets when returned. |
| Codex | Installed CLI's `account/rateLimits/read` app-server method. Reports every returned bucket and the banked reset balance. Redemption requires a separate, confirmed action. |
| Copilot CLI | Installed CLI's `account.getQuota` stdio method. Reports allowances, unlimited categories, resets, and paid overage availability. |
| OpenCode | Its saved provider accounts (OpenCode 2 through `opencode auth export`). Reads the applicable provider quota endpoint for each account. For an OpenCode 2 Console sign-in, OpenCode's own `experimental.usage.limits` operation (OpenCode 2.2+) reports the Go plan's five-hour, weekly, and monthly meters and the workspace's spending budgets. |
| Antigravity | Installed CLI's `agy -p /usage --output-format json` (1.1.11+, run with `AGY_CLI_DISABLE_AUTO_UPDATE=1`), with fallback to a running local `LanguageServerService` on older CLIs. Reports all enabled quota groups and reset times without starting an agent turn or reading tokens directly. |
| Cursor Agent (deprecated) | Its existing access token and `DashboardService/GetUsageLimitPolicyStatus`. Reports access restrictions and the supplied reset time. Does not infer a percentage or remaining allowance from that status. Cursor CLI is now Grok Build. |
| Pi | Its saved provider accounts. Reads the applicable provider quota endpoint for each account. |
| Hermes | Its saved provider accounts and credential pool, deduplicated by credential. Includes Nous subscription, purchased-credit balances, and member spending caps when reported. |
| OpenClaw | Installed CLI's `status --usage --json`. Preserves provider quotas, supported USD billing figures, resets, and individual provider failures. |
| Muse Code | Installed CLI's `muse usage --json` (Muse 1.4.13+), run with `MUSE_NO_AUTO_UPDATE=1`. Reports the current subscription window and the weekly allowance. Muse needs its keychain entry, so a locked macOS keychain over SSH reports an unavailable check. |
| Grok Build | Installed CLI's `grok --no-auto-update usage --json` on Grok Build 2.0+ (reports weekly or monthly plan limits and on-demand spending), falling back to `$GROK_HOME/auth.json` and the credits billing endpoint on Grok 1.x or shell-route installs. Keeps on-demand spending and prepaid balances separate. |

The OpenCode, Pi, and Hermes readers support Anthropic OAuth, OpenAI/Codex OAuth,
GitHub Copilot OAuth, Google Antigravity/Gemini CLI OAuth, OpenRouter keys, and
Nous OAuth where those credentials are present in the tool's store. Other saved
providers explicitly report that their quota is not available through this
reader. A failed provider does not hide successful providers. Multiple saved
accounts for a provider receive anonymous account numbers; no emails or account
identifiers return to the app.

The credential stores are OpenCode 2's database, read with
`opencode auth export --standalone` (a private server, so no background service
is left running), OpenCode 1's `$XDG_DATA_HOME/opencode/auth.json`
(default `~/.local/share/opencode/auth.json`), used when the installed OpenCode has
no `auth export`, Pi's
`$PI_CODING_AGENT_DIR/auth.json` (default `~/.pi/agent/auth.json`), and Hermes's
`$HERMES_HOME/auth.json` (default `~/.hermes/auth.json`, or
`%LOCALAPPDATA%\hermes\auth.json` on Windows, as Hermes itself does). These readers inspect
saved accounts, including inactive accounts. OpenCode 1 also honors its
`OPENCODE_AUTH_CONTENT` override before reading the file; OpenCode 2 ignores it. They do not resolve project-specific
configuration, run key-generating shell commands, or discover keys supplied only
through other environment variables or an external credential plugin. An empty saved
store is reported as such, not as zero usage. Unreadable or malformed stores
report an unavailable check; UTF-8 byte-order marks are accepted.

Claude also supports `CLAUDE_CODE_OAUTH_TOKEN`, `CLAUDE_CONFIG_DIR`, and the default
macOS Claude Code keychain entry. Cursor supports `CURSOR_AUTH_TOKEN`, its default
macOS keychain entry, and its platform-specific auth file. Grok uses `GROK_HOME`
or `~/.grok`. Expired tokens require signing in through the agent itself; the
direct credential reader never refreshes tokens or changes authentication configuration.
Claude and Cursor environment-token overrides bypass credential files and
keychain reads, including when those stores cannot be read.
The installed CLIs may maintain their own authentication sessions when queried.

Successful snapshots are reused for ten minutes for Claude and Pi, and five minutes
for other agents, within the same SSH session and executable path. Opening Agent
Management reuses them too; its refresh button and pull-to-refresh read again
anything older than 30 seconds, and still wait out a rate limit. Reading one
agent preserves the other agents' cached snapshots and reset markers. Sign-in
and transient failures remain retryable unless throttling is active.

HTTP `Retry-After` is retained as a sanitized relative duration, accepting seconds
or an HTTP date and bounding malformed/extreme input to at most seven days.
Rate-limit cooldowns start at five minutes, then grow to 10, 20, and 30 minutes
on repeated throttling; a longer server deadline wins. Cooldown metadata is
bounded and shared per saved host and agent, so switching windows, opening Agent
Management, changing an executable path, or reconnecting cannot immediately
repeat the blocked check. Quota values themselves remain session-scoped. Manual
refresh and elapsed quota resets do not bypass an active cooldown, including
partial multi-provider responses. A fully successful response clears backoff;
unrelated or partially failed responses cannot shorten it.

The manager shows the next allowed usage-check time. This is a usage-endpoint
throttle, not an indication that the account's model allowance is exhausted.
No extra live request is needed to display the retry time. Cooldowns and caches
stay in memory only; no credentials or raw response headers are persisted.
A passed quota reset can bypass an otherwise fresh success snapshot once, but
never a throttle. The screen
shows when usage was checked and labels past reset times without claiming the
allowance has replenished. Missing reset times remain explicit. Rows with many
quotas show a count of additional details that are available by expanding the row.
Failed provider notices also stay compact until expanded. A single screen-level
live region announces when account usage checks finish.

Percentage quotas include a bar filled to the percentage remaining. Exhausted
allowances show an empty bar; unlimited and unknown allowances have no bar.

The remote reader requires Node.js and uses built-in libraries. No package is
installed or updated. Codex, Copilot, Antigravity (1.1.11+), Muse, OpenCode 2,
and OpenClaw start temporary read-only CLI processes without sending prompts.
Older Antigravity CLIs fall back to an already-running local language server. Requests and subprocesses have time limits. Windows
receives the reader through SSH standard input to stay within command-line limits.
The Windows launcher loads the same user profile PATH as version detection,
including fnm, and falls back to Node beside a detected agent launcher. If Node
cannot be found, the row reports that requirement explicitly. npm `.ps1`, `.cmd`,
and `.bat` launchers run through PowerShell with a process-local execution-policy
bypass, matching version detection.
POSIX hosts likewise report missing Node.js separately from provider failures.

Abandoned agent probes explicitly close their SSH channels, including commands
that ignore end-of-input and channels that finish opening after a timeout.
This prevents those probes from retaining session slots on the SSH connection.
If every agent reports `SSHChannelOpenError`, the failure precedes agent
execution. Reconnect the host to test with a fresh SSH connection; signing in to
an agent does not resolve a channel-open failure.

Credentials, raw responses, and provider error text stay on the SSH host. Only
normalized quota figures and status records return to MonkeySSH. Usage is not
persisted or sent to telemetry. Diagnostics record built-in agent IDs, statuses, window/notice counts, aggregate
status counts, platform, connection ID, and exit status, never quota figures or
credentials. Provider endpoints that are not
public API contracts can change independently of MonkeySSH; failures remain
visible and can be retried.

## Using a banked reset

A scheduled refill and a one-time reset are separate. Agent Management shows
positive reset counts next to the affected account. Expand the row to review
options before reaching the limit. When an allowance runs out, the row shows
its action automatically. A throttled usage check does not mean the allowance
ran out. No check, notification or retry spends a credit.

- **Codex** offers **Use reset** when the CLI reports an available, unexpired
  `codexRateLimits` credit and a main allowance has less than 80% remaining.
  Confirm the one-credit cost after reviewing any scheduled refill and expiry.
  The host chooses the earliest expiring eligible credit, reads the account
  again, and checks a digest of the selected credit, count and window state.
  If they still match, that same app-server process sends one
  `account/rateLimitResetCredit/consume` request with the specific credit ID
  and an idempotency key. The ID stays on the host. The app refreshes usage
  after the attempt, including an uncertain result, without retrying the write.
  See [How resets work in Codex](https://help.openai.com/en/articles/20001498-how-resets-work-in-codex).
- **Count-only and saved ChatGPT accounts** open [ChatGPT Usage](https://chatgpt.com/settings/usage).
  OpenCode, Pi and Hermes keep each saved account's reported balance separate.
  Check that the browser has the right account selected. These rows never
  redeem against the host's default Codex sign-in.
- **Claude Code** shows usable five-hour, weekly, Fable and full resets by
  count, coverage and next expiry. The host asks the existing OAuth usage
  endpoint for the optional `cedar_ember` block. It excludes spent, paused,
  future, expired and unusable grants. The provider can label a Fable reset
  as full or weekly. The reader uses `gives_back_weekly` and `clears` to
  distinguish it. Restoring Fable can also refill a five-hour allowance
  without clearing the general weekly meter. See
  [Anthropic's reset guide](https://support.claude.com/en/articles/17007452-what-is-a-limit-reset)
  and [T3 Code's implementation](https://github.com/pingdotgg/t3code/blob/main/apps/server/src/provider/claudeResetCredits.ts).
- **Claude redemption** uses the earliest expiring eligible grant of the
  selected type and coverage. A grant that requires exhaustion becomes
  available only once a covered limit is reached. A separate confirmation shows its effect and refill.
  The host rechecks the same login, organization, credit and limits before
  one claim. It sends a stable request ID for the same unit of a grant. The
  account and grant identifiers stay on the host. These are undocumented
  provider interfaces and may change.
- **Saved Anthropic accounts** in OpenCode, Pi and Hermes report balances
  separately and open [Claude Usage](https://claude.ai/settings/usage) for
  redemption. The same fallback applies when a Claude Code login lacks an
  organization in its account config or uses an environment token override.
  A missing inventory leaves ordinary usage intact. Check the account in the
  browser and refresh after redeeming there. Other providers retain their
  scheduled refill information. MonkeySSH never buys a reset or enables overage.

Both Agent Management and native chat have a **Dismiss reset offer** control.
In the manager, expand a dismissed row to use its reset options again.

Native chat checks for a matching reset only after the visible agent rejects
a prompt with a usage limit error. The check uses the active connection and
provider, respects cooldowns and the 30-second refresh floor, and requires a
matching exhausted window. Fable, Opus and Sonnet errors are scoped to their
own model budgets. A generic error from Fable checks the Fable budget.
When an account reports separate Fable versions, only the active version
can match. Hermes provider prefixes can use a colon or slash. If a recently
cached reading predates the failure and shows no usable reset, the chat
can check once more after the refresh floor while the failure is current.
Ambiguous saved accounts, unrecognized providers, generic throttling and
expired windows produce no offer. Both providers require a positive balance.
Claude needs a grant that covers the failed budget and any other exhausted
main limits. The narrowest matching reset is offered first.

Dismissing the notice leaves the failed turn in place. Changing the model,
retrying or leaving the chat clears the offer. A confirmed attempt reloads
usage even after dismissal and with usage rings disabled. Usage rings alone cannot
trigger it. Plain terminal panes have no structured prompt failure to match,
so the app leaves their output alone. Agent Management remains available.

## Limits an agent reports in its chat

An ACP agent that advertises `quota` (an unstable draft of the protocol; Claude
Code with `claude-agent-acp` and Codex with `codex-acp` do) tells its chat the
account's limits. The app asks with `quota/status` when a session becomes ready,
after sign-in or sign-out and after a reconnect. The agent sends
`quota/status_update` when the figures change, so nothing polls.

- **Usage limits** in the chat's menu lists every pool and meter as the agent
  names them, with a link to the provider's page when it is an `https` address.
  It appears once the agent reports a limit. It is part of the free chat, like
  the agent's own `/usage`.
- A turn that ends with `Quota exceeded` (`-32003`) says which limit was reached
  and when it resets, in the time of this device, as far as the agent told.
- An agent that answers `quota/status` with an error has no known limits, and
  the menu entry goes away.

The figures stay in memory with the session. They never reach diagnostics or
telemetry, which only count pools.

## MonkeyMux usage rings · Pro

Claude Code, Codex, Muse Code, Antigravity, Grok Build, and Pi can show remaining account
allowances around the current agent icon in MonkeyMux's existing bottom bar or
tablet sidebar. **Zero used means a full meter.** As usage grows, the colored arc
shrinks: 23% used leaves 77% filled, and 100% used leaves an empty track.

Only actual reported quotas occupy the circle:

- One quota uses the whole circle. This includes Claude plans without a five-hour
  limit (verified Ultra accounts since October 30, 2026), Codex accounts that report
  a weekly limit but no account-wide five-hour limit, and Grok Build's weekly limit,
  monthly limit, or included credits.
- Two quotas use the top and bottom halves. For Claude Code, Codex, and Muse
  Code, the five-hour allowance stays above the account-wide weekly allowance.
- Antigravity exposes its numerical quota groups as separate, equal segments.
  Group positions use stable label order rather than guessing an active model.
  More than two reported groups divide the circle into additional segments.

There are no dashed placeholders or empty halves for unreported quotas. A
reported zero remains a real empty meter; no reported numerical allowance means
no ring. Provider labels and percentages are available to accessibility services.
Rings add no tap action, percentage label, or bar row. Native-chat badges and
window-switcher gestures are preserved.

**Options > Show usage rings** controls the feature. It defaults on for Pro and
is saved app-wide. Free accounts see the Pro badge and upgrade flow rather than
rings; no usage-ring requests run without Pro. The saved preference loads before
any read, so a stored opt-out cannot briefly start a probe. Losing Pro hides the
rings and stops polling without overwriting the preference.

A visible, connected, foreground icon requests only its agent's quotas. The
initial path/version probe targets that CLI and never fetches upstream version
metadata or installs anything. Claude and Pi refresh normally every ten minutes;
other agents use five minutes. While a native chat on the same host has reported
the Claude or Codex account's limits within that time, the rings use its figures
and skip the read. A report without the account-wide windows the last read had, or
from before a redeemed reset, is not used.
Refreshes honor the shared cache and longer provider
cooldowns, with a bounded refresh at a reported reset only when not throttled.
Hiding the bar, covering the terminal route, disabling rings, disconnecting, or
backgrounding the app stops scheduled checks. Already-started requests remain
bounded; late results cannot update a different agent or disposed subscription.
Session identity separates cached quotas after reconnects.

Claude/Codex model-specific caps are not substituted for account-wide quotas.
Grok uses the reported included-credit percentage; on-demand spending caps and
prepaid balances are not mixed into that meter. Antigravity uses the numerical
groups returned by the same reader as Agent Management. Duplicate labels,
unlimited allowances, balances without a total, unreported percentages, and
elapsed resets do not produce a guessed percentage. An elapsed quota is removed
until fresh data arrives, never refilled speculatively.

These are host-account allowances, not consumption attributed to the current
conversation. Pane-local credential overrides are not resolved. Multi-provider
tools need a known active provider. Pi reports the provider through its MonkeyMux
identity extension for terminal panes, or its live model selection for native
chat. Both filter Pi's saved-account quotas to that provider. Rings follow provider
changes and disappear when the selection is unknown. Anthropic
and OpenAI/Codex use account-wide five-hour/weekly limits. GitHub Copilot, Google
Antigravity/Gemini, OpenRouter, and Nous show their reported numerical quotas;
balances without totals and unlimited allowances remain hidden. Failures from
unrelated saved providers do not hide the selected provider's valid quotas.
Reopening the rings during another provider's cooldown retains that same-session
snapshot with its original timestamp, without making another request.
After updating MonkeyMux, restart existing Pi panes so they load the updated
identity extension. Older extensions and unknown providers leave the rings hidden.
Other multi-provider tools remain without rings when the active provider is
unknown. Usage values are not added to telemetry or diagnostics; only the
existing allowlisted paywall feature token is registered.

## Implementation references

- [Codex app-server rate limits](https://developers.openai.com/codex/app-server)
- [Copilot SDK RPC schema](https://github.com/github/copilot-sdk/blob/main/nodejs/src/generated/rpc.ts)
- [OpenCode provider authentication](https://opencode.ai/docs/providers/)
- [Pi authentication storage](https://github.com/badlogic/pi-mono/blob/main/packages/coding-agent/src/core/auth-storage.ts)
- [Hermes account usage readers](https://github.com/NousResearch/hermes-agent/blob/main/agent/account_usage.py)
- [Hermes Nous account schema](https://github.com/NousResearch/hermes-agent/blob/main/hermes_cli/nous_account.py)
- [OpenClaw status command](https://docs.openclaw.ai/cli/status)
- [OpenCode Go limits](https://opencode.ai/docs/go/)
- [Muse Code changelog](https://dev.meta.ai/docs/muse-code/changelog)
- [OpenClaw usage tracking](https://docs.openclaw.ai/concepts/usage-tracking)
- [Antigravity usage command](https://www.antigravity.google/docs/cli/commands/usage)
- [Grok Build billing schema](https://github.com/xai-org/grok-build/blob/main/crates/codegen/xai-grok-shell/src/extensions/billing.rs)

Cursor's reader follows the credential storage and generated Connect RPC schema
in the installed 2026.09.08 CLI. Antigravity's local protocol is also cross-checked
against its CLI and the [CodexBar reader](https://github.com/steipete/CodexBar/blob/main/Sources/CodexBarCore/Providers/Antigravity/AntigravityStatusProbe.swift).
Contract fixtures cover every agent. Live account checks have succeeded locally
for Claude, Codex, Copilot, OpenCode, and Pi. Authenticated live checks for the
remaining providers and Windows hosts still need suitable accounts/hosts.

Claude plans differ in which limits they have. Pro, Max, and Ultra accounts
awaiting verification have a five-hour session limit and a weekly limit; verified
Ultra accounts have only weekly limits. The usage response then carries
`five_hour: null` and no `kind: session` row in `limits`, so no five-hour window is
reported and the ring shows the weekly allowance alone. Like Claude Code's own
`/usage` (2.1.316), the reader prefers the `five_hour` and `seven_day` fields and
falls back to the matching account-wide `limits` row (`session`, `weekly_all`) only
when a field has no reading.

Fable weekly usage comes from the OAuth usage response's `limits` entries with
`kind: weekly_scoped` and `scope.model.display_name: Fable` (also accepts versioned
Fable names). Its `percent` and `resets_at` are displayed directly; no allowance
is inferred from the overall weekly percentage or plan name. This projection
matches the installed Claude Code 2.1.268 `/usage` reader. Accounts without a
reported Fable allowance show no Fable bar. Anthropic describes plan eligibility
in [Claude Fable models on your plan](https://support.claude.com/en/articles/15424964-claude-fable-models-on-your-plan).
Authenticated Fable-specific reads still need verification; the parser and native
preview have fixture coverage.
