// Command monkeyssh-update checks one stable download from the public release
// workflow. Its CLI deliberately takes no URLs, paths or command strings.
package main

import (
	"bytes"
	"context"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"net/url"
	"os"
	"path"
	"path/filepath"
	"regexp"
	"strings"
	"time"

	"github.com/sigstore/sigstore-go/pkg/bundle"
	"github.com/sigstore/sigstore-go/pkg/root"
	"github.com/sigstore/sigstore-go/pkg/verify"
	"golang.org/x/mod/semver"
)

const (
	repository  = "depollsoft/MonkeySSH"
	latestURL   = "https://api.github.com/repos/" + repository + "/releases/latest"
	downloads   = "https://github.com/" + repository + "/releases/download/"
	signature   = "desktop.sigstore.jsonl"
	maxPackage  = 256 << 20
	maxMetadata = 2 << 20
)

// Set by the desktop release build. An unstamped development build cannot update.
var current string
var stable = regexp.MustCompile("^v?(0|[1-9][0-9]{0,8})[.](0|[1-9][0-9]{0,8})[.](0|[1-9][0-9]{0,8})$")
var errInvalid = errors.New("invalid release")

type release struct {
	Tag        string `json:"tag_name"`
	Draft      bool
	Prerelease bool
	Assets     []struct {
		Name string
		Size int64
	}
}

// A Mac-only release must be able to update its attestation without
// invalidating the Windows and Linux downloads for the same tag.
func proofName(suffix string) string {
	if suffix == "macos-universal.dmg" {
		return "macos.sigstore.jsonl"
	}
	return signature
}

func (r release) filename(suffix string) string {
	return "MonkeySSH-" + strings.TrimPrefix(r.Tag, "v") + "-" + suffix
}

func (r release) available(installed, suffix string) (bool, error) {
	if r.Prerelease || r.Draft || !stable.MatchString(r.Tag) || !stable.MatchString(installed) {
		return false, errInvalid
	}
	if semver.Compare("v"+strings.TrimPrefix(r.Tag, "v"), "v"+strings.TrimPrefix(installed, "v")) <= 0 {
		return false, nil
	}
	var pkg, proof bool
	for _, a := range r.Assets {
		if a.Name == r.filename(suffix) && a.Size > 0 && a.Size <= maxPackage {
			pkg = true
		}
		if a.Name == proofName(suffix) && a.Size > 0 && a.Size <= maxMetadata {
			proof = true
		}
	}
	// A release is visible while its jobs are still signing and uploading.
	if !pkg || !proof {
		return false, errInvalid
	}
	return true, nil
}

func safeURL(u *url.URL) bool {
	if u.Scheme != "https" || u.User != nil || u.Port() != "" {
		return false
	}
	switch u.Hostname() {
	case "github.com", "api.github.com", "release-assets.githubusercontent.com", "objects.githubusercontent.com":
		return true
	}
	return false
}

var client = &http.Client{
	Timeout: 4 * time.Minute,
	CheckRedirect: func(req *http.Request, via []*http.Request) error {
		if len(via) > 4 || !safeURL(req.URL) {
			return errInvalid
		}
		return nil
	},
}

func fetch(ctx context.Context, endpoint string, limit int64, dst io.Writer) error {
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, endpoint, nil)
	if err != nil || !safeURL(req.URL) {
		return errInvalid
	}
	req.Header.Set("User-Agent", "MonkeySSH-Desktop-Updater")
	res, err := client.Do(req)
	if err != nil {
		return err
	}
	defer res.Body.Close()
	if res.StatusCode != http.StatusOK || res.ContentLength > limit {
		return errInvalid
	}
	n, err := io.Copy(dst, io.LimitReader(res.Body, limit+1))
	if err != nil {
		return err
	}
	if n == 0 || n > limit {
		return errInvalid
	}
	return nil
}

func verifyArtifact(proof []byte, tag, filename string, digest []byte) error {
	var b bundle.Bundle
	if err := b.UnmarshalJSON(proof); err != nil {
		return err
	}
	trust, err := root.FetchTrustedRoot()
	if err != nil {
		return err
	}
	v, err := verify.NewVerifier(trust, verify.WithTransparencyLog(1),
		verify.WithObserverTimestamps(1), verify.WithSignedCertificateTimestamps(1))
	if err != nil {
		return err
	}
	return verifyRelease(v, &b, tag, filename, digest)
}

func verifyRelease(v *verify.Verifier, b verify.SignedEntity, tag, filename string, digest []byte) error {
	identity, err := verify.NewShortCertificateIdentity("https://token.actions.githubusercontent.com", "",
		"https://github.com/"+repository+"/.github/workflows/release.yml@refs/tags/"+tag, "")
	if err != nil {
		return err
	}
	result, err := v.Verify(b, verify.NewPolicy(verify.WithArtifactDigest("sha256", digest), verify.WithCertificateIdentity(identity)))
	if err != nil {
		return err
	}
	// One attestation covers multiple files. Bind the digest to the requested
	// package too, so another valid download from this tag cannot replace it.
	if stmt := result.Statement; stmt != nil && stmt.GetPredicateType() == "https://slsa.dev/provenance/v1" {
		for _, sub := range stmt.GetSubject() {
			if path.Base(sub.GetName()) == filename && sub.GetDigest()["sha256"] == hex.EncodeToString(digest) {
				return nil
			}
		}
	}
	return errInvalid
}

type update struct {
	tag, file string
	digest    []byte
}

// The user may keep the app open for days between verification and installation.
func (u *update) unchanged() bool {
	info, err := os.Lstat(u.file)
	if err != nil || !info.Mode().IsRegular() {
		return false
	}
	f, err := os.Open(u.file)
	if err != nil {
		return false
	}
	defer f.Close()
	h := sha256.New()
	_, err = io.Copy(h, io.LimitReader(f, maxPackage+1))
	return err == nil && bytes.Equal(h.Sum(nil), u.digest)
}

// Stage in a new private directory. No partial or unverified file can be
// launched, even after an interrupted download.
func stage(ctx context.Context, dir string, r release, suffix string) (*update, error) {
	base := downloads + r.Tag + "/"
	var proof strings.Builder
	if err := fetch(ctx, base+proofName(suffix), maxMetadata, &proof); err != nil {
		return nil, err
	}
	name := r.filename(suffix)
	file := filepath.Join(dir, name)
	out, err := os.OpenFile(file, os.O_CREATE|os.O_EXCL|os.O_WRONLY, 0600)
	if err != nil {
		return nil, err
	}
	h := sha256.New()
	err = fetch(ctx, base+name, maxPackage, io.MultiWriter(out, h))
	closeErr := out.Close()
	if err != nil {
		return nil, err
	}
	if closeErr != nil {
		return nil, closeErr
	}
	digest := h.Sum(nil)
	if err := verifyArtifact([]byte(proof.String()), r.Tag, name, digest); err != nil {
		return nil, err
	}
	return &update{r.Tag, file, digest}, nil
}

func report(state, tag string) {
	fmt.Println(state, strings.TrimPrefix(tag, "v"))
}

func run() error {
	if !stable.MatchString(current) || len(os.Args) != 1 {
		return errInvalid
	}
	target, err := detectInstall()
	if err != nil {
		return err
	}
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Minute)
	defer cancel()
	var metadata strings.Builder
	if err = fetch(ctx, latestURL, maxMetadata, &metadata); err != nil {
		return err
	}
	var r release
	if err = json.Unmarshal([]byte(metadata.String()), &r); err != nil {
		return err
	}
	newer, err := r.available(current, target.suffix)
	if err != nil {
		return err
	}
	if !newer {
		report("current", current)
		return nil
	}
	dir, err := os.MkdirTemp(target.staging, "monkeyssh-update-")
	if err != nil {
		return err
	}
	defer os.RemoveAll(dir)
	u, err := stage(ctx, dir, r, target.suffix)
	if err != nil {
		return err
	}
	return target.install(u)
}

func main() {
	if err := run(); err != nil {
		// Do not expose request URLs, local paths or system errors to Flutter.
		fmt.Println("error")
		os.Exit(1)
	}
}
