package main

import (
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"runtime"
	"strings"
)

func managedMacStore() (buildStore, error) {
	home, err := os.UserHomeDir()
	if err != nil {
		return buildStore{}, err
	}
	return buildStore{filepath.Join(home, ".monkeyssh", "bin", "monkeymux"), "darwin-" + runtime.GOARCH, inspectMacBinary}, nil
}

func macManagementCommand(args []string) error {
	if args[0] == "mac-info" {
		fmt.Println(monkeyMuxVersion, macClientProtocol, "darwin-"+runtime.GOARCH)
		return nil
	}
	store, err := managedMacStore()
	if err != nil {
		return err
	}
	if args[0] == "mac-launcher" {
		home, err := os.UserHomeDir()
		if err != nil {
			return err
		}
		exe, err := os.Executable()
		if err != nil {
			return err
		}
		return store.updateMacLauncher(filepath.Join(home, ".local", "bin", "monkeymux"), exe)
	}
	if args[0] == "downgrade" {
		return store.downgrade(args[1:], os.Stdin, os.Stdout)
	}
	if len(args) != 4 || !validHelperVersion(args[1]) || !macBuildName.MatchString("signed-"+args[1]+"-"+args[2]) {
		return errors.New("invalid install request")
	}
	var upload string
	if args[0] == "mac-install" {
		upload, err = os.Executable()
		if err != nil {
			return err
		}
		stagedDir, err := os.Stat(filepath.Dir(upload))
		expectedDir, dirErr := os.Stat(filepath.Dir(store.path("current")))
		if !strings.HasPrefix(filepath.Base(upload), ".monkeymux.") || !strings.HasSuffix(upload, ".tmp") ||
			err != nil || dirErr != nil || !os.SameFile(stagedDir, expectedDir) {
			return errors.New("expected a staged MonkeyMux helper")
		}
		defer os.Remove(upload)
	}
	selected, err := store.resolve(macBuild{args[1], args[2]}, args[3], upload)
	if err != nil {
		return err
	}
	if selected.version == "" {
		fmt.Println("missing")
	} else {
		fmt.Println(selected.version, selected.digest)
	}
	return nil
}

// Record the immutable archive at process startup. Daemons inherit
// protection from their parent, and a foreground attach via current
// inherits the launcher's lock descriptor across exec.
func init() {
	var lock string
	var lockedAttach bool
	if len(os.Args) > 1 {
		switch os.Args[1] {
		case "mac-info", "mac-select", "mac-install", "downgrade", "version", "--version", "-v":
			return
		case "attach":
			lock, lockedAttach = os.LookupEnv("MONKEYMUX_ATTACH_LOCK")
			os.Unsetenv("MONKEYMUX_ATTACH_LOCK")
		}
	}
	exe, exeErr := os.Executable()
	store, storeErr := managedMacStore()
	if err := errors.Join(exeErr, storeErr); err != nil {
		if lockedAttach {
			fatal(err)
		}
		return
	}

	var path string
	var err error
	if lockedAttach {
		path, err = store.pinLockedAttach(exe, monkeyMuxVersion, lock)
	} else {
		resolved, resolveErr := filepath.EvalSymlinks(exe)
		current, currentErr := filepath.EvalSymlinks(store.path("current"))
		if resolveErr != nil || currentErr != nil || current != resolved {
			return
		}
		path, err = store.pinCurrent(monkeyMuxVersion)
	}
	if err != nil {
		// Stop before attach can shut down an existing workspace.
		fatal(err)
	}
	helperExecutable = func() (string, error) { return path, nil }
}

// Launch the server at its stable path only when current holds the same
// build as the client's selected archive. The server is what macOS asks
// about when an agent opens a protected folder, so its path must outlive an
// update. Hold the shared lock until the child has pinned itself and
// answered its startup handshake.
func daemonExecutable() (string, func(), error) {
	exe, err := helperExecutable()
	if err != nil {
		return "", nil, err
	}
	store, err := managedMacStore()
	if err != nil || !macBuildName.MatchString(filepath.Base(filepath.Dir(filepath.Dir(exe)))) {
		return exe, func() {}, nil
	}
	return store.daemonPath(exe)
}
