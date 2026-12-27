package main

import (
	"crypto/sha256"
	"errors"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"time"
	"unsafe"

	"golang.org/x/sys/windows"
)

type installation struct {
	suffix, staging, dir string
	parent               windows.Handle
}

func detectInstall() (installation, error) {
	exe, err := os.Executable()
	if err != nil {
		return installation{}, err
	}
	cache, err := os.UserCacheDir()
	if err != nil {
		return installation{}, err
	}
	dir := filepath.Dir(exe)
	key := sha256.Sum256([]byte(strings.ToLower(dir)))
	cache = filepath.Join(cache, "MonkeySSH", "updates", fmt.Sprintf("%x", key[:12]))
	if err = os.MkdirAll(cache, 0700); err != nil {
		return installation{}, err
	}
	parent, err := windows.OpenProcess(windows.SYNCHRONIZE, false, uint32(os.Getppid()))
	if err != nil {
		return installation{}, err
	}
	return installation{"windows-x64-setup.exe", cache, dir, parent}, nil
}

// In addition to the exact GitHub workflow signature, require a trusted
// Windows signature before executing an installer.
func authenticode(file string) error {
	name, err := windows.UTF16PtrFromString(file)
	if err != nil {
		return err
	}
	info := windows.WinTrustFileInfo{Size: uint32(unsafe.Sizeof(windows.WinTrustFileInfo{})), FilePath: name}
	data := windows.WinTrustData{
		Size:                            uint32(unsafe.Sizeof(windows.WinTrustData{})),
		UIChoice:                        windows.WTD_UI_NONE,
		UnionChoice:                     windows.WTD_CHOICE_FILE,
		FileOrCatalogOrBlobOrSgnrOrCert: unsafe.Pointer(&info),
		StateAction:                     windows.WTD_STATEACTION_VERIFY,
	}
	err = windows.WinVerifyTrustEx(windows.InvalidHWND, &windows.WINTRUST_ACTION_GENERIC_VERIFY_V2, &data)
	data.StateAction = windows.WTD_STATEACTION_CLOSE
	windows.WinVerifyTrustEx(windows.InvalidHWND, &windows.WINTRUST_ACTION_GENERIC_VERIFY_V2, &data)
	return err
}

func (i installation) install(u *update) error {
	if err := authenticode(u.file); err != nil {
		return err
	}
	// A single watcher per installation, even with several app windows.
	key := sha256.Sum256([]byte(i.staging))
	name, err := windows.UTF16PtrFromString(fmt.Sprintf("Local\\MonkeySSH.Update.%x", key[:12]))
	if err != nil {
		return err
	}
	lock, err := windows.CreateMutex(nil, false, name)
	if errors.Is(err, windows.ERROR_ALREADY_EXISTS) {
		report("windows", u.tag)
		return nil
	}
	if err != nil {
		return err
	}
	defer windows.CloseHandle(lock)
	report("windows", u.tag)
	os.Stdout.Close()
	if _, err = windows.WaitForSingleObject(i.parent, windows.INFINITE); err != nil {
		return err
	}
	// A second process may still have live SSH sessions. The installer
	// checks this same mutex again to cover a concurrent launch.
	running, _ := windows.UTF16PtrFromString("Local\\DepollSoft.MonkeySSH")
	for {
		h, err := windows.OpenMutex(windows.SYNCHRONIZE, false, running)
		if errors.Is(err, windows.ERROR_FILE_NOT_FOUND) {
			break
		}
		if err != nil {
			return err
		}
		windows.CloseHandle(h)
		time.Sleep(3 * time.Second)
	}
	// A manual upgrade or uninstall while waiting supersedes this download.
	data, err := os.ReadFile(filepath.Join(i.dir, "data", "desktop-version"))
	if err != nil || string(data) != current || !u.unchanged() {
		return errInvalid
	}
	args := []string{"/SP-", "/VERYSILENT", "/SUPPRESSMSGBOXES", "/NORESTART", "/NOCLOSEAPPLICATIONS", "/NORESTARTAPPLICATIONS", "/CURRENTUSER", "/DIR=" + i.dir}
	if _, err = os.Stat(filepath.Join(i.dir, "data", "installed")); os.IsNotExist(err) {
		args = append(args, "/PORTABLE=1", "/NOICONS")
	} else if err != nil {
		return err
	}
	// Start and exit so Setup can replace this helper too. Retain at most
	// one installer in the per-installation cache.
	setup := filepath.Join(i.staging, "setup.exe")
	if err = os.Rename(u.file, setup); err != nil {
		return err
	}
	cmd := exec.Command(setup, args...)
	cmd.Dir = i.staging
	return cmd.Start()
}
