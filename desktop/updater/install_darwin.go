package main

import (
	"errors"
	"os"
	"os/exec"
	"path/filepath"
	"strconv"
	"strings"

	"golang.org/x/sys/unix"
)

const directBundle = "MonkeySSH Direct.app"

// The App Store and direct releases must never replace each other.
const macRequirement = `identifier "xyz.depollsoft.monkeyssh.direct" and anchor apple generic and certificate 1[field.1.2.840.113635.100.6.2.6] exists and certificate leaf[field.1.2.840.113635.100.6.1.13] exists and certificate leaf[subject.OU] = "43AWMS3YJX"`

type installation struct {
	suffix, staging, app string
	original             os.FileInfo
	queue                int
}

func detectInstall() (installation, error) {
	exe, err := os.Executable()
	if err != nil {
		return installation{}, err
	}
	app := filepath.Dir(filepath.Dir(filepath.Dir(exe)))
	if filepath.Ext(app) != ".app" || exe != filepath.Join(app, "Contents", "Helpers", "monkeyssh-update") {
		return installation{}, errInvalid
	}
	original, err := os.Lstat(app)
	if err != nil || !original.IsDir() {
		return installation{}, errInvalid
	}
	parent, err := strconv.Atoi(os.Getenv("MONKEYSSH_APP_PID"))
	if err != nil || parent <= 1 {
		return installation{}, errInvalid
	}
	// Register before downloading so an ordinary quit during verification
	// is remembered. A detached helper's own parent may already be launchd.
	q, err := unix.Kqueue()
	if err != nil {
		return installation{}, err
	}
	unix.CloseOnExec(q)
	var event unix.Kevent_t
	unix.SetKevent(&event, parent, unix.EVFILT_PROC, unix.EV_ADD|unix.EV_ONESHOT)
	event.Fflags = unix.NOTE_EXIT
	if _, err = unix.Kevent(q, []unix.Kevent_t{event}, nil, nil); err != nil {
		unix.Close(q)
		return installation{}, err
	}
	return installation{"macos-universal.dmg", filepath.Dir(app), app, original, q}, nil
}

func checkMacApp(app, version string) error {
	info, err := os.Lstat(app)
	if err != nil || !info.IsDir() {
		return errInvalid
	}
	if err = exec.Command("/usr/bin/codesign", "--verify", "--strict", "--deep", "-R="+macRequirement, app).Run(); err != nil {
		return err
	}
	value, err := exec.Command("/usr/bin/plutil", "-extract", "CFBundleShortVersionString", "raw", "-o", "-", filepath.Join(app, "Contents", "Info.plist")).Output()
	if err != nil || strings.TrimSpace(string(value)) != version {
		return errInvalid
	}
	return nil
}

func copyMacApp(dmg, dest string) error {
	// Mount outside staging. Cleanup must never recurse into a mounted volume.
	mount, err := os.MkdirTemp("", "monkeyssh-mount-")
	if err != nil {
		return err
	}
	defer os.Remove(mount)
	if err = exec.Command("/usr/bin/hdiutil", "attach", "-readonly", "-nobrowse", "-noautoopen", "-mountpoint", mount, dmg).Run(); err != nil {
		return err
	}
	defer exec.Command("/usr/bin/hdiutil", "detach", mount).Run()
	return exec.Command("/usr/bin/ditto", filepath.Join(mount, directBundle), dest).Run()
}

func (i installation) install(u *update) error {
	defer unix.Close(i.queue)
	if err := checkMacApp(i.app, current); err != nil {
		return err
	}
	candidate := filepath.Join(filepath.Dir(u.file), directBundle)
	version := strings.TrimPrefix(u.tag, "v")
	if err := copyMacApp(u.file, candidate); err != nil {
		return err
	}
	if err := checkMacApp(candidate, version); err != nil {
		return err
	}
	if err := exec.Command("/usr/sbin/spctl", "--assess", "--type", "execute", candidate).Run(); err != nil {
		return err
	}
	report("macos", u.tag)
	os.Stdout.Close()
	for {
		var events [1]unix.Kevent_t
		n, err := unix.Kevent(i.queue, nil, events[:], nil)
		if errors.Is(err, unix.EINTR) {
			continue
		}
		if err != nil {
			return err
		}
		if n != 1 || events[0].Flags&unix.EV_ERROR != 0 || events[0].Fflags&unix.NOTE_EXIT == 0 {
			return errInvalid
		}
		break
	}
	// A manual upgrade, move or removal wins over this download. Check
	// both bundles again after waiting and exchange them on one filesystem.
	now, err := os.Lstat(i.app)
	if err != nil || !os.SameFile(now, i.original) {
		return errInvalid
	}
	if err = checkMacApp(i.app, current); err != nil {
		return err
	}
	if err = checkMacApp(candidate, version); err != nil {
		return err
	}
	return unix.RenamexNp(candidate, i.app, unix.RENAME_SWAP)
}
