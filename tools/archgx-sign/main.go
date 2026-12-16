// SPDX-License-Identifier: GPL-3.0-or-later
//
// archgx-sign: makes the ArchGX signing key and signs update files.
//
//	archgx-sign                   first run: make the key; later: show the public key
//	archgx-sign <archgx-V.tar.gz> sign a release archive -> archgx-V.gxu next to it
//	                              (or drag the archive onto archgx-sign.exe)
//	archgx-sign --verify <file.gxu>  check a .gxu against the key
//	archgx-sign --pub             print the public key
//
// The private key is kept in Documents\ArchGX signing key\archgx-signing.key
// (override with --key). Keep a backup copy of that folder: consoles only
// install updates signed with it.
//
// .gxu format (version 1): a text header, a blank line, then the release
// archive (.tar.gz) unchanged:
//
//	ARCHGX-UPDATE 1
//	version: GP2.4-beta9
//	size: 5123456
//	sha256: <hex of the archive>
//	sig: <base64 Ed25519 signature of "ARCHGX-UPDATE 1\n<version>\n<size>\n<sha256>\n">
//	<blank line>
//	<archive bytes>
package main

import (
	"archive/tar"
	"bufio"
	"bytes"
	"compress/gzip"
	"crypto/ed25519"
	"crypto/rand"
	"crypto/sha256"
	"encoding/base64"
	"encoding/hex"
	"errors"
	"flag"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"regexp"
	"runtime"
	"strconv"
	"strings"
)

const (
	magic    = "ARCHGX-UPDATE 1"
	keyMagic = "ARCHGX-SIGNING-KEY 1"
	pubPfx   = "archgx-pub-1:"
)

func defaultKeyPath() string {
	home, _ := os.UserHomeDir()
	return filepath.Join(home, "Documents", "ArchGX signing key", "archgx-signing.key")
}

// SignedMessage is what the signature covers.
func SignedMessage(version string, size int64, sum string) []byte {
	return []byte(fmt.Sprintf("%s\n%s\n%d\n%s\n", magic, version, size, sum))
}

func pubText(pub ed25519.PublicKey) string { return pubPfx + base64.StdEncoding.EncodeToString(pub) }

func loadKey(path string) (ed25519.PrivateKey, error) {
	b, err := os.ReadFile(path)
	if err != nil {
		return nil, err
	}
	lines := strings.Split(strings.ReplaceAll(string(b), "\r", ""), "\n")
	if len(lines) < 2 || lines[0] != keyMagic {
		return nil, errors.New("not an ArchGX signing key")
	}
	seed, err := base64.StdEncoding.DecodeString(strings.TrimSpace(lines[1]))
	if err != nil || len(seed) != ed25519.SeedSize {
		return nil, errors.New("the key file is damaged")
	}
	return ed25519.NewKeyFromSeed(seed), nil
}

func makeKey(path string) (ed25519.PrivateKey, error) {
	pub, priv, err := ed25519.GenerateKey(rand.Reader)
	if err != nil {
		return nil, err
	}
	if err := os.MkdirAll(filepath.Dir(path), 0o700); err != nil {
		return nil, err
	}
	body := fmt.Sprintf("%s\n%s\n# public key: %s\n# Keep this file private and keep a backup copy.\n",
		keyMagic, base64.StdEncoding.EncodeToString(priv.Seed()), pubText(pub))
	f, err := os.OpenFile(path, os.O_WRONLY|os.O_CREATE|os.O_EXCL, 0o600)
	if err != nil {
		return nil, err
	}
	if _, err := f.WriteString(body); err != nil {
		f.Close()
		return nil, err
	}
	if err := f.Close(); err != nil {
		return nil, err
	}
	readme := "This folder holds your ArchGX signing key.\r\n\r\n" +
		"- archgx-signing.key is PRIVATE. Don't share it or put it on GitHub.\r\n" +
		"- Keep a backup copy (USB stick, password manager). Without it, consoles need one\r\n" +
		"  PC install to accept a new key.\r\n" +
		"- archgx-signing.pub is the public half; it is built into ArchGX.\r\n"
	_ = os.WriteFile(filepath.Join(filepath.Dir(path), "README.txt"), []byte(readme), 0o644)
	_ = os.WriteFile(filepath.Join(filepath.Dir(path), "archgx-signing.pub"), []byte(pubText(pub)+"\n"), 0o644)
	return priv, nil
}

var verRe = regexp.MustCompile(`^archgx-([A-Za-z0-9._+-]+)/`)

// versionOf reads the version from the archive's top folder (archgx-<V>/).
func versionOf(archive string) (string, error) {
	f, err := os.Open(archive)
	if err != nil {
		return "", err
	}
	defer f.Close()
	names, err := tarNames(f, 1)
	if err != nil {
		return "", fmt.Errorf("not an ArchGX release archive: %v", err)
	}
	m := verRe.FindStringSubmatch(names[0])
	if m == nil {
		return "", errors.New("not an ArchGX release archive (no archgx-<version>/ folder)")
	}
	return m[1], nil
}

func sign(key ed25519.PrivateKey, archive string) (string, error) {
	ver, err := versionOf(archive)
	if err != nil {
		return "", err
	}
	data, err := os.ReadFile(archive)
	if err != nil {
		return "", err
	}
	h := sha256.Sum256(data)
	sum := hex.EncodeToString(h[:])
	sig := ed25519.Sign(key, SignedMessage(ver, int64(len(data)), sum))
	out := filepath.Join(filepath.Dir(archive), "archgx-"+ver+".gxu")
	var hdr bytes.Buffer
	fmt.Fprintf(&hdr, "%s\nversion: %s\nsize: %d\nsha256: %s\nsig: %s\n\n", magic, ver, len(data), sum, base64.StdEncoding.EncodeToString(sig))
	tmp := out + ".part"
	if err := os.WriteFile(tmp, append(hdr.Bytes(), data...), 0o644); err != nil {
		return "", err
	}
	if err := os.Rename(tmp, out); err != nil {
		return "", err
	}
	if _, err := Verify(out, key.Public().(ed25519.PublicKey)); err != nil {
		return "", fmt.Errorf("self-check failed: %v", err)
	}
	return out, nil
}

// Verify checks a .gxu and returns its version.
func Verify(path string, pub ed25519.PublicKey) (string, error) {
	f, err := os.Open(path)
	if err != nil {
		return "", err
	}
	defer f.Close()
	r := bufio.NewReader(f)
	fields := map[string]string{}
	first := true
	for {
		line, err := r.ReadString('\n')
		if err != nil {
			return "", errors.New("not an ArchGX update file")
		}
		line = strings.TrimRight(line, "\n")
		if first {
			if line != magic {
				return "", errors.New("not an ArchGX update file")
			}
			first = false
			continue
		}
		if line == "" {
			break
		}
		k, v, ok := strings.Cut(line, ": ")
		if !ok || len(fields) > 16 {
			return "", errors.New("damaged update file header")
		}
		fields[k] = v
	}
	size, err := strconv.ParseInt(fields["size"], 10, 64)
	if err != nil || size <= 0 {
		return "", errors.New("damaged update file header")
	}
	sig, err := base64.StdEncoding.DecodeString(fields["sig"])
	if err != nil || len(sig) != ed25519.SignatureSize {
		return "", errors.New("damaged signature")
	}
	if !ed25519.Verify(pub, SignedMessage(fields["version"], size, fields["sha256"]), sig) {
		return "", errors.New("signature doesn't match this key")
	}
	h := sha256.New()
	n, err := io.Copy(h, r)
	if err != nil || n != size {
		return "", errors.New("the file is incomplete or has extra data")
	}
	if hex.EncodeToString(h.Sum(nil)) != fields["sha256"] {
		return "", errors.New("the file is damaged (checksum)")
	}
	return fields["version"], nil
}

func pause() {
	if runtime.GOOS == "windows" && !pauseOff {
		fmt.Print("\nPress Enter to close.")
		bufio.NewReader(os.Stdin).ReadString('\n')
	}
}

func fail(err error) {
	fmt.Println("\nProblem:", err)
	pause()
	os.Exit(1)
}

func main() {
	keyPath := flag.String("key", defaultKeyPath(), "private key file")
	verify := flag.String("verify", "", "check a .gxu file")
	showPub := flag.Bool("pub", false, "print the public key")
	noPause := flag.Bool("no-pause", false, "don't wait for Enter (scripts)")
	flag.Parse()
	if *noPause {
		pauseOff = true
	}
	fmt.Println("ArchGX signing tool")

	key, err := loadKey(*keyPath)
	newKey := false
	if errors.Is(err, os.ErrNotExist) {
		if *verify != "" || *showPub || flag.NArg() > 0 {
			fmt.Println("No signing key yet: making one first.")
		}
		key, err = makeKey(*keyPath)
		if err != nil {
			fail(fmt.Errorf("could not make the key: %v", err))
		}
		newKey = true
	} else if err != nil {
		fail(fmt.Errorf("%s: %v", *keyPath, err))
	}
	pub := key.Public().(ed25519.PublicKey)

	switch {
	case *verify != "":
		v, err := Verify(*verify, pub)
		if err != nil {
			fail(err)
		}
		fmt.Printf("OK: %s is a correctly signed ArchGX %s update.\n", filepath.Base(*verify), v)
	case flag.NArg() > 0:
		for _, a := range flag.Args() {
			out, err := sign(key, a)
			if err != nil {
				fail(fmt.Errorf("%s: %v", filepath.Base(a), err))
			}
			fmt.Printf("Signed: %s\n", out)
		}
		fmt.Println("Copy the .gxu file to the console's \"updates\" folder (WinSCP) or a USB stick.")
	default:
		if newKey {
			fmt.Printf("\nYour signing key is made and saved in:\n  %s\n", filepath.Dir(*keyPath))
			fmt.Println("Keep a backup copy of that folder somewhere safe. Never share archgx-signing.key.")
		} else {
			fmt.Printf("\nSigning key: %s\n", *keyPath)
		}
		fmt.Printf("\nPublic key (send this to Claude, it is safe to share):\n\n  %s\n", pubText(pub))
		fmt.Println("\nTo sign a build: drag its archgx-<version>.tar.gz onto archgx-sign.exe.")
	}
	pause()
}

var pauseOff bool

// tarNames returns the first n entry names of a .tar.gz.
func tarNames(r io.Reader, n int) ([]string, error) {
	z, err := gzip.NewReader(r)
	if err != nil {
		return nil, err
	}
	t := tar.NewReader(z)
	var out []string
	for len(out) < n {
		h, err := t.Next()
		if err != nil {
			return nil, err
		}
		out = append(out, h.Name)
	}
	return out, nil
}
