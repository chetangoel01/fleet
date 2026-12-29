package main

import (
	"archive/tar"
	"archive/zip"
	"bytes"
	"compress/gzip"
	"context"
	"crypto/ed25519"
	"crypto/rand"
	"crypto/sha256"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"io"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"runtime"
	"slices"
	"strings"
	"testing"
	"time"
)

func TestNewerVersion(t *testing.T) {
	for _, c := range []struct {
		candidate, current string
		newer              bool
	}{
		{"0.4.11", "0.4.10", true}, {"0.4.10", "0.4.9", true}, {"0.5", "0.4.99", true}, {"1.0.0", "0.9.9", true},
		{"0.4.10", "0.4.10", false}, {"0.4.9", "0.4.10", false}, {"0.4.10.0", "0.4.10", false}, {"0.4.10.1", "0.4.10", true},
		{"0.4.11", "dev", false}, {"dev", "0.4.10", false}, {"0.4.11-beta", "0.4.10", false}, {"../0.4.11", "0.4.10", false},
	} {
		if got := newerVersion(c.candidate, c.current); got != c.newer {
			t.Errorf("newerVersion(%q, %q) = %v", c.candidate, c.current, got)
		}
	}
}

func TestChecksumFor(t *testing.T) {
	a, b := strings.Repeat("ab", 32), strings.Repeat("CD", 32)
	sums := []byte(a + "  Fleet-0.4.11.dmg\n" + b + " *Fleet-helper-linux.tar.gz\nnot a line\n")
	if got := checksumFor(sums, "Fleet-helper-linux.tar.gz"); got != strings.ToLower(b) {
		t.Errorf("got %q", got)
	}
	if got := checksumFor(sums, "Fleet-helper-windows.zip"); got != "" {
		t.Errorf("an unlisted file: %q", got)
	}
}

// release is a release of the checks' own, signed with a key of their own, served on a loopback port: SHA256SUMS,
// its signature and this system's download, holding a stand-in helper that says `says` when asked its version.
type release struct {
	server  *httptest.Server
	private ed25519.PrivateKey
	files   map[string][]byte
}

func newRelease(t *testing.T, wanted, says string) *release {
	t.Helper()
	public, private, _ := ed25519.GenerateKey(rand.Reader)
	r := &release{private: private, files: map[string][]byte{}}
	download, inside, ok := releaseAsset(runtime.GOOS, runtime.GOARCH)
	if !ok {
		t.Skip("Fleet's releases carry no helper for this system")
	}
	helper := []byte("stand-in helper " + says)
	var archive bytes.Buffer
	if strings.HasSuffix(download, ".zip") {
		files := zip.NewWriter(&archive)
		w, _ := files.Create(inside)
		w.Write(helper)
		files.Close()
	} else {
		var inner bytes.Buffer
		z := gzip.NewWriter(&inner)
		z.Write(helper)
		z.Close()
		outer := gzip.NewWriter(&archive)
		files := tar.NewWriter(outer)
		files.WriteHeader(&tar.Header{Name: "helper/", Typeflag: tar.TypeDir, Mode: 0o755})
		files.WriteHeader(&tar.Header{Name: "helper/install.sh", Mode: 0o644, Size: 3})
		files.Write([]byte("sh\n"))
		files.WriteHeader(&tar.Header{Name: inside, Mode: 0o644, Size: int64(inner.Len())})
		files.Write(inner.Bytes())
		files.Close()
		outer.Close()
	}
	sum := sha256.Sum256(archive.Bytes())
	r.files["v"+wanted+"/"+download] = archive.Bytes()
	r.files["v"+wanted+"/SHA256SUMS"] = []byte(hex.EncodeToString(sum[:]) + "  " + download + "\n")
	r.sign(wanted)
	r.server = httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, q *http.Request) {
		data, ok := r.files[strings.TrimPrefix(q.URL.Path, "/")]
		if !ok {
			http.NotFound(w, q)
			return
		}
		w.Write(data)
	}))
	t.Cleanup(r.server.Close)
	oldKey, oldSource, oldVersion, oldAsk := releaseKey, releaseSource, version, helperVersion
	releaseKey, releaseSource, version = base64.StdEncoding.EncodeToString(public), r.server.URL+"/", "0.4.10"
	// The stand-in helper's version is what its file says: it is no program.
	helperVersion = func(_ context.Context, path string) (string, error) {
		data, err := os.ReadFile(path)
		return strings.TrimPrefix(string(data), "stand-in helper "), err
	}
	t.Cleanup(func() { releaseKey, releaseSource, version, helperVersion = oldKey, oldSource, oldVersion, oldAsk })
	return r
}

func (r *release) sign(wanted string) {
	signature := ed25519.Sign(r.private, r.files["v"+wanted+"/SHA256SUMS"])
	r.files["v"+wanted+"/SHA256SUMS.sig"] = []byte(base64.StdEncoding.EncodeToString(signature) + "\n")
}

func installed(t *testing.T) string {
	t.Helper()
	target := filepath.Join(t.TempDir(), "fleetd")
	os.WriteFile(target, []byte("stand-in helper 0.4.10"), 0o755)
	return target
}

func contents(path string) string {
	data, _ := os.ReadFile(path)
	return string(data)
}

func TestUpdateTakesASignedRelease(t *testing.T) {
	newRelease(t, "0.4.11", "0.4.11")
	target := installed(t)
	if err := updateTo(target, "0.4.11"); err != nil {
		t.Fatal(err)
	}
	if got := contents(target); got != "stand-in helper 0.4.11" {
		t.Errorf("the installed helper is now %q", got)
	}
	if _, err := os.Stat(newFileFor(target)); err == nil {
		t.Error("the new file was left beside it")
	}
}

func TestUpdateRefuses(t *testing.T) {
	for _, c := range []struct {
		name   string
		wanted string
		change func(r *release)
		says   string
		error  string
	}{
		{"the same version", "0.4.10", nil, "0.4.10", "not newer"},
		{"an older version", "0.4.9", nil, "0.4.9", "not newer"},
		{"no such release", "0.4.12", nil, "0.4.11", "404"},
		{"SHA256SUMS changed after signing", "0.4.11", func(r *release) {
			r.files["v0.4.11/SHA256SUMS"] = append(r.files["v0.4.11/SHA256SUMS"], "# and more\n"...)
		}, "0.4.11", "signature"},
		{"signed with another key", "0.4.11", func(r *release) {
			_, r.private, _ = ed25519.GenerateKey(rand.Reader)
			r.sign("0.4.11")
		}, "0.4.11", "signature"},
		{"no signature", "0.4.11", func(r *release) { delete(r.files, "v0.4.11/SHA256SUMS.sig") }, "0.4.11", "SHA256SUMS.sig"},
		{"a download that is not the one listed", "0.4.11", func(r *release) {
			for name, data := range r.files {
				if strings.Contains(name, "Fleet-helper") {
					r.files[name] = append(slices.Clone(data), 0)
				}
			}
		}, "0.4.11", "is not the one"},
		{"a helper that says it is another version", "0.4.11", nil, "0.4.9", `says it is "0.4.9"`},
	} {
		t.Run(c.name, func(t *testing.T) {
			r := newRelease(t, "0.4.11", c.says)
			if c.change != nil {
				c.change(r)
			}
			target := installed(t)
			err := updateTo(target, c.wanted)
			if err == nil || !strings.Contains(err.Error(), c.error) {
				t.Fatalf("got %v, want an error saying %q", err, c.error)
			}
			if got := contents(target); got != "stand-in helper 0.4.10" {
				t.Errorf("the installed helper changed: %q", got)
			}
			if _, err := os.Stat(newFileFor(target)); err == nil {
				t.Error("the new file was left beside it")
			}
		})
	}
}

func TestUpdateWithoutAKeyIsNotTaken(t *testing.T) {
	address, key, _ := startScratch(t)
	r := newRelease(t, "0.4.11", "0.4.11")
	target := installed(t)
	*updateFile = target
	defer func() { *updateFile = "" }()
	restarted := make(chan string, 1)
	restartAfter = func(path string) { restarted <- path }
	defer func() { restartAfter = startAgain }()

	ask := func(key string) (int, map[string]string) {
		request, _ := http.NewRequest(http.MethodPost, "http://"+address+"/update/0.4.11", nil)
		request.Header.Set("X-Fleet", "1")
		if key != "" {
			request.Header.Set("X-Fleet-Key", key)
		}
		response, err := http.DefaultClient.Do(request)
		if err != nil {
			t.Fatal(err)
		}
		defer response.Body.Close()
		var body map[string]string
		data, _ := io.ReadAll(response.Body)
		json.Unmarshal(data, &body)
		return response.StatusCode, body
	}
	if !slices.Contains(commandsTaken(), "update") {
		t.Errorf("commands %v leave out update", commandsTaken())
	}
	if code, _ := ask(""); code != http.StatusNotFound {
		t.Errorf("without the key: %d", code)
	}
	if code, _ := ask("not-the-key-not-the-key-not-the-key"); code != http.StatusNotFound {
		t.Errorf("with another key: %d", code)
	}
	if contents(target) != "stand-in helper 0.4.10" {
		t.Fatal("updated without the key")
	}
	r.files["v0.4.11/SHA256SUMS.sig"] = []byte("AAAA\n")
	if code, body := ask(key); code != http.StatusBadGateway || !strings.Contains(body["error"], "signature") {
		t.Errorf("a bad signature: %d %v", code, body)
	}
	r.sign("0.4.11")
	if code, body := ask(key); code != http.StatusOK || body["build"] != "0.4.11" {
		t.Fatalf("with the key: %d %v", code, body)
	}
	select {
	case path := <-restarted:
		if path != target {
			t.Errorf("started again from %s", path)
		}
	case <-time.After(5 * time.Second):
		t.Error("did not start again")
	}
	if got := contents(target); got != "stand-in helper 0.4.11" {
		t.Errorf("the installed helper is now %q", got)
	}
}

func TestNoUpdatesWithoutAReleaseKey(t *testing.T) {
	old := releaseKey
	releaseKey = ""
	defer func() { releaseKey = old }()
	*updateFile = filepath.Join(t.TempDir(), "fleetd")
	defer func() { *updateFile = "" }()
	if updateTarget() != "" || slices.Contains(commandsTaken(), "update") {
		t.Error("a helper with no release key offers updates")
	}
}

func TestReleaseAsset(t *testing.T) {
	for system, want := range map[string]string{
		"linux":   "Fleet-helper-linux.tar.gz helper/fleetd-linux-arm64.gz",
		"windows": "Fleet-helper-windows.zip fleetd-windows-arm64.exe",
	} {
		download, inside, _ := releaseAsset(system, "arm64")
		if got := download + " " + inside; got != want {
			t.Errorf("%s: %s", system, got)
		}
	}
	if _, _, ok := releaseAsset("linux", "386"); ok {
		t.Error("a processor the releases carry no helper for")
	}
}
