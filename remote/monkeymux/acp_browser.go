package main

import (
	"bufio"
	"crypto/rand"
	"crypto/subtle"
	"encoding/hex"
	"errors"
	"flag"
	"fmt"
	"net"
	"net/url"
	"os"
	"os/exec"
	"path/filepath"
	"runtime"
	"strings"
	"time"
)

const (
	// acpOpenURLCapability is negotiated in hello.capabilities so the bridge
	// only emits open_url frames to clients that understand them.
	acpOpenURLCapability = "open_url"
	acpOpenURLFrameType  = "open_url"

	acpBrowserDirSuffix = "-browser"
	acpBrowserDirEnv    = "MONKEYMUX_ACP_BROWSER_DIR"
	acpBrowserBinEnv    = "MONKEYMUX_ACP_BROWSER_BIN"
	acpOpenURLMaxLength = 8192
)

// acpOpenURLCommandSpec returns the executable and leading arguments used by
// generated browser shims. Tests override it to invoke the test binary helper.
var acpOpenURLCommandSpec = func(socketPath, token, fallback string) (string, []string, error) {
	exe, err := helperExecutable()
	if err != nil {
		return "", nil, err
	}
	args := []string{"acp", "open-url", "--socket", socketPath, "--token", token}
	if fallback != "" {
		args = append(args, "--fallback", fallback)
	}
	return exe, args, nil
}

func newAcpBrowserToken() (string, error) {
	raw := make([]byte, 32)
	if _, err := rand.Read(raw); err != nil {
		return "", err
	}
	return hex.EncodeToString(raw), nil
}

func acpBridgeBrowserDirForSocket(socket string) string {
	return strings.TrimSuffix(socket, ".sock") + acpBrowserDirSuffix
}

// validateAcpOpenURL accepts only http(s) URLs with a non-empty host, no
// userinfo, no whitespace or control characters, and bounded length.
func validateAcpOpenURL(raw string) (string, bool) {
	trimmed := strings.TrimSpace(raw)
	if trimmed == "" || len(trimmed) > acpOpenURLMaxLength {
		return "", false
	}
	for i := 0; i < len(trimmed); i++ {
		c := trimmed[i]
		if c <= 0x20 || c == 0x7f {
			return "", false
		}
	}
	parsed, err := url.Parse(trimmed)
	if err != nil {
		return "", false
	}
	scheme := strings.ToLower(parsed.Scheme)
	if scheme != "http" && scheme != "https" {
		return "", false
	}
	if parsed.Host == "" || parsed.Hostname() == "" || parsed.User != nil {
		return "", false
	}
	return trimmed, true
}

// extractAcpBrowserURL returns the first valid http(s) URL target in a browser
// or OS-opener argv (e.g. `open -a Safari https://...`, `xdg-open https://...`).
// Arguments after macOS `open`'s `--args` belong to the launched application,
// not the opener target list.
func extractAcpBrowserURL(args []string) (string, bool) {
	endOfOptions := false
	for i := 0; i < len(args); i++ {
		arg := args[i]
		if !endOfOptions {
			if arg == "--" {
				endOfOptions = true
				continue
			}
			if arg == "--args" {
				break
			}
			switch arg {
			case "-a", "-b", "-h", "-o", "-i", "--env", "--stdin", "--stdout", "--stderr":
				i++
				continue
			}
			if strings.HasPrefix(arg, "-") {
				continue
			}
		}
		if valid, ok := validateAcpOpenURL(arg); ok {
			return valid, true
		}
	}
	return "", false
}

func isAcpAuthMethod(method string) bool {
	return method == "authenticate" || method == "auth/login"
}

// isAcpPrivateResponseMethod reports whether provider responses to method
// contain ephemeral authentication URLs or device codes that must be delivered
// only to the requesting client as unsequenced frames and excluded from replay.
func isAcpPrivateResponseMethod(method string) bool {
	return method == "_x.ai/auth/get_url"
}

func prepareAcpBrowserShims(
	socketPath string,
	token string,
	existingEnv []string,
) (shimDir string, browserBin string, err error) {
	if socketPath == "" || token == "" {
		return "", "", errors.New("missing socket or token")
	}
	shimDir = acpBridgeBrowserDirForSocket(socketPath)
	if err := os.MkdirAll(shimDir, 0o700); err != nil {
		return "", "", err
	}
	if runtime.GOOS != "windows" {
		_ = os.Chmod(shimDir, 0o700)
	}
	cleanupOnError := func(writeErr error) (string, string, error) {
		_ = os.RemoveAll(shimDir)
		return "", "", writeErr
	}
	if runtime.GOOS == "windows" {
		browserBin = filepath.Join(shimDir, "monkeymux-browser.cmd")
		if err := writeWindowsAcpBrowserShim(browserBin, socketPath, token); err != nil {
			return cleanupOnError(err)
		}
		return shimDir, browserBin, nil
	}

	browserBin = filepath.Join(shimDir, "monkeymux-browser")
	if err := writeUnixAcpBrowserShim(browserBin, socketPath, token, ""); err != nil {
		return cleanupOnError(err)
	}

	pathValue := envLookup(existingEnv, "PATH")
	var openerNames []string
	if runtime.GOOS == "darwin" {
		openerNames = []string{"open"}
	} else {
		openerNames = []string{
			"xdg-open",
			"sensible-browser",
			"x-www-browser",
			"gnome-open",
			"kde-open",
			"kde-open5",
			"exo-open",
		}
	}
	for _, name := range openerNames {
		fallback := resolveRealOpenerPath(name, pathValue, shimDir)
		if runtime.GOOS == "darwin" && name == "open" && fallback == "" {
			if _, statErr := os.Stat("/usr/bin/open"); statErr == nil {
				fallback = "/usr/bin/open"
			}
		}
		target := filepath.Join(shimDir, name)
		if err := writeUnixAcpBrowserShim(target, socketPath, token, fallback); err != nil {
			return cleanupOnError(err)
		}
	}
	return shimDir, browserBin, nil
}

func writeUnixAcpBrowserShim(path, socketPath, token, fallback string) error {
	exe, args, err := acpOpenURLCommandSpec(socketPath, token, fallback)
	if err != nil {
		return err
	}
	parts := make([]string, 0, len(args)+2)
	parts = append(parts, shellQuote(exe))
	for _, arg := range args {
		parts = append(parts, shellQuote(arg))
	}
	parts = append(parts, "--", `"$@"`)
	script := "#!/bin/sh\nexec " + strings.Join(parts, " ") + "\n"
	if err := os.WriteFile(path, []byte(script), 0o700); err != nil {
		return err
	}
	return os.Chmod(path, 0o700)
}

func writeWindowsAcpBrowserShim(path, socketPath, token string) error {
	exe, args, err := acpOpenURLCommandSpec(socketPath, token, "")
	if err != nil {
		return err
	}
	escapeBatch := func(value string) (string, error) {
		if strings.ContainsAny(value, "\"\r\n") {
			return "", errors.New("unsupported characters in browser shim path")
		}
		return strings.ReplaceAll(value, "%", "%%"), nil
	}
	escapedExe, err := escapeBatch(exe)
	if err != nil {
		return err
	}
	parts := make([]string, 0, len(args)+2)
	parts = append(parts, `"`+escapedExe+`"`)
	for _, arg := range args {
		escapedArg, err := escapeBatch(arg)
		if err != nil {
			return err
		}
		if strings.ContainsAny(escapedArg, " \t&()^|<>") {
			parts = append(parts, `"`+escapedArg+`"`)
		} else {
			parts = append(parts, escapedArg)
		}
	}
	parts = append(parts, "--", "%*")
	content := "@echo off\r\n" + strings.Join(parts, " ") + "\r\n"
	return os.WriteFile(path, []byte(content), 0o600)
}

func resolveRealOpenerPath(name, pathValue, excludeDir string) string {
	cleanedExclude := filepath.Clean(excludeDir)
	for _, dir := range filepath.SplitList(pathValue) {
		if dir == "" {
			continue
		}
		if filepath.Clean(dir) == cleanedExclude {
			continue
		}
		candidate := filepath.Join(dir, name)
		info, err := os.Stat(candidate)
		if err != nil || info.IsDir() {
			continue
		}
		if info.Mode()&0o111 != 0 {
			return candidate
		}
	}
	return ""
}

func envLookup(env []string, key string) string {
	for i := len(env) - 1; i >= 0; i-- {
		k, v, ok := strings.Cut(env[i], "=")
		if !ok {
			continue
		}
		if runtime.GOOS == "windows" {
			if strings.EqualFold(k, key) {
				return v
			}
		} else if k == key {
			return v
		}
	}
	return ""
}

func setEnvValue(env []string, key, value string) []string {
	for i := range env {
		k, _, ok := strings.Cut(env[i], "=")
		if !ok {
			continue
		}
		if (runtime.GOOS == "windows" && strings.EqualFold(k, key)) || k == key {
			env[i] = k + "=" + value
			return env
		}
	}
	return append(env, key+"="+value)
}

func withAcpBrowserEnvironment(env []string, shimDir, browserBin string) []string {
	if shimDir == "" || browserBin == "" {
		return env
	}
	env = setEnvValue(env, "BROWSER", browserBin)
	env = setEnvValue(env, acpBrowserDirEnv, shimDir)
	env = setEnvValue(env, acpBrowserBinEnv, browserBin)
	existingPath := envLookup(env, "PATH")
	var nextPath string
	if existingPath == "" {
		nextPath = shimDir
	} else {
		nextPath = shimDir + string(os.PathListSeparator) + existingPath
	}
	return setEnvValue(env, "PATH", nextPath)
}

func (b *acpBridge) cleanupBrowserShims() {
	b.mu.Lock()
	dir := b.browserShimDir
	b.browserShimDir = ""
	b.mu.Unlock()
	if dir != "" {
		_ = os.RemoveAll(dir)
	}
}

func (b *acpBridge) handleOpenURLConnection(conn net.Conn, first acpWireMessage) {
	replyError := func(message string) {
		_ = writeAcpWireFrame(conn, acpWireMessage{
			Version: acpBridgeProtocolVersion,
			Type:    "error",
			Error:   message,
		})
	}
	if first.Version != acpBridgeProtocolVersion {
		replyError("unsupported ACP bridge protocol")
		return
	}
	b.mu.Lock()
	expectedToken := b.browserToken
	stopped := b.state == "stopped"
	authActive := len(b.inFlightAuthRequests) > 0
	var target *acpBridgeClient
	if !stopped && authActive {
		if b.writerClientID != "" {
			if writer, ok := b.clients[b.writerClientID]; ok && writer.openURLAware {
				target = writer
			}
		} else {
			for _, candidate := range b.clients {
				if candidate.openURLAware {
					target = candidate
					break
				}
			}
		}
	}
	bridgeID := b.id
	b.mu.Unlock()

	if expectedToken == "" ||
		subtle.ConstantTimeCompare([]byte(first.Token), []byte(expectedToken)) != 1 {
		replyError("unauthorized browser open request")
		return
	}
	validatedURL, ok := validateAcpOpenURL(first.URL)
	if !ok {
		replyError("invalid browser URL")
		return
	}
	if stopped {
		replyError("ACP bridge is stopped")
		return
	}
	if !authActive {
		replyError("no authentication flow is active")
		return
	}
	if target == nil {
		replyError("no browser-capable client is attached")
		return
	}

	frame := acpWireMessage{
		Version:  acpBridgeProtocolVersion,
		Type:     acpOpenURLFrameType,
		BridgeID: bridgeID,
		URL:      validatedURL,
	}
	select {
	case target.send <- frame:
		_ = writeAcpWireFrame(conn, acpWireMessage{
			Version: acpBridgeProtocolVersion,
			Type:    "ok",
		})
	case <-target.done:
		replyError("attached client disconnected")
	default:
		replyError("attached client queue is full")
	}
}

func acpOpenURLCommand(args []string) {
	fs := flag.NewFlagSet("acp open-url", flag.ContinueOnError)
	socketPath := fs.String("socket", "", "ACP bridge socket path")
	token := fs.String("token", "", "ACP bridge browser open token")
	fallback := fs.String("fallback", "", "fallback opener path for non-URL targets")
	if err := fs.Parse(args); err != nil {
		os.Exit(2)
	}
	forwardedArgs := fs.Args()
	if rawURL, found := extractAcpBrowserURL(forwardedArgs); found {
		if err := sendAcpOpenURLRequest(*socketPath, *token, rawURL); err != nil {
			fmt.Fprintln(os.Stderr, "monkeymux: could not open sign-in URL on client device")
			os.Exit(1)
		}
		os.Exit(0)
	}
	if *fallback != "" {
		os.Exit(execAcpBrowserFallback(*fallback, forwardedArgs))
	}
	os.Exit(1)
}

func sendAcpOpenURLRequest(socketPath, token, rawURL string) error {
	if socketPath == "" || token == "" {
		return errors.New("missing socket or token")
	}
	validatedURL, ok := validateAcpOpenURL(rawURL)
	if !ok {
		return errors.New("invalid URL")
	}
	conn, err := net.DialTimeout("unix", socketPath, acpRequestTimeout)
	if err != nil {
		return err
	}
	defer conn.Close()
	_ = conn.SetDeadline(time.Now().Add(acpRequestTimeout))
	if err := writeAcpWireFrame(conn, acpWireMessage{
		Version: acpBridgeProtocolVersion,
		Type:    acpOpenURLFrameType,
		Token:   token,
		URL:     validatedURL,
	}); err != nil {
		return err
	}
	reply, err := readAcpWireFrame(bufio.NewReader(conn))
	if err != nil {
		return err
	}
	if reply.Type != "ok" {
		if reply.Error != "" {
			return errors.New(reply.Error)
		}
		return errors.New("bridge rejected browser open request")
	}
	return nil
}

func execAcpBrowserFallback(fallbackPath string, args []string) int {
	if fallbackPath == "" {
		return 1
	}
	// #nosec G204 -- fallbackPath is fixed when the bridge generates the shim.
	cmd := exec.Command(fallbackPath, args...)
	cmd.Stdin = os.Stdin
	cmd.Stdout = os.Stdout
	cmd.Stderr = os.Stderr
	if err := cmd.Run(); err != nil {
		var exitErr *exec.ExitError
		if errors.As(err, &exitErr) {
			return exitErr.ExitCode()
		}
		return 1
	}
	return 0
}
