// Updating the helper from Fleet's releases, at the word of a phone that holds a key: POST /update/VERSION, which
// Fleet for iPhone sends only once its owner has tapped Update Fleet's Helper and said yes. The helper fetches that
// release's SHA256SUMS and its signature, checks the signature against Fleet's release key, fetches the download for
// this system and checks it against SHA256SUMS, takes this processor's helper out of it and asks it its version, which
// must be VERSION. Only then does the new helper take the installed one's place, and the helper starts again as it.
// Never the same version or an older one, so an older release, signed too, cannot be passed off as a newer one.
// See README.md, "Updating a helper".
package main

import (
	"archive/tar"
	"archive/zip"
	"bytes"
	"compress/gzip"
	"context"
	"crypto/ed25519"
	"crypto/sha256"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"io"
	"log"
	"net/http"
	"os"
	"os/exec"
	"regexp"
	"runtime"
	"strconv"
	"strings"
	"sync"
	"time"
)

// releaseKey is the public half of Fleet's release key (Ed25519, in base64), made on 2026-12-29 with chetan's yes. Its
// private half is in the login keychain of the Mac releases are made on (m5-macbook), with no other copy, and release.sh
// signs each release's SHA256SUMS with it (helper/releasesign). While it is empty, a helper takes no updates. releaseSource is where releases are: VERSION's files are at
// releaseSource + "v" + VERSION + "/" + name. Both can be changed only when the helper is built (-ldflags -X), which the
// checks do to update a helper from a release of their own, signed with a key of their own.
var (
	releaseKey    = "B0+S/3ocwg3CU65I+plnaJzq+K/G2b91nFZu8++rYSg="
	releaseSource = "https://github.com/chetangoel01/fleet/releases/download/"
)

var updateFile = flag.String("update-file", "", "the helper an update replaces, for the checks (default: the installed one, where the installer put it)")

// The longest a release's files may be, and the longest fetching them may take.
const (
	mostSums     = 64 << 10
	mostDownload = 256 << 20
	fetchFor     = 2 * time.Minute
)

// updateTarget is the file an update replaces, or "" where this helper takes no updates: it has Fleet's release key,
// Fleet's releases carry a helper for this system, and it is the installed helper, in a place it may write.
func updateTarget() string {
	if releaseKey == "" {
		return ""
	}
	if _, _, ok := releaseAsset(runtime.GOOS, runtime.GOARCH); !ok {
		return ""
	}
	if *updateFile != "" {
		return *updateFile
	}
	return installedHelperFile()
}

// releaseAsset is the download a release carries a system's helper in, and that helper's name inside it, as release.sh
// packs them. A Mac's is only ever in the checks' own releases: a Mac's helper is fleetd/, which comes with Fleet.
func releaseAsset(system, processor string) (download, inside string, ok bool) {
	if processor != "amd64" && processor != "arm64" {
		return "", "", false
	}
	switch system {
	case "linux", "darwin":
		return "Fleet-helper-" + system + ".tar.gz", "helper/fleetd-" + system + "-" + processor + ".gz", true
	case "windows":
		return "Fleet-helper-windows.zip", "fleetd-windows-" + processor + ".exe", true
	}
	return "", "", false
}

var versionPattern = regexp.MustCompile(`^[0-9]+(\.[0-9]+){0,3}$`)

// newerVersion says whether candidate is a later version than current, part by part as numbers: 0.4.10 is after 0.4.9.
// A build that is no version ("dev") is after nothing and has nothing after it.
func newerVersion(candidate, current string) bool {
	if !versionPattern.MatchString(candidate) || !versionPattern.MatchString(current) {
		return false
	}
	ours, theirs := strings.Split(candidate, "."), strings.Split(current, ".")
	for i := 0; i < max(len(ours), len(theirs)); i++ {
		a, b := versionPart(ours, i), versionPart(theirs, i)
		if a != b {
			return a > b
		}
	}
	return false
}

func versionPart(parts []string, i int) int {
	if i >= len(parts) {
		return 0
	}
	n, _ := strconv.Atoi(parts[i])
	return n
}

// One update at a time: a second ask while one is under way is refused.
var updating sync.Mutex

// What an update runs that the checks put stand-ins in for: asking the new helper its version, and starting again.
var (
	helperVersion = askVersion
	restartAfter  = startAgain
)

// updateTo puts release `wanted`'s helper in place of `target`, once everything about it checks out; target is left as
// it was otherwise.
func updateTo(target, wanted string) error {
	if !updating.TryLock() {
		return errors.New("an update is already under way")
	}
	defer updating.Unlock()
	if !newerVersion(wanted, version) {
		return fmt.Errorf("%s is not newer than this helper, %s", wanted, version)
	}
	key, err := base64.StdEncoding.DecodeString(releaseKey)
	if err != nil || len(key) != ed25519.PublicKeySize {
		return errors.New("this helper's release key is not one")
	}
	download, inside, ok := releaseAsset(runtime.GOOS, runtime.GOARCH)
	if !ok {
		return errors.New("Fleet's releases carry no helper for this system")
	}
	ctx, cancel := context.WithTimeout(context.Background(), fetchFor)
	defer cancel()
	base := releaseSource + "v" + wanted + "/"
	sums, err := fetch(ctx, base+"SHA256SUMS", mostSums)
	if err != nil {
		return err
	}
	signature, err := fetch(ctx, base+"SHA256SUMS.sig", 1<<10)
	if err != nil {
		return err
	}
	if signed, err := base64.StdEncoding.DecodeString(strings.TrimSpace(string(signature))); err != nil || !ed25519.Verify(key, sums, signed) {
		return errors.New("the release's SHA256SUMS does not carry Fleet's signature")
	}
	want := checksumFor(sums, download)
	if want == "" {
		return fmt.Errorf("the release's SHA256SUMS does not list %s", download)
	}
	archive, err := fetch(ctx, base+download, mostDownload)
	if err != nil {
		return err
	}
	if sum := sha256.Sum256(archive); hex.EncodeToString(sum[:]) != want {
		return fmt.Errorf("%s is not the one the release's SHA256SUMS lists", download)
	}
	helper, err := unpack(download, inside, archive)
	if err != nil {
		return err
	}
	fresh := newFileFor(target)
	os.Remove(fresh)
	if err := os.WriteFile(fresh, helper, 0o755); err != nil {
		return fmt.Errorf("the new helper could not be written: %w", err)
	}
	if said, err := helperVersion(ctx, fresh); err != nil || said != wanted {
		os.Remove(fresh)
		if err != nil {
			return fmt.Errorf("the new helper does not run here: %w", err)
		}
		return fmt.Errorf("the new helper says it is %q, not %s", said, wanted)
	}
	if err := swapIn(fresh, target); err != nil {
		os.Remove(fresh)
		return fmt.Errorf("the new helper could not take the old one's place: %w", err)
	}
	log.Printf("updated from %s to %s; starting again", version, wanted)
	return nil
}

// fetch is a release's file, at most `most` bytes of it.
func fetch(ctx context.Context, url string, most int64) ([]byte, error) {
	request, err := http.NewRequestWithContext(ctx, http.MethodGet, url, nil)
	if err != nil {
		return nil, err
	}
	request.Header.Set("User-Agent", "fleetd/"+version)
	response, err := http.DefaultClient.Do(request)
	if err != nil {
		return nil, fmt.Errorf("could not fetch %s: %w", lastPart(url), err)
	}
	defer response.Body.Close()
	if response.StatusCode != http.StatusOK {
		return nil, fmt.Errorf("could not fetch %s: %s", lastPart(url), response.Status)
	}
	data, err := io.ReadAll(io.LimitReader(response.Body, most+1))
	if err != nil {
		return nil, fmt.Errorf("could not fetch %s: %w", lastPart(url), err)
	}
	if int64(len(data)) > most {
		return nil, fmt.Errorf("%s is larger than a release's", lastPart(url))
	}
	return data, nil
}

func lastPart(url string) string { return url[strings.LastIndex(url, "/")+1:] }

// checksumFor is a file's SHA-256 in a list as shasum -a 256 writes one ("<64 hex digits>  name"), or "".
func checksumFor(sums []byte, name string) string {
	for _, line := range strings.Split(string(sums), "\n") {
		fields := strings.Fields(line)
		if len(fields) == 2 && strings.TrimPrefix(fields[1], "*") == name && len(fields[0]) == 64 {
			if _, err := hex.DecodeString(fields[0]); err == nil {
				return strings.ToLower(fields[0])
			}
		}
	}
	return ""
}

// unpack is the file `inside` a release's download, unzipped where it is gzipped in there.
func unpack(download, inside string, archive []byte) ([]byte, error) {
	var found []byte
	switch {
	case strings.HasSuffix(download, ".tar.gz"):
		zipped, err := gzip.NewReader(bytes.NewReader(archive))
		if err != nil {
			return nil, fmt.Errorf("%s is no .tar.gz: %w", download, err)
		}
		files := tar.NewReader(zipped)
		for found == nil {
			header, err := files.Next()
			if err == io.EOF {
				break
			}
			if err != nil {
				return nil, fmt.Errorf("%s could not be read: %w", download, err)
			}
			if strings.TrimPrefix(header.Name, "./") == inside && header.Typeflag == tar.TypeReg {
				if found, err = io.ReadAll(io.LimitReader(files, mostDownload)); err != nil {
					return nil, err
				}
			}
		}
	case strings.HasSuffix(download, ".zip"):
		files, err := zip.NewReader(bytes.NewReader(archive), int64(len(archive)))
		if err != nil {
			return nil, fmt.Errorf("%s is no .zip: %w", download, err)
		}
		for _, file := range files.File {
			if file.Name == inside {
				opened, err := file.Open()
				if err != nil {
					return nil, err
				}
				found, err = io.ReadAll(io.LimitReader(opened, mostDownload))
				opened.Close()
				if err != nil {
					return nil, err
				}
				break
			}
		}
	}
	if found == nil {
		return nil, fmt.Errorf("%s does not hold %s", download, inside)
	}
	if strings.HasSuffix(inside, ".gz") {
		zipped, err := gzip.NewReader(bytes.NewReader(found))
		if err != nil {
			return nil, fmt.Errorf("%s could not be unpacked: %w", inside, err)
		}
		if found, err = io.ReadAll(io.LimitReader(zipped, mostDownload)); err != nil {
			return nil, fmt.Errorf("%s could not be unpacked: %w", inside, err)
		}
	}
	return found, nil
}

// askVersion is what a helper says its version is (fleetd --version).
func askVersion(ctx context.Context, path string) (string, error) {
	ctx, cancel := context.WithTimeout(ctx, 15*time.Second)
	defer cancel()
	output, err := exec.CommandContext(ctx, path, "--version").Output()
	return strings.TrimSpace(string(output)), err
}

// answerUpdate answers POST /update/VERSION, already found to carry a key: 404 where this helper takes no updates, 502
// with what stopped it (nothing changed then), or 200 and, a second later, the helper starting again as the new one.
func answerUpdate(w http.ResponseWriter, wanted string, answer func(int, []byte, string)) {
	target := updateTarget()
	if target == "" {
		answer(http.StatusNotFound, []byte("{}"), "application/json")
		return
	}
	// A release takes longer to fetch than a status to send: the connection waits for it.
	control := http.NewResponseController(w)
	control.SetReadDeadline(time.Now().Add(fetchFor + time.Minute))
	control.SetWriteDeadline(time.Now().Add(fetchFor + time.Minute))
	if err := updateTo(target, wanted); err != nil {
		log.Printf("no update to %s: %v", wanted, err)
		body, _ := json.Marshal(map[string]string{"error": err.Error()})
		answer(http.StatusBadGateway, body, "application/json")
		return
	}
	body, _ := json.Marshal(map[string]string{"build": wanted})
	answer(http.StatusOK, body, "application/json")
	control.Flush()
	go func() {
		time.Sleep(time.Second)
		restartAfter(target)
	}()
}
