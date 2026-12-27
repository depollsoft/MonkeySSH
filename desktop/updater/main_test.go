package main

import (
	"bytes"
	"context"
	"crypto/sha256"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"net/url"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"github.com/sigstore/sigstore-go/pkg/testing/ca"
	"github.com/sigstore/sigstore-go/pkg/verify"
)

func sample(t *testing.T) release {
	t.Helper()
	var r release
	if err := json.Unmarshal([]byte(`{"tag_name":"v1.10.2","assets":[{"name":"desktop.sigstore.jsonl","size":80},{"name":"MonkeySSH-1.10.2-linux-x64.AppImage","size":400}]}`), &r); err != nil {
		t.Fatal(err)
	}
	return r
}

func TestStableUpdatesOnly(t *testing.T) {
	for _, tc := range []struct {
		current, tag string
		available    bool
	}{
		{"1.9.20", "v1.10.2", true}, {"1.0.0", "1.10.2", true}, {"1.10.2", "v1.10.2", false},
		{"1.11.0", "v1.10.2", false}, {"1.1.0", "v1.10.2-beta", false},
		{"1.0.0", "v1.10.2/../../other", false}, {"", "v1.10.2", false},
	} {
		r := sample(t)
		r.Tag = tc.tag
		got, _ := r.available(tc.current, "linux-x64.AppImage")
		if got != tc.available {
			t.Errorf("%+v: got %v", tc, got)
		}
	}
	for _, change := range []func(*release){
		func(r *release) { r.Draft = true }, func(r *release) { r.Prerelease = true },
		func(r *release) { r.Assets = r.Assets[:1] }, func(r *release) { r.Assets = r.Assets[1:] },
		func(r *release) { r.Assets[1].Size = maxPackage + 1 }, func(r *release) { r.Assets[0].Size = 0 },
	} {
		r := sample(t)
		change(&r)
		if ok, err := r.available("1.0.0", "linux-x64.AppImage"); ok || err == nil {
			t.Fatal("accepted incomplete or ineligible release")
		}
	}
}

type transport func(*http.Request) (*http.Response, error)

func (f transport) RoundTrip(r *http.Request) (*http.Response, error) { return f(r) }

func TestFetchIsBoundedAndRedirectsStayOnGitHub(t *testing.T) {
	for _, raw := range []string{"http://github.com/a", "https://github.com.fake.test", "https://github.com@fake.test/", "https://github.com:1234/"} {
		u, _ := url.Parse(raw)
		if safeURL(u) {
			t.Fatal(raw)
		}
	}
	old := client.Transport
	t.Cleanup(func() { client.Transport = old })
	client.Transport = transport(func(r *http.Request) (*http.Response, error) {
		return &http.Response{StatusCode: 200, ContentLength: -1, Body: io.NopCloser(strings.NewReader("too large"))}, nil
	})
	if err := fetch(context.Background(), latestURL, 4, io.Discard); err == nil {
		t.Fatal("accepted oversized response")
	}
	if _, err := stage(context.Background(), t.TempDir(), sample(t), "linux-x64.AppImage"); err == nil {
		t.Fatal("accepted invalid provenance")
	}
}

func TestVerificationRequiresCorrectWorkflowTagPackageAndBytes(t *testing.T) {
	// Sign a multi-subject SLSA statement with Sigstore's in-memory test CA.
	authority, err := ca.NewVirtualSigstore()
	if err != nil {
		t.Fatal(err)
	}
	verifier, err := verify.NewVerifier(authority, verify.WithTransparencyLog(1), verify.WithObserverTimestamps(1))
	if err != nil {
		t.Fatal(err)
	}
	pkg := sha256.Sum256([]byte("package"))
	other := sha256.Sum256([]byte("other"))
	name := "MonkeySSH-1.10.2-linux-x64.AppImage"
	statement := fmt.Sprintf(`{"_type":"https://in-toto.io/Statement/v1","subject":[{"name":"other.deb","digest":{"sha256":"%x"}},{"name":"%s","digest":{"sha256":"%x"}}],"predicateType":"https://slsa.dev/provenance/v1","predicate":{}}`, other, name, pkg)
	signer := "https://github.com/depollsoft/MonkeySSH/.github/workflows/release.yml@refs/tags/v1.10.2"
	for _, identity := range []string{signer, strings.Replace(signer, "release.yml", "preview.yml", 1)} {
		proof, err := authority.Attest(identity, "https://token.actions.githubusercontent.com", []byte(statement))
		if err != nil {
			t.Fatal(err)
		}
		err = verifyRelease(verifier, proof, "v1.10.2", name, pkg[:])
		if (identity == signer) != (err == nil) {
			t.Fatalf("signer %s: %v", identity, err)
		}
		if verifyRelease(verifier, proof, "v1.10.3", name, pkg[:]) == nil ||
			verifyRelease(verifier, proof, "v1.10.2", name, other[:]) == nil ||
			verifyRelease(verifier, proof, "v1.10.2", name, bytes.Repeat([]byte{1}, 32)) == nil {
			t.Fatal("accepted mismatched provenance")
		}
	}
}

func TestChangedDownloadCannotBeInstalled(t *testing.T) {
	file := filepath.Join(t.TempDir(), "update")
	before := []byte("verified")
	sum := sha256.Sum256(before)
	u := update{file: file, digest: sum[:]}
	if err := os.WriteFile(file, before, 0600); err != nil {
		t.Fatal(err)
	}
	if !u.unchanged() {
		t.Fatal("fresh file rejected")
	}
	if err := os.WriteFile(file, []byte("changed"), 0600); err != nil {
		t.Fatal(err)
	}
	if u.unchanged() {
		t.Fatal("changed package accepted")
	}
}

func TestMacDownloadHasIndependentProof(t *testing.T) {
	r := sample(t)
	const target = "macos-universal.dmg"
	r.Assets[1].Name = "MonkeySSH-1.10.2-macos-universal.dmg"
	if ok, _ := r.available("1.0.0", target); ok {
		t.Fatal("accepted Windows/Linux proof for Mac")
	}
	r.Assets[0].Name = "macos.sigstore.jsonl"
	if ok, err := r.available("1.0.0", target); !ok || err != nil {
		t.Fatalf("missing direct Mac update: %v", err)
	}
	if ok, _ := r.available("1.0.0", "linux-x64.AppImage"); ok {
		t.Fatal("accepted Mac-only release for Linux")
	}
}
