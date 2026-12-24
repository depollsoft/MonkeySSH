//go:build !windows

package main

import (
	"bytes"
	"errors"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"testing"
	"time"

	"golang.org/x/sys/unix"
)

func testMacStore(t *testing.T) buildStore {
	t.Helper()
	// Replace only Developer ID verification and the resulting mac-info call.
	// Use the real kernel locks, copies, checksums and atomic rename.
	s := buildStore{root: t.TempDir(), platform: "darwin-arm64", inspect: func(path string) (string, string, error) {
		raw, err := os.ReadFile(path)
		parts := strings.Fields(string(raw))
		if err != nil || len(parts) != 4 || parts[0] != "trusted" {
			return "", "", errInvalidMacSignature
		}
		return parts[1], parts[2], nil
	}}
	if err := os.MkdirAll(filepath.Dir(s.path("current")), 0700); err != nil {
		t.Fatal(err)
	}
	return s
}

func stageMacBuild(t *testing.T, s buildStore, v, protocol, label string) (macBuild, string) {
	t.Helper()
	path := filepath.Join(s.root, label)
	if err := os.WriteFile(path, []byte("trusted "+v+" "+protocol+" "+label), 0700); err != nil {
		t.Fatal(err)
	}
	digest, err := macDigest(path)
	if err != nil {
		t.Fatal(err)
	}
	return macBuild{v, digest}, path
}

func installMacBuild(t *testing.T, s buildStore, v, protocol, label string) macBuild {
	t.Helper()
	b, path := stageMacBuild(t, s, v, protocol, label)
	if _, err := s.resolve(b, protocol, path); err != nil {
		t.Fatal(err)
	}
	return b
}

func requireMacDefault(t *testing.T, s buildStore, b macBuild) {
	t.Helper()
	got, _, err := s.identify(s.path("current"))
	if err != nil || got != b {
		t.Fatalf("current = %v, %v; want %v", got, err, b)
	}
}

func sharesInode(t *testing.T, a, b string) bool {
	t.Helper()
	first, err := os.Lstat(a)
	if err != nil {
		t.Fatal(err)
	}
	second, err := os.Lstat(b)
	if err != nil {
		t.Fatal(err)
	}
	return os.SameFile(first, second)
}

// macOS reports either name of a hard link as the path of a running program,
// so a default linked to its archive loses its privacy grants in each update.
func TestMacDefaultNeverSharesAnInodeWithAnArchive(t *testing.T) {
	s := testMacStore(t)
	var builds []macBuild
	for _, version := range []string{macCopiedDefaultVersion, "0.2.1", "0.2.2"} {
		builds = append(builds, installMacBuild(t, s, version, "1", version))
		requireMacDefault(t, s, builds[len(builds)-1])
		for _, b := range builds {
			if err := s.verifyRetained(b); err != nil {
				t.Fatal(err)
			}
			if sharesInode(t, s.path("current"), s.archive(b)) {
				t.Fatalf("current is a hard link to %s", b.version)
			}
		}
	}
	if err := s.downgrade([]string{builds[1].version}, strings.NewReader("yes\n"), io.Discard); err != nil {
		t.Fatal(err)
	}
	requireMacDefault(t, s, builds[1])
	if sharesInode(t, s.path("current"), s.archive(builds[1])) {
		t.Fatal("rollback linked current to its archive")
	}
}

// Helpers before macCopiedDefaultVersion compare inodes when they attach, and
// refuse to start if current is a copy.
func TestMacRollbackLinksHelpersThatRequireIt(t *testing.T) {
	s := testMacStore(t)
	legacy := installMacBuild(t, s, "0.1.341", "1", "legacy")
	newer := installMacBuild(t, s, "0.2.1", "1", "newer")
	if err := s.downgrade([]string{legacy.version}, strings.NewReader("yes\n"), io.Discard); err != nil {
		t.Fatal(err)
	}
	requireMacDefault(t, s, legacy)
	if !sharesInode(t, s.path("current"), s.archive(legacy)) {
		t.Fatal("legacy helper cannot attach through a copy")
	}
	if path, release, err := s.daemonPath(s.archive(legacy)); err != nil || path != s.path("current") {
		t.Fatal(path, err)
	} else {
		release()
	}
	latest := installMacBuild(t, s, "0.2.2", "1", "latest")
	requireMacDefault(t, s, latest)
	if sharesInode(t, s.path("current"), s.archive(latest)) {
		t.Fatal("upgrade after a rollback linked current again")
	}
	if err := errors.Join(s.verifyRetained(legacy), s.verifyRetained(newer)); err != nil {
		t.Fatal(err)
	}
}

func TestMacPromotionRejectsChangedArchive(t *testing.T) {
	s := testMacStore(t)
	old := installMacBuild(t, s, "0.2.1", "1", "old")
	next, upload := stageMacBuild(t, s, "0.2.2", "1", "next")
	if err := s.retain(upload, next); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(s.archive(next), []byte("trusted 0.2.2 1 other"), 0700); err != nil {
		t.Fatal(err)
	}
	if err := s.promote(next); err == nil {
		t.Fatal("promoted bytes that do not match their digest")
	}
	requireMacDefault(t, s, old)
	entries, err := os.ReadDir(filepath.Dir(s.path("current")))
	if err != nil || len(entries) != 1 {
		t.Fatalf("failed promotion left files behind: %v %v", entries, err)
	}
}

func TestMacSelectionRequiresCompatibilityAndRetainsDistinctBuilds(t *testing.T) {
	s := testMacStore(t)
	old := installMacBuild(t, s, "0.2.9", "1", "old")
	newer := installMacBuild(t, s, "0.2.10", "1", "new")
	same := installMacBuild(t, s, "0.2.10", "1", "rebuild")
	for _, tc := range []struct {
		want     macBuild
		protocol string
		selected macBuild
	}{
		{old, "1", newer}, {old, "2", old}, {same, "1", same}, {newer, "1", newer},
	} {
		got, err := s.resolve(tc.want, tc.protocol, "")
		if err != nil || got != tc.selected {
			t.Fatalf("selection for %+v = %v %v", tc, got, err)
		}
	}
	requireMacDefault(t, s, newer)
	incompatible := installMacBuild(t, s, "0.2.11", "2", "incompatible")
	if got, err := s.resolve(old, "1", ""); err != nil || got != old {
		t.Fatal(got, err)
	}
	missing, path := stageMacBuild(t, s, "0.2.8", "1", "missing")
	if got, err := s.resolve(missing, "1", ""); err != nil || got != (macBuild{}) {
		t.Fatal(got, err)
	}
	if got, err := s.resolve(missing, "1", path); err != nil || got != missing {
		t.Fatal(got, err)
	}
	requireMacDefault(t, s, incompatible)
}

// The launcher has exec'd current, but init has not yet pinned it. An
// installer must see the inherited lock until pinning finishes, even if
// the other release has exactly the same version number.
func TestMacAttachPinsBeforeReleasingInstallLock(t *testing.T) {
	s := testMacStore(t)
	old := installMacBuild(t, s, "0.2.312", "1", "old")
	rebuild := installMacBuild(t, s, old.version, "1", "rebuild")
	installer, err := os.Open(s.root)
	if err != nil {
		t.Fatal(err)
	}
	defer installer.Close()
	inherit := func() string {
		fd, err := unix.Open(s.root, unix.O_RDONLY, 0)
		if err != nil {
			t.Fatal(err)
		}
		if err := unix.Flock(fd, unix.LOCK_SH); err != nil {
			t.Fatal(err)
		}
		return fmt.Sprintf("%d:signed-%s-%s", fd, old.version, old.digest)
	}

	lock := inherit()
	if err := unix.Flock(int(installer.Fd()), unix.LOCK_EX|unix.LOCK_NB); err != unix.EWOULDBLOCK {
		t.Fatalf("promotion could acquire the lock before pinning: %v", err)
	}
	pin, err := s.pinLockedAttach(s.path("current"), old.version, lock)
	if err != nil || pin != s.archive(old) {
		t.Fatalf("pin = %q, %v", pin, err)
	}
	if err := unix.Flock(int(installer.Fd()), unix.LOCK_EX|unix.LOCK_NB); err != nil {
		t.Fatalf("attached terminal still blocks promotion: %v", err)
	}
	if err := s.promote(rebuild); err != nil {
		t.Fatal(err)
	}
	if err := unix.Flock(int(installer.Fd()), unix.LOCK_UN); err != nil {
		t.Fatal(err)
	}
	if err := s.verifyRetained(old); err != nil {
		t.Fatal(err)
	}

	// Even if the launcher hands off a stale selection, init must never
	// silently bind a same-version replacement for later self-launches.
	if _, err := s.pinLockedAttach(s.path("current"), old.version, inherit()); err == nil {
		t.Fatal("accepted a replacement archive with a different digest")
	}
	if err := unix.Flock(int(installer.Fd()), unix.LOCK_EX|unix.LOCK_NB); err != nil {
		t.Fatalf("failed startup leaked the lock: %v", err)
	}
}

func TestMacConcurrentPromotionAndDaemonPin(t *testing.T) {
	s := testMacStore(t)
	old := installMacBuild(t, s, "0.2.9", "1", "original")
	pin, err := s.pinCurrent(old.version)
	if err != nil || pin != s.archive(old) {
		t.Fatal(pin, err)
	}
	path, release, err := s.daemonPath(pin)
	if err != nil || path != s.path("current") {
		t.Fatal(path, err)
	}
	var wg sync.WaitGroup
	done := make(chan struct{})
	var latest macBuild
	for i := 10; i <= 20; i++ {
		b, upload := stageMacBuild(t, s, fmt.Sprintf("0.2.%d", i), "1", fmt.Sprintf("phone%d", i))
		latest = b
		wg.Go(func() {
			if _, err := s.resolve(b, "1", upload); err != nil {
				t.Error(err)
			}
		})
	}
	go func() { wg.Wait(); close(done) }()
	select {
	case <-done:
		t.Error("installer replaced current before daemon startup finished")
	case <-time.After(30 * time.Millisecond):
	}
	requireMacDefault(t, s, old)
	release()
	select {
	case <-done:
	case <-time.After(5 * time.Second):
		t.Fatal("installers stuck")
	}
	requireMacDefault(t, s, latest)
	// The first server can create a subprocess after another device updates.
	path, release, err = s.daemonPath(pin)
	if err != nil {
		t.Fatal(err)
	}
	defer release()
	if path != pin {
		t.Fatal("deferred launch followed current")
	}
	if err := s.verifyRetained(old); err != nil {
		t.Fatal(err)
	}
}

func TestMacDowngradeRequiresVerifiedUnambiguousConfirmation(t *testing.T) {
	s := testMacStore(t)
	old := installMacBuild(t, s, "0.2.9", "1", "original")
	newer := installMacBuild(t, s, "0.2.10", "1", "newer")
	for _, answer := range []string{"", "y\n", "no\n", "yes"} {
		var output bytes.Buffer
		if err := s.downgrade([]string{old.version}, strings.NewReader(answer), &output); err == nil {
			t.Fatal("accepted", answer)
		}
		for _, v := range []string{old.version, newer.version, old.digest} {
			if !strings.Contains(output.String(), v) {
				t.Fatal("missing confirmation details", output.String())
			}
		}
		requireMacDefault(t, s, newer)
	}
	var list bytes.Buffer
	if err := s.downgrade([]string{"--list"}, strings.NewReader(""), &list); err != nil || !strings.Contains(list.String(), old.digest) || strings.Contains(list.String(), newer.digest) {
		t.Fatal(err, list.String())
	}
	alternative := installMacBuild(t, s, old.version, "1", "rebuild")
	var output bytes.Buffer
	if err := s.downgrade([]string{old.version}, strings.NewReader("yes\n"), &output); err == nil || !strings.Contains(output.String(), alternative.digest) {
		t.Fatal("ambiguous target", err, output.String())
	}
	if err := s.downgrade([]string{old.version, old.digest}, strings.NewReader("yes\n"), io.Discard); err != nil {
		t.Fatal(err)
	}
	requireMacDefault(t, s, old)
	if got, err := s.resolve(newer, "1", ""); err != nil || got != (macBuild{}) {
		t.Fatal("probe should require fresh approval", got, err)
	}
	requireMacDefault(t, s, old)
	if err := s.verifyRetained(newer); err != nil {
		t.Fatal(err)
	}
}

func TestMacDowngradeRechecksAfterPrompt(t *testing.T) {
	s := testMacStore(t)
	old := installMacBuild(t, s, "0.2.9", "1", "original")
	installMacBuild(t, s, "0.2.10", "1", "newer")
	r, w := io.Pipe()
	answer, write := io.Pipe()
	result := make(chan error, 1)
	go func() { result <- s.downgrade([]string{old.version}, answer, w); w.Close() }()
	buf := make([]byte, 512)
	if _, err := r.Read(buf); err != nil {
		t.Fatal(err)
	}
	latest := installMacBuild(t, s, "0.2.11", "1", "latest")
	if _, err := io.WriteString(write, "yes\n"); err != nil {
		t.Fatal(err)
	}
	write.Close()
	if err := <-result; err == nil || !strings.Contains(err.Error(), "changed") {
		t.Fatal("accepted stale confirmation", err)
	}
	requireMacDefault(t, s, latest)
}

func TestMacInstallRejectsUntrustedOrMismatchedBytes(t *testing.T) {
	s := testMacStore(t)
	old := installMacBuild(t, s, "0.2.9", "1", "original")
	newer, path := stageMacBuild(t, s, "0.2.10", "1", "new")
	if _, err := s.resolve(old, "1", path); err == nil {
		t.Fatal("accepted wrong upload")
	}
	if err := os.WriteFile(path, []byte("untrusted"), 0700); err != nil {
		t.Fatal(err)
	}
	if _, err := s.resolve(newer, "1", path); err == nil {
		t.Fatal("accepted untrusted upload")
	}
	requireMacDefault(t, s, old)
	if err := os.WriteFile(s.path("current"), []byte("untrusted"), 0700); err != nil {
		t.Fatal(err)
	}
	if _, err := s.resolve(newer, "1", ""); err == nil {
		t.Fatal("accepted untrusted default")
	}
}

func TestNewerRunningServerCannotBeDowngraded(t *testing.T) {
	for _, policy := range []string{serverUpdatePolicyAlways, serverUpdatePolicyForce, serverUpdatePolicyPrompt} {
		status := runningServerStatus{version: "50.0.0"}
		if got, err := prepareRunningServerReplacement("work", status, policy, false); got != nil || err != nil {
			t.Fatal(policy, got, err)
		}
		if keep, err := keepRespondingServerBeforeReplacement(status, pidRecord{}, &ensureServerReplacement{legacyHandoff: true}, policy); !keep || err != nil {
			t.Fatal(policy, keep, err)
		}
	}
}

func TestMacRepairRequiresVerifiedUpload(t *testing.T) {
	for _, damage := range []string{"mode", "signature", "archive"} {
		t.Run(damage, func(t *testing.T) {
			s := testMacStore(t)
			old := installMacBuild(t, s, "0.2.310", "1", "original")
			damaged := s.path("current")
			if damage == "archive" {
				damaged = s.archive(old)
			}
			if damage == "mode" {
				if err := os.Chmod(damaged, 0600); err != nil {
					t.Fatal(err)
				}
			} else if err := os.WriteFile(damaged, []byte("damaged"), 0700); err != nil {
				t.Fatal(err)
			}
			if got, err := s.resolve(old, "1", ""); err == nil && got != (macBuild{}) {
				t.Fatal("untrusted probe succeeded")
			}
			_, wrong := stageMacBuild(t, s, "0.2.9", "1", "wrong")
			if _, err := s.resolve(old, "1", wrong); err == nil {
				t.Fatal("mismatched repair succeeded")
			}
			upload := filepath.Join(s.root, "replacement")
			if err := os.WriteFile(upload, []byte("trusted 0.2.310 1 original"), 0700); err != nil {
				t.Fatal(err)
			}
			if got, err := s.resolve(old, "1", upload); err != nil || got != old {
				t.Fatal(got, err)
			}
			requireMacDefault(t, s, old)
			if err := s.verifyRetained(old); err != nil {
				t.Fatal(err)
			}
		})
	}
}

func TestMacLauncherSerializesPreviewWithFirstPromotion(t *testing.T) {
	s := testMacStore(t)
	launcher := filepath.Join(t.TempDir(), "local bin", "monkeymux")
	preview := s.path("0.2.9")
	if err := os.MkdirAll(filepath.Dir(preview), 0700); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(preview, []byte("preview"), 0700); err != nil {
		t.Fatal(err)
	}
	requireTarget := func(want string) {
		t.Helper()
		if target, err := os.Readlink(launcher); err != nil || target != want {
			t.Fatalf("launcher %q, %v; want %q", target, err, want)
		}
	}
	// A preview may arrive before a signed build has created current/.
	if err := os.Remove(filepath.Dir(s.path("current"))); err != nil {
		t.Fatal(err)
	}
	if err := s.updateMacLauncher(launcher, preview); err != nil {
		t.Fatal(err)
	}
	requireTarget(preview)
	if err := os.MkdirAll(filepath.Dir(s.path("current")), 0700); err != nil {
		t.Fatal(err)
	}
	build, source := stageMacBuild(t, s, "0.2.10", "1", "signed")
	if err := s.retain(source, build); err != nil {
		t.Fatal(err)
	}

	// A preview that starts before promotion must decide after the lock
	// is released, even if the signed installer disconnects after rename.
	unlock, err := s.lock(unix.LOCK_EX)
	if err != nil {
		t.Fatal(err)
	}
	defer unlock()
	done := make(chan error, 1)
	go func() { done <- s.updateMacLauncher(launcher, preview) }()
	select {
	case err := <-done:
		t.Fatalf("preview escaped promotion lock: %v", err)
	case <-time.After(40 * time.Millisecond):
	}
	if err := s.promote(build); err != nil {
		t.Fatal(err)
	}
	unlock()
	select {
	case err := <-done:
		if err != nil {
			t.Fatal(err)
		}
	case <-time.After(3 * time.Second):
		t.Fatal("preview never finished")
	}
	requireTarget(s.path("current"))
	for _, exe := range []string{s.archive(build), preview} {
		if err := s.updateMacLauncher(launcher, exe); err != nil {
			t.Fatal(err)
		}
		requireTarget(s.path("current"))
	}
}

func TestMacLauncherPreservesCustomTargets(t *testing.T) {
	s := testMacStore(t)
	build := installMacBuild(t, s, "0.2.10", "1", "signed")
	dir := t.TempDir()
	launcher := filepath.Join(dir, "monkeymux")
	if err := os.WriteFile(launcher, []byte("custom"), 0700); err != nil {
		t.Fatal(err)
	}
	if err := s.updateMacLauncher(launcher, s.archive(build)); err != nil {
		t.Fatal(err)
	}
	if data, err := os.ReadFile(launcher); err != nil || string(data) != "custom" {
		t.Fatalf("custom launcher changed: %v", err)
	}
	customLink := filepath.Join(dir, "custom-link")
	target := s.root + "-custom/monkeymux"
	if err := os.Symlink(target, customLink); err != nil {
		t.Fatal(err)
	}
	if err := s.updateMacLauncher(customLink, s.archive(build)); err != nil {
		t.Fatal(err)
	}
	if got, err := os.Readlink(customLink); err != nil || got != target {
		t.Fatalf("custom target changed: %q %v", got, err)
	}
}
