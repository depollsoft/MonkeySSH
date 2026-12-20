package main

import (
	"path/filepath"
	"regexp"
	"slices"
	"strconv"
	"strings"
	"time"
)

// acpSteeringMinVersions lists the minimum backend ACP adapter versions that
// support mid-turn prompt steering with host-owned idle fallback.
// Keep aligned with docs/agent-contract.json.
var acpSteeringMinVersions = map[string]string{
	"@agentclientprotocol/codex-acp":        "2.4.0",
	"@agentclientprotocol/claude-agent-acp": "0.64.0",
}

// piAllowedUsageProviders are the model provider ids MonkeyMux exposes as
// window metadata for Pi usage tracking.
// Keep aligned with docs/agent-contract.json.
var piAllowedUsageProviders = map[string]bool{
	"anthropic":          true,
	"openai":             true,
	"openai-codex":       true,
	"github-copilot":     true,
	"google-antigravity": true,
	"google-gemini-cli":  true,
	"openrouter":         true,
	"nous":               true,
}

// agentDescriptor is everything MonkeyMux knows about one supported agent CLI.
// Each optional sub-struct feeds one feature area; a nil sub-struct or empty
// field means the agent is deliberately outside that feature, so lookups read
// absence as "not supported" rather than consulting a second table.
type agentDescriptor struct {
	identity     agentIdentitySpec
	launch       agentLaunchSpec
	hooks        *agentHookSpec
	sessions     *agentSessionSpec
	titles       *agentTitleSpec
	lifecycle    *agentLifecycleSpec
	acpPreflight func() error
	// wheelProfile governs wheel acceleration for a TUI that ramps scroll
	// speed itself. It is keyed on the agent only because that is how the
	// window learns which TUI it runs.
	wheelProfile *wheelAccelerationProfile
}

type agentIdentitySpec struct {
	// commandNames are the lowercase process basenames (without .exe or .js)
	// that identify the agent; commandNamePattern matches generated names.
	commandNames       []string
	commandNamePattern *regexp.Regexp
	// processArgSubstrings are lowercase substrings in a process's command line
	// that identify wrapped or Node/Python invocations of the agent.
	processArgSubstrings []string
	// titles and titlePrefixes classify a normalized terminal title: an exact
	// match or a prefix (which ends in the separator that follows the name).
	titles        []string
	titlePrefixes []string
	// extraPushTitleAliases are additional normalized names suppressed in push
	// notifications beyond titles, commandNames, and the canonical tool id.
	extraPushTitleAliases []string
	// acpProviderIDs are the built-in ACP provider ids (builtin:...) that host
	// the agent.
	acpProviderIDs []string
	// preserveExecutableAlias keeps the running command alias (e.g. opencode2)
	// in CurrentCommand instead of collapsing it to the canonical tool id.
	preserveExecutableAlias bool
}

type agentLaunchSpec struct {
	// executable is how a restore relaunches or resumes the agent. An empty
	// executable (without customLaunchCommand) means the window restores from
	// recorded CommandLine/LaunchCommand or as a plain shell.
	executable            string
	executableSearchOrder []string
	permissionFlags       string
	yoloEnvKey            string
	yoloEnvValue          string
	resumeArgument        string
	// continueArgs is appended to launch when resuming with "_continue".
	continueArgs string
	// relaunchContinueArg is appended when relaunching from a recorded
	// CommandLine unless argvResumes reports the command line already resumes.
	relaunchContinueArg string
	argvResumes         func(argv []string) bool
	// wrappedLaunch agents start through `monkeymux agent-launch <tool>`.
	wrappedLaunch       bool
	prepareLaunch       func(ctx *agentLaunchContext) (prefix []string, env []string, err error)
	assignSessionIDFlag string
	sessionIDBlockers   []string
	// rewriteLaunchCommand rewrites a user launch command before
	// rewriteAgentLaunchCommand runs (e.g. Pi's `monkeymux pi-agent` wrapper).
	rewriteLaunchCommand func(command string) (string, bool)
	customLaunchCommand  func(state restoreWindowState, startInYoloMode bool) string
	customResumeCommand  func(state restoreWindowState, sessionID string, startInYoloMode bool) string
}

type agentHookSpec struct {
	// hookIdentity accepts or rejects one agent-identity-hook payload and
	// fills in the id and file the hook reports; nil means no hook.
	hookIdentity func(hook agentHookPayload, identity *agentIdentity) bool
	// hookNotifyArgument agents also report a turn through a JSON argument.
	hookNotifyArgument bool
	// osc1337Prefix and osc1337Handler handle agent-specific OSC 1337 identity
	// markers (beyond the generic MonkeyMuxAgent= marker).
	osc1337Prefix  string
	osc1337Handler func(w *muxWindow, value string)
}

type agentSessionOwner struct {
	id  string
	pid int
}

type agentSessionSpec struct {
	// sessionIDPattern validates ids in the agent's session store.
	sessionIDPattern *regexp.Regexp
	// resumeArgPatterns extract a session id from a running process's argv.
	resumeArgPatterns []*regexp.Regexp
	// fileBacked agents write sessions as files MonkeyMux watches and binds.
	fileBacked bool
	// exactOwnershipOnly skips the pre-launch snapshot for stores that never
	// infer ownership from a newly created file in the same directory.
	exactOwnershipOnly bool
	// existsInStore checks whether a provisional assigned session id has been
	// persisted on disk under home.
	existsInStore func(home, id string) bool
	// readCandidates reads all current store entries for live session watching.
	readCandidates func(home string) []agentSessionCandidate
	// readExactCandidates reads only exact-ownership store entries (e.g. PID
	// registries, locks, or validated top-level conversations) for process
	// snapshots.
	readExactCandidates func(home string) []agentSessionCandidate
	// recentSessionsProvider returns a same-directory recent-session lookup for
	// restore fallback.
	recentSessionsProvider func() func(string) []recentAgentSession
	// filterForCwd filters store candidates against a pane's working directory
	// before taking s.mu (e.g. Claude's encoded-dir + relocation check).
	filterForCwd func(cwd string, candidates []agentSessionCandidate) []agentSessionCandidate
	// probeOpenFiles enables open-file probing for live process ownership.
	probeOpenFiles bool
	// sessionIDFromOpenPath maps an open file path to a session id (or
	// foreignOwnershipAnySession) for foreign-ownership exclusion.
	sessionIDFromOpenPath func(home, path string) string
	// directOpenPathIdentity extracts a direct session id from an open file
	// path during live binding. Returning reject=true rejects the open file's
	// path even if cached candidates exist and suppresses argv-only fallback.
	directOpenPathIdentity func(path string) (id string, reject bool)
	// foreignOwners supplies exact PID->session ownership without lsof probing.
	foreignOwners func(home string) []agentSessionOwner
	// followSessionChanges keeps the live watch active after an exact bind so
	// in-pane rotations (/clear, /fork) update via readRegistryForPID.
	followSessionChanges bool
	readRegistryForPID   func(home string, pid int) agentSessionCandidate
	// periodicFallback resolves an unbound window's session id during periodic
	// metadata refreshes.
	periodicFallback func(workspace string, processStarted time.Time) string
	// needsWindowActivity marks agents whose restore discovery needs window
	// last-activity timestamps when session paths are not yet recorded.
	needsWindowActivity bool
	// customRestoreDiscovery overrides generic restore session discovery.
	customRestoreDiscovery func(restore *serverRestore, processes map[int]processInfo, panePids map[int]struct{}, cache *restoreOverrideCache)
}

type agentTitleSpec struct {
	newReader func() agentSessionTitleReader
	// titleInTerminalWindows enables store-based title lookups in terminal
	// windows as well as native ACP windows.
	titleInTerminalWindows bool
}

type agentLifecycleSpec struct {
	// gracefulShutdown returns a shutdown runner for a CLI window when this
	// agent needs custom teardown on the current platform, or nil to fall back
	// to standard hangup/kill.
	gracefulShutdown func(window *muxWindow) func(deadline time.Time)
	// wrapRestoreResume wraps a restored CLI resume command before fresh
	// fallback.
	wrapRestoreResume func(sessionID, resume string) string
	// postRestoreWatch starts any post-restore watcher for a restored window.
	postRestoreWatch func(s *muxServer, window *muxWindow, options createWindowOptions)
}

var (
	agentIdentityUUIDPattern        = regexp.MustCompile(`^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$`)
	agentIdentityOpenCodePattern    = regexp.MustCompile(`^ses_[A-Za-z0-9]{1,60}$`)
	resumeFlagArgumentPattern       = regexp.MustCompile(`(?:^|\s)--resume(?:=|\s+)(?:"([^"]+)"|'([^']+)'|(\S+))`)
	shortResumeFlagArgumentPattern  = regexp.MustCompile(`(?:^|\s)-r\s+(?:"([^"]+)"|'([^']+)'|(\S+))`)
	loadFlagArgumentPattern         = regexp.MustCompile(`(?:^|\s)--load(?:=|\s+)(?:"([^"]+)"|'([^']+)'|(\S+))`)
	sessionFlagArgumentPattern      = regexp.MustCompile(`(?:^|\s)--session(?:=|\s+)(?:"([^"]+)"|'([^']+)'|(\S+))`)
	sessionIDFlagArgumentPattern    = regexp.MustCompile(`(?:^|\s)--session-id(?:=|\s+)(?:"([^"]+)"|'([^']+)'|(\S+))`)
	conversationFlagArgumentPattern = regexp.MustCompile(`(?:^|\s)--conversation(?:=|\s+)(?:"([^"]+)"|'([^']+)'|(\S+))`)
	resumeSubcommandArgumentPattern = regexp.MustCompile(`(?:^|\s)resume\s+(?:"([^"]+)"|'([^']+)'|(\S+))`)
	museResumeArgumentPattern       = regexp.MustCompile(`(?:^|\s)resume\s+(?:"([^"-][^"]*)"|'([^'-][^']*)'|([^-\s]\S*))`)
	grokUnifiedBinaryNamePattern    = regexp.MustCompile(`^agent-host(?:-[0-9].*)?$`)
)

// agentTools orders the registry for lookups that scan it.
var agentTools = []string{
	"muse", "claude", "copilot", "codex", "opencode", "antigravity",
	"cursor-agent", "pi", "hermes", "openclaw", "grok",
}

var agentRegistry map[string]agentDescriptor

var (
	agentToolByCommandName   = map[string]string{}
	agentToolByProvider      = map[string]string{}
	agentPushTitleAliasIndex = map[string]map[string]bool{}
)

func init() {
	agentRegistry = map[string]agentDescriptor{
		"muse": {
			identity: agentIdentitySpec{
				commandNames:       []string{"muse", "muse.cmd", "muse-code-acp", "muse-code-acp.cmd"},
				commandNamePattern: museBinaryNamePattern,
				titles:             []string{"muse", "muse code"},
				titlePrefixes:      []string{"muse code "},
				acpProviderIDs:     []string{"builtin:muse-code"},
			},
			launch: agentLaunchSpec{
				executable:            "muse",
				executableSearchOrder: []string{"muse"},
				permissionFlags:       "--yolo",
				resumeArgument:        "resume",
				continueArgs:          "resume --last",
			},
			sessions: &agentSessionSpec{
				sessionIDPattern:  agentIdentityUUIDPattern,
				resumeArgPatterns: []*regexp.Regexp{museResumeArgumentPattern},
				fileBacked:        true,
				readCandidates:    func(_ string) []agentSessionCandidate { return readMuseSessionCandidates() },
				recentSessionsProvider: func() func(string) []recentAgentSession {
					return storedSessionsByDirectory(normalizedMetadataPath, museRecentSessions)
				},
				probeOpenFiles:         true,
				sessionIDFromOpenPath:  func(_, path string) string { return museSessionIDFromPath(path) },
				directOpenPathIdentity: museDirectOpenPathIdentity,
			},
		},
		"claude": {
			identity: agentIdentitySpec{
				commandNames:          []string{"claude", "claude-code"},
				processArgSubstrings:  []string{"@anthropic-ai/claude-code", "/claude-code/"},
				titles:                []string{"claude", "claude code"},
				titlePrefixes:         []string{"claude code "},
				extraPushTitleAliases: []string{"claude agent"},
				acpProviderIDs:        []string{"builtin:claude-agent-acp"},
			},
			launch: agentLaunchSpec{
				executable:          "claude",
				permissionFlags:     "--dangerously-skip-permissions",
				resumeArgument:      "--resume",
				wrappedLaunch:       true,
				prepareLaunch:       claudePrepareLaunch,
				assignSessionIDFlag: "--session-id",
				sessionIDBlockers:   []string{"--resume", "-r", "--continue", "-c", "--session-id", "--fork-session"},
			},
			hooks: &agentHookSpec{
				hookIdentity: func(hook agentHookPayload, _ *agentIdentity) bool {
					return hook.Event == "SessionStart" && hook.AgentID == ""
				},
			},
			sessions: &agentSessionSpec{
				sessionIDPattern:       agentIdentityUUIDPattern,
				resumeArgPatterns:      []*regexp.Regexp{resumeFlagArgumentPattern},
				fileBacked:             true,
				existsInStore:          claudeSessionExistsInStore,
				readCandidates:         readClaudeSessionCandidates,
				readExactCandidates:    readClaudeSessionRegistry,
				recentSessionsProvider: claudeRecentSessionsProvider,
				filterForCwd:           claudeFilterCandidatesForCwd,
				probeOpenFiles:         true,
				directOpenPathIdentity: func(path string) (string, bool) { return claudeSessionIDFromProjectFile(path), false },
				foreignOwners:          claudeForeignOwners,
				followSessionChanges:   true,
				readRegistryForPID: func(home string, pid int) agentSessionCandidate {
					return readClaudeSessionRegistryEntry(filepath.Join(home, ".claude", "sessions", strconv.Itoa(pid)+".json"))
				},
			},
			titles: &agentTitleSpec{
				newReader: func() agentSessionTitleReader { return &claudeSessionTitleScan{} },
			},
		},
		"copilot": {
			identity: agentIdentitySpec{
				commandNames:   []string{"copilot", "github-copilot"},
				titles:         []string{"copilot", "copilot cli", "github copilot"},
				titlePrefixes:  []string{"copilot cli "},
				acpProviderIDs: []string{"builtin:copilot-cli"},
			},
			launch: agentLaunchSpec{
				executable:            "copilot",
				executableSearchOrder: []string{"copilot", "github-copilot"},
				permissionFlags:       "--yolo",
				resumeArgument:        "--resume",
				wrappedLaunch:         true,
				prepareLaunch:         copilotPrepareLaunch,
				assignSessionIDFlag:   "--session-id",
				sessionIDBlockers:     []string{"--resume", "--continue", "--session-id"},
			},
			hooks: &agentHookSpec{
				hookIdentity: copilotHookIdentity,
			},
			sessions: &agentSessionSpec{
				sessionIDPattern:    agentIdentityUUIDPattern,
				resumeArgPatterns:   []*regexp.Regexp{resumeFlagArgumentPattern},
				fileBacked:          true,
				exactOwnershipOnly:  true,
				existsInStore:       copilotSessionExistsInStore,
				readCandidates:      readCopilotSessionCandidates,
				readExactCandidates: readCopilotSessionCandidates,
				recentSessionsProvider: func() func(string) []recentAgentSession {
					return storedSessionsByDirectory(normalizedWorkingDirectory, copilotRecentSessions)
				},
				foreignOwners: copilotForeignOwners,
			},
			titles: &agentTitleSpec{
				newReader: func() agentSessionTitleReader { return &copilotWorkspaceTitle{} },
			},
			wheelProfile: copilotWheelProfile,
		},
		"codex": {
			identity: agentIdentitySpec{
				commandNames:         []string{"codex", "codex-cli"},
				processArgSubstrings: []string{"@openai/codex", "/codex/bin/codex", "/codex.js"},
				titles:               []string{"codex"},
				titlePrefixes:        []string{"codex "},
				acpProviderIDs:       []string{"builtin:codex-acp"},
			},
			launch: agentLaunchSpec{
				executable:      "codex",
				permissionFlags: "--yolo",
				resumeArgument:  "resume",
				wrappedLaunch:   true,
				prepareLaunch:   codexPrepareLaunch,
			},
			hooks: &agentHookSpec{
				hookIdentity:       codexHookIdentity,
				hookNotifyArgument: true,
			},
			sessions: &agentSessionSpec{
				sessionIDPattern:  agentIdentityUUIDPattern,
				resumeArgPatterns: []*regexp.Regexp{resumeSubcommandArgumentPattern},
				fileBacked:        true,
				readCandidates:    readCodexSessionCandidates,
				recentSessionsProvider: func() func(string) []recentAgentSession {
					return storedSessionsByDirectory(normalizedMetadataPath, codexRecentSessions)
				},
				probeOpenFiles:         true,
				sessionIDFromOpenPath:  func(_, path string) string { return codexSessionIDFromRolloutFile(path) },
				directOpenPathIdentity: func(path string) (string, bool) { return codexSessionIDFromRolloutFile(path), false },
			},
			titles: &agentTitleSpec{
				newReader: func() agentSessionTitleReader { return &codexSessionTitleScan{} },
			},
			lifecycle: &agentLifecycleSpec{
				gracefulShutdown:  codexGracefulShutdown,
				wrapRestoreResume: codexResumeGateCommand,
				postRestoreWatch:  (*muxServer).watchRestoredCodexResume,
			},
		},
		"opencode": {
			identity: agentIdentitySpec{
				commandNames:            []string{"opencode2", "opencode", "open-code"},
				titles:                  []string{"opencode", "open code"},
				titlePrefixes:           []string{"opencode "},
				acpProviderIDs:          []string{"builtin:opencode"},
				preserveExecutableAlias: true,
			},
			launch: agentLaunchSpec{
				executable:            "opencode",
				executableSearchOrder: []string{"opencode2", "opencode", "open-code"},
				permissionFlags:       "--auto",
				yoloEnvKey:            "OPENCODE_PERMISSION",
				yoloEnvValue:          `{"*":"allow"}`,
				resumeArgument:        "--session",
				continueArgs:          "--continue",
				wrappedLaunch:         true,
				prepareLaunch:         openCodePrepareLaunch,
			},
			sessions: &agentSessionSpec{
				sessionIDPattern:  agentIdentityOpenCodePattern,
				resumeArgPatterns: []*regexp.Regexp{sessionFlagArgumentPattern},
				fileBacked:        true,
				readCandidates:    readOpenCodeSessionCandidates,
				recentSessionsProvider: func() func(string) []recentAgentSession {
					return storedSessionsByDirectory(normalizedMetadataPath, openCodeRecentSessions)
				},
				sessionIDFromOpenPath: openCodeSessionIDFromOpenPath,
			},
		},
		"antigravity": {
			identity: agentIdentitySpec{
				commandNames:   []string{"agy", "antigravity", "antigravity-cli"},
				titles:         []string{"agy", "antigravity"},
				titlePrefixes:  []string{"agy ", "antigravity "},
				acpProviderIDs: []string{"builtin:antigravity-acp"},
			},
			launch: agentLaunchSpec{
				executable:      "agy",
				permissionFlags: "--dangerously-skip-permissions",
				resumeArgument:  "--conversation",
				continueArgs:    "--continue",
			},
			sessions: &agentSessionSpec{
				sessionIDPattern:    agentIdentityUUIDPattern,
				resumeArgPatterns:   []*regexp.Regexp{conversationFlagArgumentPattern},
				fileBacked:          true,
				readCandidates:      readAntigravitySessionCandidates,
				readExactCandidates: readAntigravityConversationCandidates,
				recentSessionsProvider: func() func(string) []recentAgentSession {
					return storedSessionsByDirectory(normalizedAgentWorkspacePath, antigravityRecentSessions)
				},
				probeOpenFiles:        true,
				sessionIDFromOpenPath: antigravitySessionIDFromOpenPath,
			},
			titles: &agentTitleSpec{
				newReader:              func() agentSessionTitleReader { return &antigravityConversationTitle{} },
				titleInTerminalWindows: true,
			},
			wheelProfile: antigravityWheelProfile,
		},
		"cursor-agent": {
			identity: agentIdentitySpec{
				commandNames:          []string{"cursor-agent"},
				processArgSubstrings:  []string{"cursor-agent/versions/", `cursor-agent\versions\`},
				titles:                []string{"cursor agent", "cursor-agent", "cursor cli"},
				titlePrefixes:         []string{"cursor agent "},
				extraPushTitleAliases: []string{"cursor"},
				acpProviderIDs:        []string{cursorAgentAcpProviderID},
			},
			launch: agentLaunchSpec{
				executable:          "cursor-agent",
				permissionFlags:     "--force",
				resumeArgument:      "--resume",
				continueArgs:        "--continue",
				wrappedLaunch:       true,
				prepareLaunch:       cursorPrepareLaunch,
				assignSessionIDFlag: "--new-session-id",
				sessionIDBlockers:   []string{"--resume", "--continue", "--new-session-id"},
			},
			hooks: &agentHookSpec{
				hookIdentity: cursorHookIdentity,
			},
			sessions: &agentSessionSpec{
				sessionIDPattern:  agentIdentityUUIDPattern,
				resumeArgPatterns: []*regexp.Regexp{resumeFlagArgumentPattern},
				fileBacked:        true,
				existsInStore: func(home, id string) bool {
					return childRegularFileExists(filepath.Join(home, ".cursor", "chats"), filepath.Join(id, "meta.json"))
				},
				readCandidates: readCursorSessionCandidates,
				recentSessionsProvider: func() func(string) []recentAgentSession {
					return storedSessionsByDirectory(normalizedAgentWorkspacePath, cursorRecentSessions)
				},
				sessionIDFromOpenPath: cursorSessionIDFromOpenPath,
				periodicFallback:      cursorPeriodicSessionFallback,
			},
			acpPreflight: cursorAgentAcpPreflight,
		},
		"pi": {
			// Pi launches through `monkeymux pi-agent` and labels both terminal and
			// native windows from its session JSONL.
			identity: agentIdentitySpec{
				commandNames: []string{"pi", "pi-agent"},
				processArgSubstrings: []string{
					"@earendil-works/pi-coding-agent",
					`@earendil-works\pi-coding-agent`,
					"@mariozechner/pi-coding-agent",
					`@mariozechner\pi-coding-agent`,
				},
				titles:         []string{"pi", "π"},
				titlePrefixes:  []string{"pi - ", "π - "},
				acpProviderIDs: []string{"builtin:pi-acp"},
			},
			launch: agentLaunchSpec{
				rewriteLaunchCommand: piRewriteLaunchCommand,
				customLaunchCommand: func(state restoreWindowState, _ bool) string {
					return piLaunchCommand(state.AgentSessionDir)
				},
				customResumeCommand: func(state restoreWindowState, sessionID string, _ bool) string {
					return piResumeCommand(sessionID, state.AgentSessionDir, state.AgentSessionPath)
				},
			},
			hooks: &agentHookSpec{
				osc1337Prefix:  monkeyMuxPiIdentityOSCPrefix,
				osc1337Handler: (*muxWindow).applyPiIdentityPayloadLocked,
			},
			sessions: &agentSessionSpec{
				sessionIDPattern:    safePiSessionIDPattern,
				resumeArgPatterns:   []*regexp.Regexp{sessionFlagArgumentPattern, sessionIDFlagArgumentPattern},
				needsWindowActivity: true,
				customRestoreDiscovery: func(restore *serverRestore, processes map[int]processInfo, panePids map[int]struct{}, cache *restoreOverrideCache) {
					applyPiRestoreSessions(restore, discoverPiSessionsWithCache(restore, processes, panePids, cache))
				},
			},
			titles: &agentTitleSpec{
				newReader:              func() agentSessionTitleReader { return &piSessionTitleReader{} },
				titleInTerminalWindows: true,
			},
		},
		"hermes": {
			identity: agentIdentitySpec{
				commandNames:   []string{"hermes", "hermes-agent"},
				titles:         []string{"hermes", "hermes agent"},
				titlePrefixes:  []string{"hermes ", "hermes agent "},
				acpProviderIDs: []string{"builtin:hermes-acp"},
			},
			launch: agentLaunchSpec{
				relaunchContinueArg: "--continue",
				argvResumes:         hermesCommandLineResumes,
			},
			sessions: &agentSessionSpec{
				resumeArgPatterns: []*regexp.Regexp{resumeFlagArgumentPattern, shortResumeFlagArgumentPattern},
			},
			wheelProfile: hermesWheelAccelerationProfile,
		},
		"openclaw": {
			identity: agentIdentitySpec{
				commandNames:   []string{"openclaw"},
				titles:         []string{"openclaw", "openclaw tui"},
				titlePrefixes:  []string{"openclaw ", "openclaw tui "},
				acpProviderIDs: []string{"builtin:openclaw-acp"},
			},
			sessions: &agentSessionSpec{
				resumeArgPatterns: []*regexp.Regexp{sessionFlagArgumentPattern},
			},
		},
		"grok": {
			identity: agentIdentitySpec{
				commandNames:       []string{"grok"},
				commandNamePattern: grokUnifiedBinaryNamePattern,
				processArgSubstrings: []string{
					"/.grok/downloads/agent-host-",
					`\.grok\downloads\agent-host-`,
					"/.grok/bin/agent-host",
					`\.grok\bin\agent-host`,
					"/.grok/bin/cursor-agent",
					`\.grok\bin\cursor-agent`,
					"/.grok/bin/agent",
					`\.grok\bin\agent`,
					"/.grok/bin/grok",
					`\.grok\bin\grok`,
				},
				titles:         []string{"grok", "grok build"},
				titlePrefixes:  []string{"grok ", "grok build "},
				acpProviderIDs: []string{"builtin:grok-build"},
			},
			sessions: &agentSessionSpec{
				resumeArgPatterns: []*regexp.Regexp{
					resumeFlagArgumentPattern,
					loadFlagArgumentPattern,
					shortResumeFlagArgumentPattern,
				},
			},
		},
	}

	for _, tool := range agentTools {
		descriptor := agentRegistry[tool]
		if descriptor.launch.executable != "" && len(descriptor.launch.executableSearchOrder) == 0 {
			descriptor.launch.executableSearchOrder = slices.Clone(descriptor.identity.commandNames)
			agentRegistry[tool] = descriptor
		}
		aliases := map[string]bool{
			tool:                               true,
			strings.ReplaceAll(tool, "-", " "): true,
		}
		for _, name := range descriptor.identity.commandNames {
			agentToolByCommandName[name] = tool
			aliases[name] = true
		}
		for _, title := range descriptor.identity.titles {
			aliases[title] = true
		}
		for _, extra := range descriptor.identity.extraPushTitleAliases {
			aliases[extra] = true
		}
		agentPushTitleAliasIndex[tool] = aliases
		for _, providerID := range descriptor.identity.acpProviderIDs {
			normalized := strings.TrimPrefix(strings.TrimSpace(providerID), "builtin:")
			agentToolByProvider[normalized] = tool
		}
	}
}

func firstProcessCommandToken(value string) string {
	for _, line := range strings.Split(value, "\n") {
		command := strings.TrimSpace(line)
		if command == "" {
			continue
		}
		if quote := command[0]; quote == '"' || quote == '\'' {
			if end := strings.IndexByte(command[1:], quote); end >= 0 {
				return command[1 : end+1]
			}
			return strings.Trim(command, `"'`)
		}
		return strings.Trim(strings.Fields(command)[0], `"'`)
	}
	return ""
}

func trimGrokExecutableSuffix(name string) string {
	for _, suffix := range []string{".exe", ".cmd", ".bat"} {
		if strings.HasSuffix(name, suffix) {
			return strings.TrimSuffix(name, suffix)
		}
	}
	return name
}

// isGrokUnifiedBinaryPath reports whether a single executable path token points
// to a Grok Build 2.0 binary or compatibility alias under ~/.grok/bin or
// ~/.grok/downloads.
func isGrokUnifiedBinaryPath(value string) bool {
	trimmed := strings.Trim(strings.TrimSpace(value), `"'`)
	if trimmed == "" || strings.ContainsAny(trimmed, "\r\n") {
		return false
	}
	normalized := strings.ToLower(strings.ReplaceAll(trimmed, `\`, "/"))
	var base string
	switch {
	case strings.Contains(normalized, "/.grok/downloads/"):
		base = normalized[strings.LastIndex(normalized, "/.grok/downloads/")+len("/.grok/downloads/"):]
		if strings.Contains(base, "/") {
			return false
		}
		return grokUnifiedBinaryNamePattern.MatchString(trimGrokExecutableSuffix(base))
	case strings.HasPrefix(normalized, ".grok/downloads/"):
		base = strings.TrimPrefix(normalized, ".grok/downloads/")
		if strings.Contains(base, "/") {
			return false
		}
		return grokUnifiedBinaryNamePattern.MatchString(trimGrokExecutableSuffix(base))
	case strings.Contains(normalized, "/.grok/bin/"):
		base = normalized[strings.LastIndex(normalized, "/.grok/bin/")+len("/.grok/bin/"):]
	case strings.HasPrefix(normalized, ".grok/bin/"):
		base = strings.TrimPrefix(normalized, ".grok/bin/")
	default:
		return false
	}
	if strings.Contains(base, "/") {
		return false
	}
	base = trimGrokExecutableSuffix(base)
	return base == "grok" ||
		base == "agent" ||
		base == "cursor-agent" ||
		grokUnifiedBinaryNamePattern.MatchString(base)
}

func agentToolFromExecutablePath(path string) string {
	if isGrokUnifiedBinaryPath(path) {
		return "grok"
	}
	return agentToolFromCommandName(filepath.Base(path))
}

func agentToolFromCommandName(command string) string {
	if tool := agentLaunchToolFromCommand(command); tool != "" {
		return tool
	}
	if isGrokUnifiedBinaryPath(firstProcessCommandToken(command)) {
		return "grok"
	}
	normalized := strings.ToLower(cleanProcessCommandName(command))
	if tool, ok := agentToolByCommandName[normalized]; ok {
		return tool
	}
	for _, tool := range agentTools {
		if pattern := agentRegistry[tool].identity.commandNamePattern; pattern != nil && pattern.MatchString(normalized) {
			return tool
		}
	}
	return ""
}

func agentToolFromProcessArgsSubstring(loweredArgs string) string {
	for _, tool := range agentTools {
		for _, substring := range agentRegistry[tool].identity.processArgSubstrings {
			if strings.Contains(loweredArgs, substring) {
				return tool
			}
		}
	}
	return ""
}

func agentToolFromTerminalTitle(title string) string {
	normalized := strings.ToLower(strings.Join(strings.Fields(title), " "))
	normalized = strings.Trim(normalized, "·-: ")
	for _, tool := range agentTools {
		identity := agentRegistry[tool].identity
		if slices.Contains(identity.titles, normalized) {
			return tool
		}
		for _, prefix := range identity.titlePrefixes {
			if strings.HasPrefix(normalized, prefix) {
				return tool
			}
		}
	}
	return ""
}

// nativeAgentToolForProvider maps a built-in ACP provider id to its agent when
// the window name (a display label such as "Cursor Agent") does not.
func nativeAgentToolForProvider(providerID string) string {
	return agentToolByProvider[strings.TrimPrefix(strings.TrimSpace(providerID), "builtin:")]
}

func agentDescriptorForProvider(providerID string) (agentDescriptor, bool) {
	tool := nativeAgentToolForProvider(providerID)
	if tool == "" {
		return agentDescriptor{}, false
	}
	descriptor, ok := agentRegistry[tool]
	return descriptor, ok
}

func agentPushTitleSuppressed(agent, loweredTitle string) bool {
	if agent == "" {
		return false
	}
	if aliases := agentPushTitleAliasIndex[agent]; aliases != nil {
		return aliases[loweredTitle]
	}
	return loweredTitle == agent || loweredTitle == strings.ReplaceAll(agent, "-", " ")
}

func agentSessionIDValid(tool, id string) bool {
	sessions := agentRegistry[tool].sessions
	return sessions != nil && sessions.sessionIDPattern != nil && sessions.sessionIDPattern.MatchString(id)
}

func fileBackedAgent(tool string) bool {
	sessions := agentRegistry[tool].sessions
	return sessions != nil && sessions.fileBacked
}

func agentLaunchToolSupported(tool string) bool {
	return agentRegistry[tool].launch.wrappedLaunch
}

// agentToolRelaunchable reports whether this agent has a fixed launch entry a
// restore can start it from. Agents without one (such as Hermes, OpenClaw, and
// Grok) restart from their recorded command line (commandLineRelaunchCommand)
// or the command the app launched them with (launchedCommandForRestore), and
// restore as a plain shell when there is neither.
func agentToolRelaunchable(tool string) bool {
	launch := agentRegistry[tool].launch
	return launch.executable != "" || launch.customLaunchCommand != nil
}

func agentSessionIDFromArgs(tool string, args string) string {
	sessions := agentRegistry[tool].sessions
	if sessions == nil {
		return ""
	}
	for _, pattern := range sessions.resumeArgPatterns {
		for _, match := range pattern.FindAllStringSubmatch(args, -1) {
			for _, group := range match[1:] {
				if value := strings.TrimSpace(group); value != "" && !strings.HasPrefix(value, "-") {
					return value
				}
			}
		}
	}
	return ""
}
