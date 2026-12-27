package main

import (
	"bufio"
	"bytes"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"

	"golang.org/x/sys/unix"
)

type installation struct {
	suffix, staging, image string
	original               os.FileInfo
}

func detectInstall() (installation, error) {
	exe, err := os.Executable()
	if err != nil {
		return installation{}, err
	}
	if exe == "/usr/lib/monkeyssh/monkeyssh-update" {
		cache, err := os.UserCacheDir()
		if err != nil {
			return installation{}, err
		}
		if err := os.MkdirAll(cache, 0700); err != nil {
			return installation{}, err
		}
		return installation{suffix: "linux-amd64.deb", staging: cache}, nil
	}
	return appImage(exe, os.Getenv("APPDIR"), os.Getenv("APPIMAGE"))
}

func appImage(exe, dir, image string) (installation, error) {
	if !filepath.IsAbs(dir) || !filepath.IsAbs(image) || exe != filepath.Join(dir, "usr/lib/monkeyssh/monkeyssh-update") {
		return installation{}, errInvalid
	}
	info, err := os.Lstat(image)
	if err != nil || !info.Mode().IsRegular() {
		return installation{}, errInvalid
	}
	f, err := os.Open(image)
	if err != nil {
		return installation{}, err
	}
	defer f.Close()
	var magic [3]byte
	if _, err = f.ReadAt(magic[:], 8); err != nil || !bytes.Equal(magic[:], []byte{'A', 'I', 2}) {
		return installation{}, errInvalid
	}
	return installation{suffix: "linux-x64.AppImage", staging: filepath.Dir(image), image: image, original: info}, nil
}

func (i installation) install(u *update) error {
	if i.image != "" {
		// Use the same filesystem and replace the directory entry in one
		// operation. The running mount keeps its existing file descriptor.
		f, err := os.Open(i.image)
		if err != nil {
			return err
		}
		defer f.Close()
		if err = unix.Flock(int(f.Fd()), unix.LOCK_EX|unix.LOCK_NB); err != nil {
			return err
		}
		now, err := os.Lstat(i.image)
		if err != nil || !os.SameFile(now, i.original) || !u.unchanged() {
			return errInvalid
		}
		if err = os.Chmod(u.file, 0755); err != nil {
			return err
		}
		if err = os.Rename(u.file, i.image); err != nil {
			return err
		}
		report("updated", u.tag)
		return nil
	}
	// The package manager owns /usr. Only request its authorization in
	// response to an explicit Install click. EOF on app exit cancels.
	report("debian", u.tag)
	command, err := bufio.NewReader(os.Stdin).ReadString('\n')
	if err != nil || command != "install\n" {
		return nil
	}
	if !u.unchanged() {
		return errInvalid
	}
	cmd := exec.Command("/usr/bin/pkexec", "--disable-internal-agent", "/usr/bin/dpkg", "--refuse-downgrade", "--install", u.file)
	if err := cmd.Run(); err != nil {
		return fmt.Errorf("package installation: %w", err)
	}
	report("updated", u.tag)
	return nil
}
