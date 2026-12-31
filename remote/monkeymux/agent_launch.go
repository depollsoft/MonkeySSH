package main

import (
	"crypto/rand"
	"crypto/sha256"
	"encoding/json"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"reflect"
	"runtime"
	"strconv"
	"strings"
	"syscall"
	"unicode"
)

type agentLaunchContext struct {
	tool        string
	executable  string
	hookCommand string
	args        []string
	cwd         string
	env         []string
	warnings    *[]string
	directory   string
}

func (ctx *agentLaunchContext) effectiveCwd() string {
	return effectiveAgentLaunchCwd(ctx.tool, ctx.args, ctx.cwd)
}

func (ctx *agentLaunchContext) customInstructions() customInstructionsBundle {
	bundle := resolveCustomInstructions(ctx.effectiveCwd(), ctx.env)
	if _, _, hasMcp := ctx.orchestratorMcpCommand(); hasMcp {
		bundle = bundle.withBuiltinInstruction(orchestratorWorktreeSystemPrompt)
		bundle = bundle.withTerminalLinkedArtifacts(ctx.env)
	}
	return bundle
}

func (ctx *agentLaunchContext) addWarning(message string) {
	if ctx.warnings != nil && message != "" {
		*ctx.warnings = append(*ctx.warnings, message)
	}
}

func (ctx *agentLaunchContext) runtimeDir() (string, error) {
	if ctx.directory != "" {
		return ctx.directory, nil
	}
	directory, err := runtimeDirectory()
	if err != nil {
		return "", err
	}
	directory, err = filepath.Abs(directory)
	if err != nil {
		return "", err
	}
	ctx.directory = directory
	return directory, nil
}

func (ctx *agentLaunchContext) writeJSON(relative string, value any) (string, error) {
	directory, err := ctx.runtimeDir()
	if err != nil {
		return "", err
	}
	data, err := json.Marshal(value)
	if err != nil {
		return "", err
	}
	return writeAgentLaunchFile(directory, relative, string(data)+"\n")
}

func (ctx *agentLaunchContext) writeHashedJSON(prefix string, value any) (string, error) {
	directory, err := ctx.runtimeDir()
	if err != nil {
		return "", err
	}
	data, err := json.Marshal(value)
	if err != nil {
		return "", err
	}
	content := string(data) + "\n"
	digest := sha256.Sum256([]byte(content))
	name := fmt.Sprintf("%s-%x.json", prefix, digest[:8])
	return writeAgentLaunchFile(directory, name, content)
}

func (ctx *agentLaunchContext) orchestratorMcpCommand() (string, []string, bool) {
	if ctx.executable == "" {
		return "", nil, false
	}
	args, ok := orchestratorMcpArgsFromEnv(ctx.env)
	if !ok {
		return "", nil, false
	}
	return ctx.executable, args, true
}

func resolveAgentExecutableFromOrder(searchOrder []string, fallbackName string) (string, string, error) {
	for _, name := range searchOrder {
		if path, err := exec.LookPath(name); err == nil {
			return name, path, nil
		}
	}
	return fallbackName, "", &exec.Error{Name: fallbackName, Err: exec.ErrNotFound}
}

func runAgentLaunchWrapper(args []string) {
	if len(args) == 0 {
		fmt.Fprintln(os.Stderr, "usage: monkeymux agent-launch <tool> [--executable <command>] [args...]")
		os.Exit(2)
	}
	tool, original := args[0], args[1:]
	commandName := tool
	explicitExecutable := false
	if len(original) > 0 && original[0] == "--executable" {
		if len(original) < 2 || original[1] == "" {
			fmt.Fprintln(os.Stderr, "monkeymux: --executable requires a command")
			os.Exit(2)
		}
		commandName, original = original[1], original[2:]
		explicitExecutable = true
	}
	executable := commandName
	if !filepath.IsAbs(executable) && !strings.ContainsRune(filepath.ToSlash(executable), '/') {
		var err error
		if searchOrder := agentRegistry[tool].launch.executableSearchOrder; len(searchOrder) > 0 && !explicitExecutable {
			commandName, executable, err = resolveAgentExecutableFromOrder(searchOrder, commandName)
		} else {
			executable, err = exec.LookPath(commandName)
		}
		if err != nil {
			fmt.Fprintln(os.Stderr, err)
			os.Exit(127)
		}
	}
	if runtime.GOOS == "windows" {
		launchArgs := original
		launchEnv := os.Environ()
		if self, err := os.Executable(); err == nil {
			if winArgs, winEnv, ok := prepareWindowsAgentLaunch(tool, original, launchEnv, self, ""); ok {
				launchArgs, launchEnv = winArgs, winEnv
			}
		}
		command := exec.Command(executable, launchArgs...)
		command.Stdin, command.Stdout, command.Stderr = os.Stdin, os.Stdout, os.Stderr
		command.Env = launchEnv
		if err := command.Run(); err != nil {
			if exitError, ok := err.(*exec.ExitError); ok {
				os.Exit(exitError.ExitCode())
			}
			fatal(err)
		}
		return
	}
	self, err := helperExecutable()
	if err != nil {
		fatal(err)
	}
	launch, err := prepareAgentLaunch(tool, original, os.Environ(), self)
	if err != nil {
		fatal(fmt.Errorf("prepare %s session integration: %w", tool, err))
	}
	launch.env = withAgentLaunchEnvironment(launch.env, "MONKEYMUX_AGENT_PID", strconv.Itoa(os.Getpid()))
	if tty := resolveAgentLaunchPaneTTY(); tty != "" {
		launch.env = withAgentLaunchEnvironment(launch.env, "MONKEYMUX_PANE_TTY", tty)
	}
	for _, warning := range launch.warnings {
		fmt.Fprintln(os.Stderr, warning)
	}
	if launch.assigned.ID != "" {
		fmt.Fprint(os.Stdout, encodeAgentIdentityMarker(launch.assigned))
	}
	if err := syscall.Exec(executable, append([]string{commandName}, launch.args...), launch.env); err != nil {
		fmt.Fprintln(os.Stderr, err)
		os.Exit(126)
	}
}

type preparedAgentLaunch struct {
	args     []string
	env      []string
	assigned agentIdentity
	warnings []string
}

func prepareAgentLaunch(tool string, args, env []string, executable string) (preparedAgentLaunch, error) {
	return prepareAgentLaunchInDir(tool, args, env, executable, "")
}

func prepareAgentLaunchInDir(tool string, args, env []string, executable, cwd string) (preparedAgentLaunch, error) {
	launch := preparedAgentLaunch{args: append([]string(nil), args...), env: append([]string(nil), env...)}
	spec := agentRegistry[tool].launch
	if !spec.wrappedLaunch {
		return launch, nil
	}
	hookCommand := shellQuote(executable) + " agent-identity-hook --tool " + tool
	var prefix []string
	if spec.prepareLaunch != nil {
		ctx := &agentLaunchContext{
			tool:        tool,
			executable:  executable,
			hookCommand: hookCommand,
			args:        args,
			cwd:         cwd,
			env:         launch.env,
			warnings:    &launch.warnings,
		}
		var err error
		prefix, launch.env, err = spec.prepareLaunch(ctx)
		if err != nil {
			return launch, err
		}
	}
	if flag := agentLaunchSessionIDFlag(tool, args); flag != "" {
		id, err := newAgentLaunchSessionID()
		if err != nil {
			return launch, err
		}
		prefix = append(prefix, flag, id)
		launch.assigned = agentIdentity{Tool: tool, ID: id, Source: "assigned"}
	}
	launch.args = append(prefix, args...)
	return launch, nil
}

func agentLaunchSessionIDFlag(tool string, args []string) string {
	spec := agentRegistry[tool].launch
	if spec.assignSessionIDFlag == "" {
		return ""
	}
	for _, arg := range args {
		if arg == "--" {
			break
		}
		for _, blocker := range spec.sessionIDBlockers {
			if arg == blocker || strings.HasPrefix(arg, blocker+"=") ||
				(len(blocker) == 2 && strings.HasPrefix(arg, blocker)) {
				return ""
			}
		}
	}
	return spec.assignSessionIDFlag
}

func newAgentLaunchSessionID() (string, error) {
	var value [16]byte
	if _, err := rand.Read(value[:]); err != nil {
		return "", err
	}
	value[6] = value[6]&0x0f | 0x40
	value[8] = value[8]&0x3f | 0x80
	return fmt.Sprintf("%x-%x-%x-%x-%x", value[:4], value[4:6], value[6:8], value[8:10], value[10:]), nil
}

func writeAgentLaunchFile(directory, relative, source string) (string, error) {
	path := filepath.Join(directory, relative)
	if err := os.MkdirAll(filepath.Dir(path), 0o700); err != nil {
		return "", err
	}
	if data, err := os.ReadFile(path); err == nil && string(data) == source {
		return path, os.Chmod(path, 0o600)
	}
	// Rename a complete file so simultaneous launches never read partial JSON.
	file, err := os.CreateTemp(filepath.Dir(path), ".monkeymux-identity-*")
	if err != nil {
		return "", err
	}
	defer os.Remove(file.Name())
	_, writeErr := file.WriteString(source)
	closeErr := file.Close()
	if writeErr != nil {
		return "", writeErr
	}
	if closeErr != nil {
		return "", closeErr
	}
	return path, replaceFile(file.Name(), path)
}

func envEntryMatchesKey(entry, key string, caseInsensitive bool) bool {
	entryKey, _, ok := strings.Cut(entry, "=")
	if !ok {
		return false
	}
	if caseInsensitive {
		return strings.EqualFold(entryKey, key)
	}
	return entryKey == key
}

func withAgentLaunchEnvironment(env []string, key, value string) []string {
	return withAgentLaunchEnvironmentForOS(env, key, value, runtime.GOOS)
}

func withAgentLaunchEnvironmentForOS(env []string, key, value, goos string) []string {
	caseInsensitive := goos == "windows"
	result := make([]string, 0, len(env)+1)
	for _, entry := range env {
		if !envEntryMatchesKey(entry, key, caseInsensitive) {
			result = append(result, entry)
		}
	}
	return append(result, key+"="+value)
}

// withDefaultAgentLaunchEnvironment sets key only when the caller's
// environment left it unset, so an explicit user value always wins.
func withDefaultAgentLaunchEnvironment(env []string, key, value string) []string {
	return withDefaultAgentLaunchEnvironmentForOS(env, key, value, runtime.GOOS)
}

func withDefaultAgentLaunchEnvironmentForOS(env []string, key, value, goos string) []string {
	caseInsensitive := goos == "windows"
	for _, entry := range env {
		if envEntryMatchesKey(entry, key, caseInsensitive) {
			return env
		}
	}
	return append(env, key+"="+value)
}

func resolveAgentLaunchPaneTTY() string {
	if path := os.Getenv("MONKEYMUX_PANE_TTY"); path != "" {
		return path
	}
	info, err := os.Stdin.Stat()
	if err != nil || info.Mode()&os.ModeCharDevice == 0 {
		return ""
	}
	switch runtime.GOOS {
	case "linux":
		path, err := os.Readlink("/proc/self/fd/0")
		if err == nil && strings.HasPrefix(path, "/dev/") && path != "/dev/null" {
			return path
		}
	case "darwin":
		paths, _ := filepath.Glob("/dev/ttys*")
		for _, path := range paths {
			candidate, err := os.Stat(path)
			if err == nil && sameAgentLaunchDevice(info, candidate) {
				return path
			}
		}
	}
	return ""
}

func sameAgentLaunchDevice(a, b os.FileInfo) bool {
	// Stat_t is unavailable on Windows. Reflection keeps the Darwin Rdev
	// comparison in this portable file without platform-specific declarations.
	rdev := func(info os.FileInfo) (uint64, bool) {
		value := reflect.ValueOf(info.Sys())
		if value.Kind() != reflect.Pointer || value.IsNil() || value.Elem().Kind() != reflect.Struct {
			return 0, false
		}
		field := value.Elem().FieldByName("Rdev")
		if field.CanUint() {
			return field.Uint(), true
		}
		if field.CanInt() {
			return uint64(field.Int()), true
		}
		return 0, false
	}
	left, leftOK := rdev(a)
	right, rightOK := rdev(b)
	return leftOK && rightOK && left == right
}

// Keep offsets into the original command so prefixes and arguments survive
// rewriting byte for byte, including shell quoting and trailing whitespace.
func agentLaunchExecutableOffset(command string) int {
	offset := 0
	for {
		rest := command[offset:]
		trimmed := strings.TrimLeftFunc(rest, unicode.IsSpace)
		offset += len(rest) - len(trimmed)
		if match := leadingCdCommandPattern.FindStringIndex(trimmed); match != nil {
			offset += match[1]
			continue
		}
		if match := leadingEnvPattern.FindStringIndex(trimmed); match != nil {
			offset += match[1]
			continue
		}
		return offset
	}
}

func agentLaunchShellWord(command string) (string, int) {
	var word strings.Builder
	var quote byte
	for i := 0; i < len(command); i++ {
		c := command[i]
		if c == '\\' && quote != '\'' && i+1 < len(command) {
			i++
			word.WriteByte(command[i])
		} else if quote != 0 {
			if c == quote {
				quote = 0
			} else {
				word.WriteByte(c)
			}
		} else if c == '\'' || c == '"' {
			quote = c
		} else if strings.ContainsRune(" \t\r\n;&|<>()", rune(c)) {
			return word.String(), i
		} else {
			word.WriteByte(c)
		}
	}
	if quote != 0 {
		return "", 0
	}
	return word.String(), len(command)
}

func skipPowerShellCallOperator(command string, offset int) int {
	if runtime.GOOS != "windows" || offset >= len(command) || command[offset] != '&' {
		return offset
	}
	rest := command[offset+1:]
	trimmed := strings.TrimLeftFunc(rest, unicode.IsSpace)
	if len(trimmed) == 0 || len(trimmed) == len(rest) {
		return offset
	}
	return len(command) - len(trimmed)
}

func agentLaunchToolFromCommand(command string) string {
	offset := skipPowerShellCallOperator(command, agentLaunchExecutableOffset(command))
	rest := command[offset:]
	word, end := agentLaunchShellWord(rest)
	if cleanProcessCommandName(word) != "agent-launch" {
		rest = strings.TrimSpace(rest[end:])
		word, end = agentLaunchShellWord(rest)
		if word != "agent-launch" {
			return ""
		}
	}
	tool, _ := agentLaunchShellWord(strings.TrimSpace(rest[end:]))
	if agentLaunchToolSupported(tool) {
		return tool
	}
	return ""
}

func rewriteAgentLaunchCommand(command string) string {
	offset := agentLaunchExecutableOffset(command)
	wordOffset := skipPowerShellCallOperator(command, offset)
	word, end := agentLaunchShellWord(command[wordOffset:])
	// This parser does not expand shell words. Keep expansion-bearing paths
	// in the shell rather than passing a literal path to --executable.
	if strings.ContainsAny(command[wordOffset:wordOffset+end], "~$`*?[]{}") {
		return command
	}
	tool := agentToolFromExecutablePath(word)
	if !agentLaunchToolSupported(tool) {
		return command
	}
	executable, err := helperExecutable()
	if err != nil {
		return command
	}
	invocation, ok := shellExecutableCommand(executable)
	if !ok {
		return command
	}
	invocation += " agent-launch " + tool
	if word != tool {
		quoted, ok := shellArgument(word)
		if !ok {
			return command
		}
		invocation += " --executable " + quoted
	}
	return command[:offset] + invocation + command[wordOffset+end:]
}
