// releasesign: Fleet's release key, which a helper checks an update against before it takes it (helper/update.go).
//
//	go run ./releasesign new [KEYCHAIN]     makes the key: its private half straight into the login keychain (or
//	                                        KEYCHAIN), as the item "Fleet release signing key", never shown, and its
//	                                        public half printed, for releaseKey in update.go. Refuses if there is one.
//	go run ./releasesign sign FILE          signs FILE with the private half, given on standard input, into FILE.sig
//	                                        (base64), as release.sh does:
//	                                        security find-generic-password -s 'Fleet release signing key' -w | ...
//	go run ./releasesign verify FILE KEY    checks FILE.sig against the public half KEY
//	go run ./releasesign throwaway FILE     a key for the checks: its private half into FILE, its public half printed
//
// Keys are Ed25519; a private half is its 32-byte seed and a public half its 32 bytes, each in base64.
package main

import (
	"bytes"
	"crypto/ed25519"
	"crypto/rand"
	"encoding/base64"
	"fmt"
	"io"
	"os"
	"os/exec"
	"strings"
)

const item = "Fleet release signing key"

func main() {
	args := os.Args[1:]
	switch {
	case len(args) >= 1 && len(args) <= 2 && args[0] == "new":
		keychain := ""
		if len(args) == 2 {
			keychain = args[1]
		}
		fail(makeKey(keychain))
	case len(args) == 2 && args[0] == "sign":
		fail(sign(args[1]))
	case len(args) == 3 && args[0] == "verify":
		fail(verify(args[1], args[2]))
	case len(args) == 2 && args[0] == "throwaway":
		public, private, err := ed25519.GenerateKey(rand.Reader)
		fail(err)
		fail(os.WriteFile(args[1], []byte(base64.StdEncoding.EncodeToString(private.Seed())+"\n"), 0o600))
		fmt.Println(base64.StdEncoding.EncodeToString(public))
	default:
		fmt.Fprintln(os.Stderr, "usage: releasesign new [KEYCHAIN] | sign FILE | verify FILE KEY | throwaway FILE")
		os.Exit(2)
	}
}

func fail(err error) {
	if err != nil {
		fmt.Fprintln(os.Stderr, "releasesign:", err)
		os.Exit(1)
	}
}

// makeKey puts a new key's private half in the keychain through security's own prompt, fed on standard input, so it is
// on no command line and in no file, and prints the public half.
func makeKey(keychain string) error {
	find := exec.Command("security", "find-generic-password", "-s", item)
	if keychain != "" {
		find.Args = append(find.Args, keychain)
	}
	if find.Run() == nil {
		return fmt.Errorf("the keychain already holds %q: a second key would leave the helpers out there unable to check releases", item)
	}
	public, private, err := ed25519.GenerateKey(rand.Reader)
	if err != nil {
		return err
	}
	line := fmt.Sprintf("add-generic-password -s %q -a fleet -l %q -j %q -w %s", item, item,
		"Signs Fleet's releases (SHA256SUMS); Fleet's helpers check updates against its public half", base64.StdEncoding.EncodeToString(private.Seed()))
	if keychain != "" {
		line += fmt.Sprintf(" %q", keychain)
	}
	add := exec.Command("security", "-i")
	add.Stdin = strings.NewReader(line + "\n")
	var said bytes.Buffer
	add.Stdout, add.Stderr = &said, &said
	if err := add.Run(); err != nil || strings.Contains(said.String(), "error") {
		return fmt.Errorf("the keychain did not take the key: %v %s", err, strings.TrimSpace(said.String()))
	}
	check := exec.Command("security", "find-generic-password", "-s", item, "-w")
	if keychain != "" {
		check.Args = append(check.Args, keychain)
	}
	saved, err := check.Output()
	if err != nil || strings.TrimSpace(string(saved)) != base64.StdEncoding.EncodeToString(private.Seed()) {
		return fmt.Errorf("the key in the keychain is not the one made: %v", err)
	}
	fmt.Println(base64.StdEncoding.EncodeToString(public))
	return nil
}

func sign(file string) error {
	given, err := io.ReadAll(io.LimitReader(os.Stdin, 1024))
	if err != nil {
		return err
	}
	seed, err := base64.StdEncoding.DecodeString(strings.TrimSpace(string(given)))
	if err != nil || len(seed) != ed25519.SeedSize {
		return fmt.Errorf("standard input is no private key (%d bytes)", len(seed))
	}
	data, err := os.ReadFile(file)
	if err != nil {
		return err
	}
	signature := ed25519.Sign(ed25519.NewKeyFromSeed(seed), data)
	return os.WriteFile(file+".sig", []byte(base64.StdEncoding.EncodeToString(signature)+"\n"), 0o644)
}

func verify(file, key string) error {
	public, err := base64.StdEncoding.DecodeString(key)
	if err != nil || len(public) != ed25519.PublicKeySize {
		return fmt.Errorf("%q is no public key", key)
	}
	data, err := os.ReadFile(file)
	if err != nil {
		return err
	}
	given, err := os.ReadFile(file + ".sig")
	if err != nil {
		return err
	}
	signature, err := base64.StdEncoding.DecodeString(strings.TrimSpace(string(given)))
	if err != nil || !ed25519.Verify(public, data, signature) {
		return fmt.Errorf("%s.sig is not a signature of %s by that key", file, file)
	}
	fmt.Printf("%s carries Fleet's signature\n", file)
	return nil
}
