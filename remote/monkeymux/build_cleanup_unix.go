//go:build darwin || linux

package main

import (
	"debug/buildinfo"
	"fmt"
	"os"
	"path/filepath"
	"runtime"
	"slices"
	"strings"
	"syscall"
	"time"

	"golang.org/x/sys/unix"
)

const buildGracePeriod = 7 * 24 * time.Hour

type installedBuild struct {
	slot, version string
	signed        bool
	file          os.FileInfo
}

type buildIdentity struct{ dev, ino uint64 }

func buildID(info os.FileInfo) buildIdentity {
	st := info.Sys().(*syscall.Stat_t)
	return buildIdentity{uint64(st.Dev), uint64(st.Ino)}
}

// Only operate on the install tree of the executing helper and this
// architecture. No paths from an SSH command or process listing are accepted.
func installedHelper() (buildStore, string, bool) {
	home, err := os.UserHomeDir()
	if err != nil {
		return buildStore{}, "", false
	}
	exe, err := helperExecutable()
	if err != nil {
		return buildStore{}, "", false
	}
	s := buildStore{root: filepath.Join(home, ".monkeyssh", "bin", "monkeymux"), platform: runtime.GOOS + "-" + runtime.GOARCH}
	slot := filepath.Base(filepath.Dir(filepath.Dir(exe)))
	if _, _, ok := buildVersion(slot, runtime.GOOS == "darwin"); !ok || exe != s.path(slot) {
		return buildStore{}, "", false
	}
	if actual, err := filepath.EvalSymlinks(exe); err != nil || actual != exe {
		return buildStore{}, "", false
	}
	return s, exe, true
}

func buildVersion(slot string, mac bool) (string, bool, bool) {
	if validHelperVersion(slot) {
		return slot, false, true
	}
	if mac {
		if parts := macBuildName.FindStringSubmatch(slot); parts != nil && validHelperVersion(parts[1]) {
			return parts[1], true, true
		}
	}
	return "", false, false
}

// Never truncate or follow a marker. Keep timestamps off the executable,
// especially when current is another hard link to the same signed build.
func markBuildUsed(exe string) bool {
	marker := filepath.Join(filepath.Dir(exe), ".last-used")
	file, err := os.OpenFile(marker, os.O_CREATE|os.O_WRONLY|unix.O_NOFOLLOW|unix.O_NONBLOCK, 0600)
	if err != nil {
		return false
	}
	defer file.Close()
	info, err := file.Stat()
	if err != nil || !plainBuildMarker(info) {
		return false
	}
	return unix.Futimes(int(file.Fd()), nil) == nil
}

func plainBuildMarker(info os.FileInfo) bool {
	return info.Mode().IsRegular() && info.Size() == 0 && info.Sys().(*syscall.Stat_t).Nlink == 1
}

// Workspace and ACP servers may launch this same binary long after another
// client changes the default. The shared inode lock lasts until process exit.
func holdRunningBuild() func() {
	_, exe, ok := installedHelper()
	if !ok {
		return func() {}
	}
	file, err := os.Open(exe)
	if err != nil {
		return func() {}
	}
	if unix.Flock(int(file.Fd()), unix.LOCK_SH|unix.LOCK_NB) != nil {
		file.Close()
		return func() {}
	}
	markBuildUsed(exe)
	return func() {
		markBuildUsed(exe)
		file.Close()
	}
}

func pruneInstalledBuilds() {
	s, exe, ok := installedHelper()
	if !ok || !markBuildUsed(exe) {
		return
	}
	home, err := os.UserHomeDir()
	if err != nil {
		return
	}
	launcher := filepath.Join(home, ".local", "bin", "monkeymux")
	removed := s.prune(exe, launcher, time.Now(), runningBuilds, isMonkeyMuxBuild)
	fmt.Printf("MONKEYMUX_CLEANUP:%d:0\n", removed)
}

// A directory name alone is not evidence of ownership. Inspect Go metadata
// without executing any old binary or loading its code.
func isMonkeyMuxBuild(file *os.File) bool {
	data, err := buildinfo.Read(file)
	return err == nil && data.Path == "github.com/depollsoft/monkeyssh/remote/monkeymux"
}

func (s buildStore) prune(exe, launcher string, now time.Time, running func() map[buildIdentity]bool, owned func(*os.File) bool) int {
	root, err := os.OpenRoot(s.root)
	if err != nil {
		return 0
	}
	defer root.Close()
	entries, err := os.ReadDir(s.root)
	if err != nil {
		return 0
	}
	selected, err := os.Lstat(exe)
	if err != nil {
		return 0
	}
	target, err := os.Readlink(launcher)
	if err != nil || (target != exe && target != s.path("current")) {
		return 0
	}
	current, err := os.Lstat(target)
	if err != nil || !current.Mode().IsRegular() {
		return 0
	}
	isCurrent := func(_ string, info os.FileInfo) bool { return os.SameFile(info, current) }
	if target == s.path("current") {
		// The signed default is a copy, so find its archive by content.
		digest, err := macDigest(target)
		if err != nil {
			return 0
		}
		isCurrent = func(slot string, _ os.FileInfo) bool { return holdsMacBuild(slot, digest) }
	}
	var builds []installedBuild
	var version string
	mac := strings.HasPrefix(s.platform, "darwin-")
	for _, entry := range entries {
		v, signed, ok := buildVersion(entry.Name(), mac)
		if !ok || !entry.IsDir() || (signed && target != s.path("current")) {
			continue
		}
		dir := filepath.Join(entry.Name(), s.platform)
		platform, err := root.Lstat(dir)
		if err != nil || !platform.IsDir() {
			continue
		}
		info, err := root.Lstat(filepath.Join(dir, "monkeymux"))
		if err != nil || !info.Mode().IsRegular() || info.Mode()&0111 == 0 {
			continue
		}
		if isCurrent(entry.Name(), info) {
			version = v
		}
		builds = append(builds, installedBuild{entry.Name(), v, signed, info})
	}
	if version == "" {
		return 0
	}
	// Reserve two distinct prior releases. Prefer actual rollback targets over
	// ad hoc builds, even if a preview has a higher version number.
	slices.SortFunc(builds, func(a, b installedBuild) int {
		if a.signed != b.signed {
			if a.signed {
				return -1
			}
			return 1
		}
		if helperNewer(a.version, b.version) {
			return -1
		}
		if helperNewer(b.version, a.version) {
			return 1
		}
		return 0
	})
	keep := map[string]bool{}
	var active map[buildIdentity]bool
	cutoff := now.Add(-buildGracePeriod)
	removed := 0
	for _, b := range builds {
		if helperNewer(b.version, version) || os.SameFile(b.file, selected) || isCurrent(b.slot, b.file) {
			continue
		}
		if helperNewer(version, b.version) && len(keep) < 2 && !keep[b.version] {
			// An unrelated executable in a version-shaped directory must
			// not displace a real rollback candidate.
			candidate, err := root.OpenFile(filepath.Join(b.slot, s.platform, "monkeymux"), os.O_RDONLY|unix.O_NOFOLLOW|unix.O_NONBLOCK, 0)
			if err != nil {
				continue
			}
			recognized := owned(candidate)
			candidate.Close()
			if !recognized {
				continue
			}
			keep[b.version] = true
		}
		if keep[b.version] || !b.file.ModTime().Before(cutoff) {
			continue
		}
		if !unusedSince(root, filepath.Join(b.slot, s.platform, ".last-used"), cutoff) {
			continue
		}
		if active == nil {
			active = running()
			if active == nil {
				return 0
			}
		}
		if active[buildID(b.file)] {
			continue
		}
		if s.pruneBuild(root, b, current, launcher, target, cutoff, owned) {
			removed++
		}
	}
	return removed
}

func unusedSince(root *os.Root, marker string, cutoff time.Time) bool {
	used, err := root.Lstat(marker)
	return os.IsNotExist(err) || (err == nil && plainBuildMarker(used) && used.ModTime().Before(cutoff))
}

func (s buildStore) pruneBuild(root *os.Root, b installedBuild, current os.FileInfo, launcher, target string, cutoff time.Time, owned func(*os.File) bool) bool {
	dir := filepath.Join(b.slot, s.platform)
	path := filepath.Join(dir, "monkeymux")
	file, err := root.OpenFile(path, os.O_RDONLY|unix.O_NOFOLLOW|unix.O_NONBLOCK, 0)
	if err != nil {
		return false
	}
	defer file.Close()
	if err = unix.Flock(int(file.Fd()), unix.LOCK_EX|unix.LOCK_NB); err != nil {
		return false
	}
	info, err := file.Stat()
	if err != nil || !os.SameFile(info, b.file) || !info.ModTime().Before(cutoff) || !owned(file) {
		return false
	}

	// Serialize only the final checks and unlink with Mac promotion, startup
	// and downgrade. Never wait on a busy installer or hold it up for lsof.
	if target == s.path("current") {
		release, err := s.lock(unix.LOCK_EX | unix.LOCK_NB)
		if err != nil {
			return false
		}
		defer release()
	}
	if now, err := os.Readlink(launcher); err != nil || now != target {
		return false
	}
	if latest, err := os.Lstat(target); err != nil || !os.SameFile(latest, current) {
		return false
	}
	marker := filepath.Join(dir, ".last-used")
	if !unusedSince(root, marker, cutoff) {
		return false
	}
	if final, err := root.Lstat(path); err != nil || !os.SameFile(final, b.file) {
		return false
	}
	if root.Remove(path) != nil {
		return false
	}
	if used, err := root.Lstat(marker); err == nil && plainBuildMarker(used) && used.ModTime().Before(cutoff) {
		_ = root.Remove(marker)
	}
	// Remove only empty directories. Preserve other platforms and user files.
	_ = root.Remove(dir)
	_ = root.Remove(b.slot)
	return true
}
