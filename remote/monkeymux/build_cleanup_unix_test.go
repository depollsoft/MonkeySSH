//go:build darwin || linux

package main

import (
	"os"
	"path/filepath"
	"testing"
	"time"

	"golang.org/x/sys/unix"
)

func cleanupFixture(t *testing.T, platform string) (buildStore, func(string) string, time.Time) {
	t.Helper()
	store := buildStore{root: t.TempDir(), platform: platform}
	now := time.Now()
	old := now.Add(-30 * 24 * time.Hour)
	write := func(slot string) string {
		path := store.path(slot)
		if err := os.MkdirAll(filepath.Dir(path), 0700); err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(path, []byte("test helper"), 0700); err != nil {
			t.Fatal(err)
		}
		if err := os.Chtimes(path, old, old); err != nil {
			t.Fatal(err)
		}
		return path
	}
	return store, write, now
}

func fixtureLauncher(t *testing.T, target string) string {
	t.Helper()
	path := filepath.Join(t.TempDir(), "monkeymux")
	if err := os.Symlink(target, path); err != nil {
		t.Fatal(err)
	}
	return path
}

func checkBuild(t *testing.T, path string, want bool) {
	t.Helper()
	_, err := os.Lstat(path)
	if want && err != nil || !want && !os.IsNotExist(err) {
		t.Fatalf("%s present = %v, want %v", path, err == nil, want)
	}
}

func noLiveBuilds() map[buildIdentity]bool { return map[buildIdentity]bool{} }
func fixtureBuild(*os.File) bool           { return true }

func TestCleanupProtectsRollbackRecentAndLiveHelpers(t *testing.T) {
	s, write, now := cleanupFixture(t, "linux-amd64")
	current := write("0.1.11")
	keep := []string{current, write("0.1.10"), write("0.1.9"), write("0.1.100"), write("notes")}
	selected := write("0.1.8")
	if !markBuildUsed(selected) {
		t.Fatal("could not mark selected build")
	}
	recent := write("0.1.7")
	boundary := now.Add(-buildGracePeriod)
	if err := os.Chtimes(recent, boundary, boundary); err != nil {
		t.Fatal(err)
	}
	used := write("0.1.6")
	if !markBuildUsed(used) {
		t.Fatal("could not record use")
	}
	locked := write("0.1.5")
	file, err := os.Open(locked)
	if err != nil {
		t.Fatal(err)
	}
	defer file.Close()
	if err := unix.Flock(int(file.Fd()), unix.LOCK_SH); err != nil {
		t.Fatal(err)
	}
	legacy := write("0.1.4")
	info, err := os.Stat(legacy)
	if err != nil {
		t.Fatal(err)
	}
	live := func() map[buildIdentity]bool { return map[buildIdentity]bool{buildID(info): true} }
	expired := write("0.1.3")
	marker := filepath.Join(filepath.Dir(expired), ".last-used")
	if !markBuildUsed(expired) {
		t.Fatal("could not create marker")
	}
	old := now.Add(-buildGracePeriod - time.Hour)
	if err := os.Chtimes(marker, old, old); err != nil {
		t.Fatal(err)
	}
	extra := filepath.Join(filepath.Dir(expired), "mine")
	if err := os.WriteFile(extra, []byte("preserve"), 0600); err != nil {
		t.Fatal(err)
	}
	if got := s.prune(current, fixtureLauncher(t, current), now, live, fixtureBuild); got != 1 {
		t.Fatalf("removed %d, want 1", got)
	}
	for _, path := range append(keep, selected, recent, used, locked, legacy, extra) {
		checkBuild(t, path, true)
	}
	checkBuild(t, expired, false)
	checkBuild(t, marker, false)
	if err := file.Close(); err != nil {
		t.Fatal(err)
	}
	if got := s.prune(current, fixtureLauncher(t, current), now, noLiveBuilds, fixtureBuild); got != 2 {
		t.Fatal(got)
	}
	checkBuild(t, legacy, false)
	checkBuild(t, locked, false)
	checkBuild(t, filepath.Dir(filepath.Dir(locked)), false)
}

func TestCleanupSkipsUnrecognizedLinkedAndUncertainFiles(t *testing.T) {
	s, write, now := cleanupFixture(t, "linux-arm64")
	current := write("0.1.10")
	write("0.1.9")
	write("0.1.8")
	outside := write("other")
	unknown := write("0.1.1")
	linked := write("0.1.2")
	if err := os.Remove(linked); err != nil {
		t.Fatal(err)
	}
	if err := os.Symlink(outside, linked); err != nil {
		t.Fatal(err)
	}
	withMarker := write("0.1.3")
	marker := filepath.Join(filepath.Dir(withMarker), ".last-used")
	if err := os.Symlink(outside, marker); err != nil {
		t.Fatal(err)
	}
	if markBuildUsed(withMarker) {
		t.Fatal("followed linked marker")
	}
	if err := os.Symlink(filepath.Dir(filepath.Dir(outside)), filepath.Join(s.root, "0.1.4")); err != nil {
		t.Fatal(err)
	}
	if err := os.Mkdir(filepath.Join(s.root, "0.1.5"), 0700); err != nil {
		t.Fatal(err)
	}
	if err := os.Symlink(filepath.Dir(outside), filepath.Dir(s.path("0.1.5"))); err != nil {
		t.Fatal(err)
	}
	if got := s.prune(current, fixtureLauncher(t, current), now, func() map[buildIdentity]bool { return nil }, fixtureBuild); got != 0 {
		t.Fatal("pruned without process information")
	}
	if got := s.prune(current, fixtureLauncher(t, current), now, noLiveBuilds, isMonkeyMuxBuild); got != 0 {
		t.Fatal("removed unrecognized binary")
	}
	if got := s.prune(current, fixtureLauncher(t, current), now, noLiveBuilds, fixtureBuild); got != 1 {
		t.Fatal(got)
	}
	for _, path := range []string{outside, linked, withMarker, marker} {
		checkBuild(t, path, true)
	}
	checkBuild(t, unknown, false)
}

func TestCleanupKeepsSignedRollbackVersionsAndSkipsBusyMac(t *testing.T) {
	s := testMacStore(t)
	old := installMacBuild(t, s, "0.2.1", "1", "old")
	prev2 := installMacBuild(t, s, "0.2.2", "1", "two")
	prev := installMacBuild(t, s, "0.2.3", "1", "three")
	rebuild := installMacBuild(t, s, "0.2.3", "1", "rebuild")
	current := installMacBuild(t, s, "0.2.10", "1", "newest")
	signed := s.archive(current)
	active := s.path("current")
	now := time.Now().Add(30 * 24 * time.Hour)
	preview := s.path("0.2.9")
	if err := os.MkdirAll(filepath.Dir(preview), 0700); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(preview, []byte("preview"), 0700); err != nil {
		t.Fatal(err)
	}
	release, err := s.lock(unix.LOCK_SH)
	if err != nil {
		t.Fatal(err)
	}
	if got := s.prune(signed, fixtureLauncher(t, active), now, noLiveBuilds, fixtureBuild); got != 0 {
		t.Fatal(got)
	}
	release()
	if got := s.prune(signed, fixtureLauncher(t, active), now, noLiveBuilds, fixtureBuild); got != 2 {
		t.Fatal(got)
	}
	checkBuild(t, s.archive(old), false)
	checkBuild(t, preview, false)
	for _, b := range []macBuild{current, prev, prev2, rebuild} {
		checkBuild(t, s.archive(b), true)
	}
	requireMacDefault(t, s, current)
}

func TestCleanupRechecksLauncherAfterScan(t *testing.T) {
	s, write, now := cleanupFixture(t, "linux-arm64")
	current := write("0.1.10")
	write("0.1.9")
	write("0.1.8")
	previous := write("0.1.7")
	link := fixtureLauncher(t, current)
	changed := func() map[buildIdentity]bool {
		if err := os.Remove(link); err != nil {
			t.Fatal(err)
		}
		if err := os.Symlink(previous, link); err != nil {
			t.Fatal(err)
		}
		return noLiveBuilds()
	}
	if got := s.prune(current, link, now, changed, fixtureBuild); got != 0 {
		t.Fatal("pruned after launcher changed")
	}
	checkBuild(t, previous, true)
	if got := s.prune(current, link, now, noLiveBuilds, fixtureBuild); got != 0 {
		t.Fatal("pruned with a different launcher")
	}
}
