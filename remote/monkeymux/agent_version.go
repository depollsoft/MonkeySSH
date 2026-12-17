package main

import (
	"context"
	"encoding/json"
	"os"
	"os/exec"
	"path/filepath"
	"regexp"
	"strings"
	"sync"
	"time"
)

const (
	agentVersionModTimeGrace       = 5 * time.Second
	agentBinaryVersionCacheLimit   = 64
	agentVersionMaxOutputReadBytes = 16 * 1024
)

var (
	agentVersionProbeTimeout   = 3 * time.Second
	agentVersionProbeWaitDelay = 250 * time.Millisecond
)

var (
	agentVersionAnsiPattern = regexp.MustCompile(`\x1b\[[0-?]*[ -/]*[@-~]`)
	agentVersionSemverRegex = regexp.MustCompile(`(?:^|[^A-Za-z0-9.])[vV]?(\d+(?:\.\d+){1,3}(?:-[0-9A-Za-z-]+(?:\.[0-9A-Za-z-]+)*)?(?:\+[0-9A-Za-z-]+(?:\.[0-9A-Za-z-]+)*)?)`)

	claudeVersionPathRegex      = regexp.MustCompile(`(?i)/(?:\.local/share/)?(?:claude|claude-code)/versions/(?:bundles/)?([^/@]+)(?:@[^/]*)?(?:/|$)`)
	piVersionPathRegex          = regexp.MustCompile(`(?i)/\.pi/agent/install/releases/([^/]+)(?:/|$)`)
	cursorVersionPathRegex      = regexp.MustCompile(`(?i)/cursor-agent/versions/([^/]+)(?:/|$)`)
	museVersionPathRegex        = regexp.MustCompile(`(?i)(?:muse-bin-|/muse-code/versions/)([^/]+?)(?:\.exe)?(?:/|$)`)
	grokVersionPathRegex        = regexp.MustCompile(`(?i)/\.grok/(?:versions|releases)/([^/]+)(?:/|$)`)
	antigravityVersionPathRegex = regexp.MustCompile(`(?i)/\.antigravity/(?:versions|releases)/([^/]+)(?:/|$)`)
	opencodeVersionPathRegex    = regexp.MustCompile(`(?i)/\.opencode/(?:versions|releases)/([^/]+)(?:/|$)`)
	codexVersionPathRegex       = regexp.MustCompile(`(?i)/\.codex/(?:versions|releases)/([^/]+)(?:/|$)`)
	copilotVersionPathRegex     = regexp.MustCompile(`(?i)/\.copilot/(?:versions|releases)/([^/]+)(?:/|$)`)
	homebrewCellarPathRegex     = regexp.MustCompile(`(?i)/cellar/([^/]+)/([^/]+)(?:/|$)`)
)

// detectRunningAgentVersionForMetadata resolves the version of the agent
// process running in a terminal window. Tests override it.
var detectRunningAgentVersionForMetadata = detectRunningAgentVersion

// processImageIdentityForMetadata identifies the executable (and script path
// for generic runtimes) running in pgrp so periodic metadata rechecks detect
// exec-in-place upgrades that keep the same PID and start timestamp. Tests
// override it.
var processImageIdentityForMetadata = processImageIdentity

func processImageIdentity(pgrp int) string {
	if pgrp <= 0 {
		return ""
	}
	exeID := processExecutableIdentity(pgrp)
	exePath := processExecutablePath(pgrp)
	if exeID == "" && exePath == "" {
		return ""
	}
	if isGenericRuntimeCommandName(cleanProcessCommandName(exePath)) {
		argv := processCommandLine(pgrp)
		limit := min(len(argv), 4)
		for i := 1; i < limit; i++ {
			if looksLikeScriptOrExecutablePath(argv[i]) {
				return exeID + "\x00" + argv[i]
			}
		}
	}
	return exeID
}

// pathOrSymlinkModifiedAfter reports whether any symlink component along path
// (including intermediate directory symlinks and multi-hop symlink targets) was
// modified after deadline.
func pathOrSymlinkModifiedAfter(path string, deadline time.Time) bool {
	if path == "" || deadline.IsZero() {
		return false
	}
	cur := filepath.Clean(path)
	for hops := 0; hops < 16; hops++ {
		if ancestorSymlinkModifiedAfter(cur, deadline) {
			return true
		}
		info, err := os.Lstat(cur)
		if err != nil {
			return false
		}
		if info.Mode()&os.ModeSymlink == 0 {
			return false
		}
		if info.ModTime().After(deadline) {
			return true
		}
		target, err := os.Readlink(cur)
		if err != nil {
			return false
		}
		if !filepath.IsAbs(target) {
			target = filepath.Join(filepath.Dir(cur), target)
		}
		cur = filepath.Clean(target)
	}
	return false
}

func ancestorSymlinkModifiedAfter(path string, deadline time.Time) bool {
	dir := filepath.Dir(path)
	for dir != "" && dir != "." && dir != string(filepath.Separator) {
		info, err := os.Lstat(dir)
		if err == nil && info.Mode()&os.ModeSymlink != 0 && info.ModTime().After(deadline) {
			return true
		}
		parent := filepath.Dir(dir)
		if parent == dir {
			break
		}
		dir = parent
	}
	return false
}

// agentToolResumable reports whether MonkeyMux knows how to resume a saved
// session for tool when restarting a terminal window.
func agentToolResumable(tool string) bool {
	spec, ok := agentRegistry[tool]
	if !ok {
		return false
	}
	return strings.TrimSpace(spec.launch.resumeArgument) != "" ||
		spec.launch.customResumeCommand != nil
}

// parseAgentVersionString extracts a normalized semantic-style version from
// CLI output or a path version segment.
func parseAgentVersionString(output string) string {
	cleaned := agentVersionAnsiPattern.ReplaceAllString(output, "")
	match := agentVersionSemverRegex.FindStringSubmatch(cleaned)
	if len(match) < 2 {
		return ""
	}
	return match[1]
}

func homebrewFormulaMatchesTool(formula string, tool string) bool {
	normalized := strings.ToLower(strings.TrimSpace(formula))
	if normalized == "" || tool == "" {
		return false
	}
	if agentToolFromCommandName(normalized) == tool {
		return true
	}
	switch tool {
	case "claude":
		return normalized == "claude-code" || normalized == "claude"
	case "opencode":
		return normalized == "opencode" || normalized == "opencode-v2"
	case "hermes":
		return normalized == "hermes-agent" || normalized == "hermes"
	case "muse":
		return normalized == "muse-code" || normalized == "muse"
	default:
		return normalized == tool
	}
}

// extractAgentVersionFromPath extracts an agent's release version when its
// executable or script path explicitly encodes it (versioned install layouts
// or Homebrew Cellar directories). Never extracts runtime versions such as
// Node/nvm or Python/pyenv.
func extractAgentVersionFromPath(tool string, rawPath string) string {
	if tool == "" || strings.TrimSpace(rawPath) == "" {
		return ""
	}
	normalized := strings.ReplaceAll(strings.TrimSpace(rawPath), "\\", "/")
	var pattern *regexp.Regexp
	switch tool {
	case "claude":
		pattern = claudeVersionPathRegex
	case "pi":
		pattern = piVersionPathRegex
	case "cursor-agent":
		pattern = cursorVersionPathRegex
	case "muse":
		pattern = museVersionPathRegex
	case "grok":
		pattern = grokVersionPathRegex
	case "antigravity":
		pattern = antigravityVersionPathRegex
	case "opencode":
		pattern = opencodeVersionPathRegex
	case "codex":
		pattern = codexVersionPathRegex
	case "copilot":
		pattern = copilotVersionPathRegex
	}
	if pattern != nil {
		if match := pattern.FindStringSubmatch(normalized); len(match) >= 2 {
			if version := parseAgentVersionString(match[1]); version != "" {
				return version
			}
		}
	}
	if match := homebrewCellarPathRegex.FindStringSubmatch(normalized); len(match) >= 3 {
		if homebrewFormulaMatchesTool(match[1], tool) {
			// Homebrew Cellar versions may append a bottle revision like _1.
			segment := match[2]
			if cut, _, found := strings.Cut(segment, "_"); found {
				segment = cut
			}
			if version := parseAgentVersionString(segment); version != "" {
				return version
			}
		}
	}
	return ""
}

func agentNpmPackageName(tool string) string {
	switch tool {
	case "claude":
		return "@anthropic-ai/claude-code"
	case "copilot":
		return "@github/copilot"
	case "codex":
		return "@openai/codex"
	case "opencode":
		return "@opencode/cli"
	case "pi":
		return "@earendil-works/pi-coding-agent"
	case "openclaw":
		return "openclaw"
	default:
		return ""
	}
}

func readNpmPackageVersionForPath(
	scriptPath string,
	packageName string,
	pidStarted time.Time,
) (version string, modifiedAfterStart bool) {
	if scriptPath == "" || packageName == "" {
		return "", false
	}
	if !pidStarted.IsZero() && pathOrSymlinkModifiedAfter(scriptPath, pidStarted.Add(agentVersionModTimeGrace)) {
		return "", true
	}
	resolved, err := filepath.EvalSymlinks(scriptPath)
	if err != nil {
		resolved = scriptPath
	}
	dir := resolved
	if info, statErr := os.Stat(resolved); statErr == nil && !info.IsDir() {
		dir = filepath.Dir(resolved)
	}
	packageParts := strings.Split(packageName, "/")
	for depth := 0; depth < 12; depth++ {
		candidates := []string{
			filepath.Join(dir, "package.json"),
			filepath.Join(append([]string{dir, "node_modules"}, append(packageParts, "package.json")...)...),
		}
		for _, pkgPath := range candidates {
			info, statErr := os.Stat(pkgPath)
			if statErr != nil || info.IsDir() {
				continue
			}
			data, readErr := os.ReadFile(pkgPath)
			if readErr != nil {
				continue
			}
			var pkg struct {
				Name    string `json:"name"`
				Version string `json:"version"`
			}
			if json.Unmarshal(data, &pkg) != nil || pkg.Name != packageName || pkg.Version == "" {
				continue
			}
			if !pidStarted.IsZero() && info.ModTime().After(pidStarted.Add(agentVersionModTimeGrace)) {
				return "", true
			}
			return parseAgentVersionString(pkg.Version), false
		}
		parent := filepath.Dir(dir)
		if parent == dir {
			break
		}
		dir = parent
	}
	return "", false
}

type agentBinaryVersionCacheKey struct {
	tool        string
	resolved    string
	modTimeNano int64
	size        int64
}

var agentBinaryVersionCache = struct {
	mu      sync.Mutex
	entries map[agentBinaryVersionCacheKey]string
	order   []agentBinaryVersionCacheKey
}{}

func lookupAgentBinaryVersionCache(key agentBinaryVersionCacheKey) (string, bool) {
	agentBinaryVersionCache.mu.Lock()
	defer agentBinaryVersionCache.mu.Unlock()
	if agentBinaryVersionCache.entries == nil {
		return "", false
	}
	version, ok := agentBinaryVersionCache.entries[key]
	return version, ok
}

func storeAgentBinaryVersionCache(key agentBinaryVersionCacheKey, version string) {
	agentBinaryVersionCache.mu.Lock()
	defer agentBinaryVersionCache.mu.Unlock()
	if agentBinaryVersionCache.entries == nil {
		agentBinaryVersionCache.entries = map[agentBinaryVersionCacheKey]string{}
	}
	if _, exists := agentBinaryVersionCache.entries[key]; !exists {
		if len(agentBinaryVersionCache.order) >= agentBinaryVersionCacheLimit {
			oldest := agentBinaryVersionCache.order[0]
			agentBinaryVersionCache.order = agentBinaryVersionCache.order[1:]
			delete(agentBinaryVersionCache.entries, oldest)
		}
		agentBinaryVersionCache.order = append(agentBinaryVersionCache.order, key)
	}
	agentBinaryVersionCache.entries[key] = version
}

var (
	processExecutablePathForVersion            = processExecutablePath
	processExecutableIdentityForVersion        = processExecutableIdentity
	processExecutableMatchesDiskPathForVersion = processExecutableMatchesDiskPath
	processExecutableDirectProbePathForVersion = processExecutableDirectProbePath
	processCommandLineForVersion               = processCommandLine
	processGroupMembersForVersion              = processGroupMembers
)

func runAgentVersionProbeCommand(tool string, execPath string, argv0 string) (string, bool) {
	ctx, cancel := context.WithTimeout(context.Background(), agentVersionProbeTimeout)
	defer cancel()
	cmd := exec.CommandContext(ctx, execPath, "--version")
	if argv0 != "" {
		cmd.Args[0] = argv0
	}
	setCommandProcessGroup(cmd)
	cmd.Cancel = func() error {
		killCommandProcessGroup(cmd)
		return nil
	}
	cmd.WaitDelay = agentVersionProbeWaitDelay
	env := withProgramResumeToken(os.Environ(), "")
	env = withoutAgentLaunchEnvironment(env, "MONKEYMUX_AGENT_PID")
	if tool == "muse" {
		env = withAgentLaunchEnvironment(env, "MUSE_NO_AUTO_UPDATE", "1")
	}
	cmd.Env = env
	// Drain both streams through boundedCommandOutput so a noisy or broken
	// launcher cannot consume unbounded memory before truncation.
	output := newBoundedCommandOutput(agentVersionMaxOutputReadBytes, nil, true)
	cmd.Stdout = output
	cmd.Stderr = output
	err := cmd.Run()
	captured := output.String()
	if ctx.Err() != nil || (err != nil && len(captured) == 0) {
		return "", false
	}
	return parseAgentVersionString(captured), true
}

func probeRunningExecutableAgentVersion(tool string, pid int, argv0 string) string {
	probePath := processExecutableDirectProbePathForVersion(pid)
	if tool == "" || probePath == "" {
		return ""
	}
	info, err := os.Stat(probePath)
	if err != nil || info.IsDir() {
		return ""
	}
	identity := processExecutableIdentityForVersion(pid)
	if identity == "" {
		identity = probePath
	}
	cacheKey := agentBinaryVersionCacheKey{
		tool:        tool,
		resolved:    "proc:" + identity,
		modTimeNano: info.ModTime().UnixNano(),
		size:        info.Size(),
	}
	if cached, ok := lookupAgentBinaryVersionCache(cacheKey); ok {
		return cached
	}
	version, cacheable := runAgentVersionProbeCommand(tool, probePath, argv0)
	if cacheable {
		storeAgentBinaryVersionCache(cacheKey, version)
	}
	return version
}

func probeBinaryAgentVersion(tool string, executable string, pidStarted time.Time) string {
	return probeBinaryAgentVersionForProcess(tool, executable, pidStarted, 0, false, nil)
}

func probeBinaryAgentVersionForProcess(
	tool string,
	executable string,
	pidStarted time.Time,
	procPID int,
	allowDirectImageProbe bool,
	tried map[string]struct{},
) string {
	executable = strings.TrimSpace(executable)
	if tool == "" || executable == "" {
		return ""
	}
	if tried != nil {
		cmdKey := "cmd:" + executable
		if _, seen := tried[cmdKey]; seen {
			return ""
		}
		tried[cmdKey] = struct{}{}
	}
	// Paths that directly encode the version (for example from /proc/<pid>/exe
	// or kern.procargs2) belong to the running process and need no disk check.
	if version := extractAgentVersionFromPath(tool, executable); version != "" {
		return version
	}
	path := executable
	if !filepath.IsAbs(path) && !strings.ContainsRune(filepath.ToSlash(path), '/') {
		lookedUp, err := exec.LookPath(path)
		if err != nil {
			if procPID > 0 && allowDirectImageProbe {
				if matched, checked := processExecutableMatchesDiskPathForVersion(procPID, path); checked && !matched {
					return probeRunningExecutableAgentVersion(tool, procPID, executable)
				}
			}
			return ""
		}
		path = lookedUp
	}
	resolved, err := filepath.EvalSymlinks(path)
	if err != nil {
		resolved = path
	}
	if tried != nil {
		pathKey := "path:" + resolved
		if _, seen := tried[pathKey]; seen {
			return ""
		}
		tried[pathKey] = struct{}{}
	}
	// When the kernel exposes the running binary inode (Linux /proc/<pid>/exe),
	// refuse to inspect a replaced or unlinked disk binary even if its archive
	// mtime predates launch; probe the running image directly when safe.
	if procPID > 0 {
		if matched, checked := processExecutableMatchesDiskPathForVersion(procPID, resolved); checked && !matched {
			if allowDirectImageProbe {
				return probeRunningExecutableAgentVersion(tool, procPID, executable)
			}
			return ""
		}
	}
	if !pidStarted.IsZero() && pathOrSymlinkModifiedAfter(path, pidStarted.Add(agentVersionModTimeGrace)) {
		return ""
	}
	info, err := os.Stat(resolved)
	if err != nil || info.IsDir() {
		return ""
	}
	// Do not stamp a binary upgraded after this process started onto the older
	// running process, including when PATH/symlink resolution follows an
	// updated launcher into a newer versioned install directory.
	if !pidStarted.IsZero() && info.ModTime().After(pidStarted.Add(agentVersionModTimeGrace)) {
		return ""
	}
	if version := extractAgentVersionFromPath(tool, resolved); version != "" {
		return version
	}
	if pkgName := agentNpmPackageName(tool); pkgName != "" {
		if version, modifiedAfterStart := readNpmPackageVersionForPath(resolved, pkgName, pidStarted); modifiedAfterStart {
			return ""
		} else if version != "" {
			return version
		}
	}
	cacheKey := agentBinaryVersionCacheKey{
		tool:        tool,
		resolved:    resolved,
		modTimeNano: info.ModTime().UnixNano(),
		size:        info.Size(),
	}
	if cached, ok := lookupAgentBinaryVersionCache(cacheKey); ok {
		return cached
	}
	version, cacheable := runAgentVersionProbeCommand(tool, resolved, "")
	if cacheable {
		storeAgentBinaryVersionCache(cacheKey, version)
	}
	return version
}

func withoutAgentLaunchEnvironment(env []string, key string) []string {
	result := make([]string, 0, len(env))
	for _, entry := range env {
		if !envEntryMatchesKey(entry, key, false) {
			result = append(result, entry)
		}
	}
	return result
}

func looksLikeScriptOrExecutablePath(arg string) bool {
	if arg == "" || strings.HasPrefix(arg, "-") {
		return false
	}
	return filepath.IsAbs(arg) || strings.ContainsRune(filepath.ToSlash(arg), '/')
}

func detectRunningAgentVersion(
	tool string,
	pgrp int,
	pidStarted time.Time,
	fallbackCommand string,
) string {
	if tool == "" {
		return ""
	}
	pids := make([]int, 0, 4)
	seen := map[int]struct{}{}
	addPID := func(pid int) {
		if pid <= 0 {
			return
		}
		if _, ok := seen[pid]; ok {
			return
		}
		seen[pid] = struct{}{}
		pids = append(pids, pid)
	}
	addPID(pgrp)
	for _, member := range processGroupMembersForVersion(pgrp) {
		addPID(member)
	}

	var candidatePath string
	var candidatePID int
	var candidateDirectImageProbe bool
	var candidateScript string
	var fallbackPID int
	var sawGenericRuntime bool
	for _, pid := range pids {
		exe := processExecutablePathForVersion(pid)
		argv := processCommandLineForVersion(pid)
		if version := extractAgentVersionFromPath(tool, exe); version != "" {
			return version
		}
		limit := min(len(argv), 4)
		for i := 0; i < limit; i++ {
			if version := extractAgentVersionFromPath(tool, argv[i]); version != "" {
				return version
			}
		}
		exeName := cleanProcessCommandName(exe)
		if isGenericRuntimeCommandName(exeName) {
			sawGenericRuntime = true
			for i := 1; i < limit; i++ {
				if looksLikeScriptOrExecutablePath(argv[i]) && candidateScript == "" {
					candidateScript = argv[i]
				}
			}
		} else if agentToolFromCommandName(exe) == tool && candidatePath == "" {
			candidatePath = exe
			candidatePID = pid
			candidateDirectImageProbe = true
		} else if len(argv) > 0 && !isShellCommandName(exeName) && agentToolFromCommandName(argv[0]) == tool && candidatePath == "" {
			candidatePath = argv[0]
			candidatePID = pid
		} else if pid == pgrp && exeName != "" && !isShellCommandName(exeName) && fallbackPID == 0 {
			fallbackPID = pid
		}
	}

	if pkgName := agentNpmPackageName(tool); pkgName != "" && candidateScript != "" {
		if version, modifiedAfterStart := readNpmPackageVersionForPath(candidateScript, pkgName, pidStarted); modifiedAfterStart {
			return ""
		} else if version != "" {
			return version
		}
	}
	if candidatePath == "" && candidateScript != "" && agentToolFromCommandName(candidateScript) == tool {
		candidatePath = candidateScript
		candidatePID = 0
		candidateDirectImageProbe = false
	}
	if candidatePath != "" {
		return probeBinaryAgentVersionForProcess(
			tool,
			candidatePath,
			pidStarted,
			candidatePID,
			candidateDirectImageProbe,
			nil,
		)
	}
	// Fallback: resolve the agent command on PATH only when we know its
	// process start time (so probeBinaryAgentVersion's modTime guard protects
	// against misattributing a post-launch upgrade) and the foreground command
	// itself confirms the agent rather than a shell or unidentified runtime.
	if pidStarted.IsZero() {
		return ""
	}
	pathFallbackPID := 0
	if !sawGenericRuntime {
		pathFallbackPID = fallbackPID
	}
	tried := map[string]struct{}{}
	if fallback := strings.TrimSpace(fallbackCommand); fallback != "" {
		if agentToolFromCommandName(fallback) != tool {
			return ""
		}
		if version := probeBinaryAgentVersionForProcess(tool, fallback, pidStarted, pathFallbackPID, false, tried); version != "" {
			return version
		}
	}
	if spec, ok := agentRegistry[tool]; ok {
		for _, candidate := range spec.launch.executableSearchOrder {
			if version := probeBinaryAgentVersionForProcess(tool, candidate, pidStarted, pathFallbackPID, false, tried); version != "" {
				return version
			}
		}
		if spec.launch.executable != "" {
			return probeBinaryAgentVersionForProcess(tool, spec.launch.executable, pidStarted, pathFallbackPID, false, tried)
		}
	}
	return ""
}
