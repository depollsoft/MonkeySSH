package main

import (
	"os"
	"path/filepath"
	"testing"
)

func TestAppImageReplacementIsAtomicAndRefusesStaleLaunchers(t *testing.T) {
	dir := t.TempDir()
	file := filepath.Join(dir, "MonkeySSH.AppImage")
	exe := filepath.Join(dir, "usr/lib/monkeyssh/monkeyssh-update")
	if err := os.WriteFile(file, []byte("not an AppImage"), 0755); err != nil {
		t.Fatal(err)
	}
	if _, err := appImage(exe, dir, file); err == nil {
		t.Fatal("accepted arbitrary target")
	}
	if err := os.WriteFile(file, []byte("12345678AI\x02old"), 0755); err != nil {
		t.Fatal(err)
	}
	i, err := appImage(exe, dir, file)
	if err != nil {
		t.Fatal(err)
	}
	old, err := os.Open(file)
	if err != nil {
		t.Fatal(err)
	}
	defer old.Close()
	u := &update{tag: "v2.0.0", file: filepath.Join(dir, "new")}
	if err := os.WriteFile(u.file, []byte("12345678AI\x02new"), 0600); err != nil {
		t.Fatal(err)
	}
	if err := i.install(u); err != nil {
		t.Fatal(err)
	}
	b, err := os.ReadFile(file)
	if err != nil || string(b) != "12345678AI\x02new" {
		t.Fatalf("new payload: %q %v", b, err)
	}
	buf := make([]byte, 3)
	if _, err := old.ReadAt(buf, 11); err != nil || string(buf) != "old" {
		t.Fatal("old mount interrupted")
	}
	if err := os.WriteFile(u.file, []byte("another"), 0600); err != nil {
		t.Fatal(err)
	}
	if i.install(u) == nil {
		t.Fatal("replaced a different installation")
	}
}
