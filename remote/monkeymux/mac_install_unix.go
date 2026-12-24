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
	"strconv"
	"strings"
	"time"

	"golang.org/x/sys/unix"
)

// Bump when a new CLI, control or ACP protocol stops supporting older
// MonkeySSH clients. A version number by itself makes no such promise.
const macClientProtocol = "1"
const macSigningRequirement = `identifier "xyz.depollsoft.monkeyssh.monkeymux" and anchor apple generic and certificate 1[field.1.2.840.113635.100.6.2.6] exists and certificate leaf[field.1.2.840.113635.100.6.1.13] exists and certificate leaf[subject.OU] = "43AWMS3YJX"`

// The first helper that accepts a copy at current. Earlier ones refuse to
// attach unless current is a hard link to their own archive.
const macCopiedDefaultVersion = "0.1.342"

var errInvalidMacSignature = errors.New("invalid MonkeyMux Developer ID signature")
var errMacNotExecutable = errors.New("expected a regular executable")

var macBuildName = regexp.MustCompile(`^signed-([0-9]+\.[0-9]+\.[0-9]+)-([a-f0-9]{64})$`)

type macBuild struct{ version, digest string }

type buildStore struct {
	root, platform string
	inspect        func(string) (string, string, error)
}

func (s buildStore) path(slot string) string {
	return filepath.Join(s.root, slot, s.platform, "monkeymux")
}

func (s buildStore) archive(b macBuild) string {
	return s.path("signed-" + b.version + "-" + b.digest)
}

// holdsMacBuild matches an archive slot by content. The default is a copy of
// its archive, so the two never share an inode.
func holdsMacBuild(slot, digest string) bool {
	parts := macBuildName.FindStringSubmatch(slot)
	return parts != nil && parts[2] == digest
}

// All architectures and both signed and preview builds share one launcher.
// The install root exists even before the first signed promotion. The kernel
// releases its lock on exit, including after a crash or lost connection.
func (s buildStore) lock(mode int) (func(), error) {
	dir, err := os.Open(s.root)
	if err != nil {
		return nil, err
	}
	if err = unix.Flock(int(dir.Fd()), mode); err != nil {
		dir.Close()
		return nil, err
	}
	return func() { dir.Close() }, nil
}

// updateMacLauncher makes the decision and publishes the symlink under the
// same lock as promotion. A preview queued before the first signed install
// must recheck current after acquiring the lock.
func (s buildStore) updateMacLauncher(launcher, exe string) error {
	unlock, err := s.lock(unix.LOCK_EX)
	if err != nil {
		return err
	}
	defer unlock()

	target := s.path("current")
	info, err := os.Lstat(target)
	if os.IsNotExist(err) {
		// Only a versioned preview can provide a fallback. Never point the
		// launcher directly at a signed archive or a temporary upload.
		slot := filepath.Base(filepath.Dir(filepath.Dir(exe)))
		if !validHelperVersion(slot) || exe != s.path(slot) {
			return errors.New("no managed Mac helper available")
		}
		target = exe
	} else if err != nil {
		return err
	} else if !info.Mode().IsRegular() || info.Mode()&0111 == 0 {
		return errMacNotExecutable
	}

	existing, err := os.Lstat(launcher)
	if err != nil && !os.IsNotExist(err) {
		return err
	}
	if existing != nil {
		if existing.Mode()&os.ModeSymlink == 0 {
			return nil
		}
		previous, err := os.Readlink(launcher)
		if err != nil {
			return err
		}
		if previous == target || !strings.HasPrefix(previous, s.root+string(filepath.Separator)) {
			return nil
		}
		if target == exe && strings.HasPrefix(previous, filepath.Join(s.root, "current")+string(filepath.Separator)) {
			return nil // Another architecture already has a signed launcher.
		}
	}
	if target != exe {
		if _, _, err := s.inspect(target); err != nil {
			return err
		}
	}
	dir := filepath.Dir(launcher)
	if existing == nil {
		if err := os.MkdirAll(dir, 0755); err != nil {
			return err
		}
		return os.Symlink(target, launcher)
	}
	// Replace only managed links and avoid a gap when invoking the CLI.
	stage, err := os.MkdirTemp(dir, ".monkeymux-")
	if err != nil {
		return err
	}
	defer os.Remove(stage)
	link := filepath.Join(stage, "monkeymux")
	if err := os.Symlink(target, link); err != nil {
		return err
	}
	defer os.Remove(link)
	return os.Rename(link, launcher)
}

func macDigest(path string) (string, error) {
	info, err := os.Lstat(path)
	if err != nil {
		return "", err
	}
	if !info.Mode().IsRegular() || info.Mode()&0111 == 0 {
		return "", errMacNotExecutable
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
		// A timeout or a missing verifier is not proof of damaged code.
		var exit *exec.ExitError
		if ctx.Err() != nil || !errors.As(err, &exit) || exit.ExitCode() != 3 && exit.ExitCode() != 1 {
			return "", "", err
		}
		return "", "", errInvalidMacSignature
	}
	data, err := exec.CommandContext(ctx, path, "mac-info").Output()
	fields := strings.Fields(string(data))
	if err != nil || len(fields) != 3 || !validHelperVersion(fields[0]) || fields[2] != "darwin-"+runtime.GOARCH {
		return "", "", errors.New("invalid signed helper metadata")
	}
	return fields[0], fields[1], nil
}

func (s buildStore) identify(path string) (macBuild, string, error) {
	digest, err := macDigest(path)
	if err != nil {
		return macBuild{}, "", err
	}
	version, protocol, err := s.inspect(path)
	return macBuild{version, digest}, protocol, err
}

// Publish immutable entries only via link(2). A concurrent or repeated
// installation of the same bytes is harmless. Only a verified upload of
// exactly the expected digest can repair a damaged archive.
func (s buildStore) retain(path string, b macBuild) error {
	dest := s.archive(b)
	if err := os.MkdirAll(filepath.Dir(dest), 0700); err != nil {
		return err
	}
	if err := os.Link(path, dest); err != nil {
		if !errors.Is(err, os.ErrExist) {
			return err
		}
		digest, err := macDigest(dest)
		if err != nil && !errors.Is(err, errMacNotExecutable) {
			return err
		}
		if digest != b.digest {
			if info, e := os.Lstat(dest); e != nil || !info.Mode().IsRegular() {
				return errors.New("invalid retained MonkeyMux executable")
			}
			return replaceBuild(path, dest, os.Link)
		}
	}
	return nil
}

// Called under the exclusive lock for both upgrades and confirmed rollbacks.
//
// macOS files a privacy grant under the path of the responsible program, and
// reports either name of a hard link. A link to the archive would file every
// release under its own versioned path and ask again after each update. Copy
// the bytes, so that current has one name and keeps the grant.
func (s buildStore) promote(b macBuild) error {
	place := func(source, staged string) error { return copyMacBuild(source, staged, b.digest) }
	if helperNewer(macCopiedDefaultVersion, b.version) {
		place = os.Link
	}
	return replaceBuild(s.archive(b), s.path("current"), place)
}

func replaceBuild(source, dest string, place func(source, staged string) error) error {
	dir, err := os.MkdirTemp(filepath.Dir(dest), ".promote-")
	if err != nil {
		return err
	}
	defer os.Remove(dir)
	staged := filepath.Join(dir, "monkeymux")
	defer os.Remove(staged)
	if err = place(source, staged); err != nil {
		return err
	}
	return os.Rename(staged, dest)
}

func copyMacBuild(source, dest, digest string) error {
	in, err := os.Open(source)
	if err != nil {
		return err
	}
	defer in.Close()
	out, err := os.OpenFile(dest, os.O_CREATE|os.O_EXCL|os.O_WRONLY, 0700)
	if err != nil {
		return err
	}
	h := sha256.New()
	_, err = io.Copy(io.MultiWriter(out, h), in)
	if err = errors.Join(err, out.Sync(), out.Close()); err != nil {
		return err
	}
	if hex.EncodeToString(h.Sum(nil)) != digest {
		return errors.New("retained MonkeyMux build mismatch")
	}
	return nil
}

// resolve returns an immutable executable for this client. Only the
// installer can promote anything. A probe must not undo a manual rollback.
func (s buildStore) resolve(want macBuild, protocol, upload string) (selected macBuild, err error) {
	mode := unix.LOCK_SH
	if upload != "" {
		mode = unix.LOCK_EX
	}
	unlock, err := s.lock(mode)
	if err != nil {
		return macBuild{}, err
	}
	defer unlock()
	// Refresh a deferred selection before releasing the lock to a concurrent
	// cleanup. A missing or unsafe marker never causes the selection to fail.
	defer func() {
		if err == nil && selected.version != "" {
			markBuildUsed(s.archive(selected))
		}
	}()
	current := s.path("current")
	var active macBuild
	var abi string
	if info, statErr := os.Lstat(current); statErr == nil {
		active, abi, err = s.identify(current)
		if err != nil {
			// A probe must fail closed. Only an approved, separately verified
			// upload may replace a corrupt regular file.
			if upload == "" || !info.Mode().IsRegular() || (!errors.Is(err, errMacNotExecutable) && !errors.Is(err, errInvalidMacSignature)) {
				return macBuild{}, err
			}
			active = macBuild{}
		}
	} else if !os.IsNotExist(statErr) {
		return macBuild{}, statErr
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
func (s buildStore) downgrade(args []string, in io.Reader, out io.Writer) error {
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
	fmt.Fprintf(out, "Switch MonkeyMux from %s to %s (%s) for new workspaces? Running workspaces will stay on their current versions. Type yes to confirm: ", before.version, target.version, target.digest)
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

func (s buildStore) verifyRetained(target macBuild) error {
	b, _, err := s.identify(s.archive(target))
	if err != nil {
		return err
	}
	if b != target {
		return errors.New("retained MonkeyMux build mismatch")
	}
	return nil
}

// zsystem flock -e leaves the shared install-root lock open across exec.
// Validate the descriptor before closing it, and compare the launcher's slot
// with the actual pin so even a same-version replacement fails closed.
func (s buildStore) pinLockedAttach(exe, version, handoff string) (string, error) {
	rawFD, slot, ok := strings.Cut(handoff, ":")
	fd, err := strconv.ParseUint(rawFD, 10, 31)
	var held, root unix.Stat_t
	if !ok || err != nil || fd < 3 || unix.Fstat(int(fd), &held) != nil ||
		unix.Stat(s.root, &root) != nil || held.Dev != root.Dev || held.Ino != root.Ino {
		return "", errors.New("invalid MonkeyMux attach lock")
	}
	defer unix.Close(int(fd))

	pin, err := s.pinCurrent(version)
	if err != nil {
		return "", err
	}
	launched, err := os.Stat(exe)
	current, currentErr := os.Lstat(s.path("current"))
	if err != nil || currentErr != nil || !os.SameFile(launched, current) ||
		filepath.Base(filepath.Dir(filepath.Dir(pin))) != slot {
		return "", errors.New("MonkeyMux changed during attach startup, reconnect to retry")
	}
	return pin, nil
}

func (s buildStore) pinCurrent(version string) (string, error) {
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

func (s buildStore) daemonPath(exe string) (string, func(), error) {
	unlock, err := s.lock(unix.LOCK_SH)
	if err != nil {
		return "", nil, err
	}
	current := s.path("current")
	digest, err := macDigest(current)
	if err == nil && holdsMacBuild(filepath.Base(filepath.Dir(filepath.Dir(exe))), digest) {
		return current, unlock, nil
	}
	unlock()
	return exe, func() {}, nil
}
