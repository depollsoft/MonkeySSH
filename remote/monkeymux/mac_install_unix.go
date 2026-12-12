//go:build !windows

package main

import (
	"bufio"
	"context"
	"crypto/sha256"
	"encoding/hex"
	"errors"
	"fmt"
	"io"
	"os"
	"os/exec"
	"path/filepath"
	"regexp"
	"runtime"
	"strings"
	"time"

	"golang.org/x/sys/unix"
)

// Bump when a new CLI, control or ACP protocol stops supporting older
// MonkeySSH clients. A version number by itself makes no such promise.
const macClientProtocol = "1"
const macSigningRequirement = `identifier "xyz.depollsoft.monkeyssh.monkeymux" and anchor apple generic and certificate 1[field.1.2.840.113635.100.6.2.6] exists and certificate leaf[field.1.2.840.113635.100.6.1.13] exists and certificate leaf[subject.OU] = "43AWMS3YJX"`

var macBuildName = regexp.MustCompile(`^signed-([0-9]+\.[0-9]+\.[0-9]+)-([a-f0-9]{64})$`)

type macBuild struct{ version, digest string }

type macStore struct {
	root, platform string
	inspect        func(string) (string, string, error)
}

func (s macStore) path(slot string) string {
	return filepath.Join(s.root, slot, s.platform, "monkeymux")
}

func (s macStore) archive(b macBuild) string {
	return s.path("signed-" + b.version + "-" + b.digest)
}

// The platform directory is never replaced. The kernel releases the lock
// when the installer exits, including after a crash or lost connection.
func (s macStore) lock(mode int) (func(), error) {
	dir, err := os.Open(filepath.Dir(s.path("current")))
	if err != nil {
		return nil, err
	}
	if err = unix.Flock(int(dir.Fd()), mode); err != nil {
		dir.Close()
		return nil, err
	}
	return func() { dir.Close() }, nil
}

func macDigest(path string) (string, error) {
	info, err := os.Lstat(path)
	if err != nil {
		return "", err
	}
	if !info.Mode().IsRegular() || info.Mode()&0111 == 0 {
		return "", errors.New("expected a regular executable")
	}
	file, err := os.Open(path)
	if err != nil {
		return "", err
	}
	defer file.Close()
	h := sha256.New()
	if _, err = io.Copy(h, file); err != nil {
		return "", err
	}
	return hex.EncodeToString(h.Sum(nil)), nil
}

// Never execute a different build to ask its version before verifying its
// designated identity. mac-info is deliberately independent of install locks.
func inspectMacBinary(path string) (string, string, error) {
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	if err := exec.CommandContext(ctx, "/usr/bin/codesign", "--verify", "--strict", "-R="+macSigningRequirement, path).Run(); err != nil {
		return "", "", errors.New("invalid MonkeyMux Developer ID signature")
	}
	data, err := exec.CommandContext(ctx, path, "mac-info").Output()
	fields := strings.Fields(string(data))
	if err != nil || len(fields) != 3 || !validHelperVersion(fields[0]) || fields[2] != "darwin-"+runtime.GOARCH {
		return "", "", errors.New("invalid signed helper metadata")
	}
	return fields[0], fields[1], nil
}

func (s macStore) identify(path string) (macBuild, string, error) {
	digest, err := macDigest(path)
	if err != nil {
		return macBuild{}, "", err
	}
	version, protocol, err := s.inspect(path)
	return macBuild{version, digest}, protocol, err
}

// Publish immutable entries only via link(2). A concurrent or repeated
// installation of the same bytes is harmless. Never overwrite an archive.
func (s macStore) retain(path string, b macBuild) error {
	dest := s.archive(b)
	if err := os.MkdirAll(filepath.Dir(dest), 0700); err != nil {
		return err
	}
	if err := os.Link(path, dest); err != nil {
		if !errors.Is(err, os.ErrExist) {
			return err
		}
		digest, err := macDigest(dest)
		if err != nil || digest != b.digest {
			return errors.New("invalid retained MonkeyMux executable")
		}
	}
	return nil
}

// Called under the exclusive lock for both upgrades and confirmed rollbacks.
func (s macStore) promote(b macBuild) error {
	current := s.path("current")
	staged, err := os.MkdirTemp(filepath.Dir(current), ".promote-")
	if err != nil {
		return err
	}
	defer os.Remove(staged)
	link := filepath.Join(staged, "monkeymux")
	if err = os.Link(s.archive(b), link); err != nil {
		return err
	}
	defer os.Remove(link)
	return os.Rename(link, current)
}

// resolve returns an immutable executable for this client. Only the
// installer can promote anything. A probe must not undo a manual rollback.
func (s macStore) resolve(want macBuild, protocol, upload string) (macBuild, error) {
	mode := unix.LOCK_SH
	if upload != "" {
		mode = unix.LOCK_EX
	}
	unlock, err := s.lock(mode)
	if err != nil {
		return macBuild{}, err
	}
	defer unlock()
	current := s.path("current")
	var active macBuild
	var abi string
	if _, err = os.Lstat(current); err == nil {
		active, abi, err = s.identify(current)
		if err != nil {
			return macBuild{}, err
		}
	} else if !os.IsNotExist(err) {
		return macBuild{}, err
	}
	if upload != "" {
		staged, _, err := s.identify(upload)
		if err != nil {
			return macBuild{}, err
		}
		if staged != want {
			return macBuild{}, errors.New("uploaded MonkeyMux build mismatch")
		}
		if err = s.retain(upload, want); err != nil {
			return macBuild{}, err
		}
		if active.version == "" || helperNewer(want.version, active.version) {
			return want, s.promote(want)
		}
	}
	if active == want || (helperNewer(active.version, want.version) && abi == protocol) {
		// Only select an archive with the same bytes as the verified executable.
		if digest, err := macDigest(s.archive(active)); err == nil && digest == active.digest {
			return active, nil
		}
		if upload != "" {
			return want, nil
		}
		return macBuild{}, nil
	}
	if anyVersionAtLeast(active.version, want.version) {
		if digest, err := macDigest(s.archive(want)); err == nil && digest == want.digest {
			return want, nil
		}
	}
	return macBuild{}, nil
}

// Never hold the install lock while waiting for a person. Revalidate both
// builds after confirmation so the answer applies to this exact transition.
func (s macStore) downgrade(args []string, in io.Reader, out io.Writer) error {
	list := len(args) == 1 && args[0] == "--list"
	if !list && (len(args) < 1 || len(args) > 2 || !validHelperVersion(args[0])) {
		return errors.New("usage: monkeymux downgrade --list | VERSION [SHA256]")
	}
	before, _, err := s.identify(s.path("current"))
	if err != nil {
		return err
	}
	if !list && !helperNewer(before.version, args[0]) {
		return errors.New("choose a version older than the current helper")
	}
	entries, err := os.ReadDir(s.root)
	if err != nil {
		return err
	}
	var matches []macBuild
	for _, dir := range entries {
		parts := macBuildName.FindStringSubmatch(dir.Name())
		if !dir.IsDir() || parts == nil || !helperNewer(before.version, parts[1]) {
			continue
		}
		if !list && (parts[1] != args[0] || (len(args) == 2 && parts[2] != args[1])) {
			continue
		}
		b := macBuild{parts[1], parts[2]}
		if _, err := os.Lstat(s.archive(b)); err == nil {
			matches = append(matches, b)
		}
	}
	if list {
		fmt.Fprintln(out, "Current:", before.version)
		for _, b := range matches {
			if err := s.verifyRetained(b); err == nil {
				fmt.Fprintln(out, b.version, b.digest)
			}
		}
		return nil
	}
	if len(matches) == 0 {
		return errors.New("no retained build of that version for this Mac")
	}
	if len(matches) > 1 {
		for _, b := range matches {
			fmt.Fprintln(out, b.digest)
		}
		return errors.New("multiple builds found, specify the full SHA256 after the version")
	}
	target := matches[0]
	if err = s.verifyRetained(target); err != nil {
		return err
	}
	fmt.Fprintf(out, "Switch MonkeyMux from %s to %s (%s) for new sessions? Running workspaces will stay on their current versions. Type yes to confirm: ", before.version, target.version, target.digest)
	reply, err := bufio.NewReader(in).ReadString('\n')
	if err != nil || strings.TrimSpace(reply) != "yes" {
		return errors.New("downgrade cancelled")
	}
	unlock, err := s.lock(unix.LOCK_EX)
	if err != nil {
		return err
	}
	defer unlock()
	current, _, err := s.identify(s.path("current"))
	if err != nil {
		return err
	}
	if current != before {
		return errors.New("current build changed during confirmation, retry the downgrade")
	}
	if err = s.verifyRetained(target); err != nil {
		return err
	}
	if err := s.promote(target); err != nil {
		return err
	}
	fmt.Fprintln(out, "MonkeyMux default changed to", target.version)
	return nil
}

func (s macStore) verifyRetained(target macBuild) error {
	b, _, err := s.identify(s.archive(target))
	if err != nil {
		return err
	}
	if b != target {
		return errors.New("retained MonkeyMux build mismatch")
	}
	return nil
}

func (s macStore) pinCurrent(version string) (string, error) {
	current := s.path("current")
	digest, err := macDigest(current)
	if err != nil {
		return "", err
	}
	archive := s.archive(macBuild{version, digest})
	if expected, err := macDigest(archive); err != nil || expected != digest {
		return "", errors.New("MonkeyMux changed during startup or lost its archive, reconnect to retry")
	}
	return archive, nil
}

func (s macStore) daemonPath(exe string) (string, func(), error) {
	unlock, err := s.lock(unix.LOCK_SH)
	if err != nil {
		return "", nil, err
	}
	current := s.path("current")
	info, err := os.Lstat(current)
	pinned, pinErr := os.Lstat(exe)
	if err == nil && pinErr == nil && os.SameFile(info, pinned) {
		return current, unlock, nil
	}
	unlock()
	return exe, func() {}, nil
}
