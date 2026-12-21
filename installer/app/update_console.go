// SPDX-License-Identifier: GPL-3.0-or-later
// Part of ArchGX (https://github.com/ArchGX/ArchGX)

//go:build gxupdate

// gx-update: installs a signed ArchGX update (.gxu) on the console itself,
// with the installer's own code (the same in-place update as the PC installer).
//
//	gx-update check <file.gxu>            "ok <version> <bytes>"; exit 1 if not valid
//	gx-update prepare <file.gxu> <dir>    builds <dir>/system.img from the running
//	                                      system + the update; "ready <version> <bytes>"
//	gx-update apply <dir> [--no-reboot]   writes <dir>/system.img to the system
//	                                      partition, verifies it and restarts
//
// Progress goes to stdout as "progress <step> <percent>". Only "apply" changes
// the console, and it is meant to run from a copy in RAM (/tmp): the system
// partition it rewrites is the one the console is running from. When it is
// done it restarts the console straight away, without the old system.
package main

import (
	"archive/tar"
	"bufio"
	"bytes"
	"compress/gzip"
	"crypto/ed25519"
	"crypto/sha256"
	"encoding/base64"
	"encoding/hex"
	"errors"
	"fmt"
	"io"
	"os"
	"path"
	"path/filepath"
	"runtime"
	"runtime/debug"
	"strconv"
	"strings"
	"syscall"
	"time"
)

// signingKey is set at build time (-X main.signingKey=archgx-pub-1:...).
var signingKey string

const updMagic = "ARCHGX-UPDATE 1"

func errorf(f string, a ...any) error { return fmt.Errorf(f, a...) }

func die(err error) {
	fmt.Println("error", err)
	os.Exit(1)
}

func pubKey() (ed25519.PublicKey, error) {
	k, ok := strings.CutPrefix(signingKey, "archgx-pub-1:")
	b, err := base64.StdEncoding.DecodeString(k)
	if !ok || err != nil || len(b) != ed25519.PublicKeySize {
		return nil, errors.New("this ArchGX has no update key built in")
	}
	return ed25519.PublicKey(b), nil
}

// readGxu checks a .gxu and returns its version and the release archive.
func readGxu(file string, wantData bool) (string, []byte, int64, error) {
	pub, err := pubKey()
	if err != nil {
		return "", nil, 0, err
	}
	f, err := os.Open(file)
	if err != nil {
		return "", nil, 0, err
	}
	defer f.Close()
	r := bufio.NewReader(f)
	fields := map[string]string{}
	for i := 0; ; i++ {
		line, err := r.ReadString('\n')
		if err != nil || i > 16 {
			return "", nil, 0, errors.New("not an ArchGX update file")
		}
		line = strings.TrimRight(line, "\n")
		if i == 0 {
			if line != updMagic {
				return "", nil, 0, errors.New("not an ArchGX update file")
			}
			continue
		}
		if line == "" {
			break
		}
		k, v, ok := strings.Cut(line, ": ")
		if !ok {
			return "", nil, 0, errors.New("damaged update file")
		}
		fields[k] = v
	}
	ver := fields["version"]
	size, err := strconv.ParseInt(fields["size"], 10, 64)
	if err != nil || size <= 0 || size > 256<<20 || ver == "" || strings.ContainsAny(ver, " /\\") {
		return "", nil, 0, errors.New("damaged update file")
	}
	sig, err := base64.StdEncoding.DecodeString(fields["sig"])
	msg := fmt.Sprintf("%s\n%s\n%d\n%s\n", updMagic, ver, size, fields["sha256"])
	if err != nil || len(sig) != ed25519.SignatureSize || !ed25519.Verify(pub, []byte(msg), sig) {
		return "", nil, 0, errors.New("not signed by ArchGX (signature check failed)")
	}
	h := sha256.New()
	var buf bytes.Buffer
	var w io.Writer = h
	if wantData {
		w = io.MultiWriter(h, &buf)
	}
	n, err := io.Copy(w, r)
	if err != nil || n != size {
		return "", nil, 0, errors.New("the update file is incomplete")
	}
	if hex.EncodeToString(h.Sum(nil)) != fields["sha256"] {
		return "", nil, 0, errors.New("the update file is damaged")
	}
	return ver, buf.Bytes(), size, nil
}

// payloadOf turns the release archive (archgx-<V>/payload/...) into the
// payload .tar.gz the installer code expects (paths from the system root).
func payloadOf(archive []byte, ver string) ([]byte, error) {
	zr, err := gzip.NewReader(bytes.NewReader(archive))
	if err != nil {
		return nil, err
	}
	tr := tar.NewReader(zr)
	var out bytes.Buffer
	zw, _ := gzip.NewWriterLevel(&out, gzip.BestSpeed)
	tw := tar.NewWriter(zw)
	prefix := "archgx-" + ver + "/payload/"
	files := 0
	for {
		h, err := tr.Next()
		if err == io.EOF {
			break
		}
		if err != nil {
			return nil, err
		}
		name := strings.TrimPrefix(path.Clean("/"+h.Name), "/")
		rest, ok := strings.CutPrefix(name+"/", prefix)
		if !ok {
			continue
		}
		rest = strings.TrimSuffix(rest, "/")
		if rest == "" {
			continue
		}
		h.Name = "./" + rest
		if err := tw.WriteHeader(h); err != nil {
			return nil, err
		}
		if h.Typeflag == tar.TypeReg {
			if _, err := io.Copy(tw, tr); err != nil {
				return nil, err
			}
			files++
		}
	}
	tw.Close()
	zw.Close()
	if files == 0 {
		return nil, errors.New("the update has no system files")
	}
	return out.Bytes(), nil
}

// findSystem returns the disk holding the RetroN GX layout and its system partition.
func findSystem(override string) (string, partition, error) {
	var cands []string
	if override != "" {
		cands = []string{override}
	} else {
		ents, _ := os.ReadDir("/sys/block")
		for _, e := range ents {
			n := e.Name()
			if strings.HasPrefix(n, "mmcblk") && !strings.Contains(n, "boot") && !strings.Contains(n, "rpmb") {
				cands = append(cands, "/dev/"+n)
			}
		}
	}
	for _, c := range cands {
		f, err := os.Open(c)
		if err != nil {
			continue
		}
		parts, err := readGPT(f)
		f.Close()
		if err != nil {
			continue
		}
		if rp, ok := retronLayout(parts); ok {
			return c, rp, nil
		}
	}
	return "", partition{}, errors.New("could not find the console's system partition")
}

func progress(step string, pct int) {
	fmt.Printf("progress %s %d\n", step, pct)
	if os.Getenv("GXUPDATE_MEM") != "" {
		var m runtime.MemStats
		runtime.ReadMemStats(&m)
		fmt.Fprintf(os.Stderr, "mem %s %d: heap %d MB, sys %d MB\n", step, pct, m.HeapInuse>>20, m.Sys>>20)
	}
}

func prepare(file, dir, diskOverride string) error {
	progress("check", 0)
	ver, archive, _, err := readGxu(file, true)
	if err != nil {
		return err
	}
	payload, err := payloadOf(archive, ver)
	if err != nil {
		return err
	}
	archive = nil
	progress("check", 100)
	dev, rp, err := findSystem(diskOverride)
	if err != nil {
		return err
	}
	partBytes := int64(rp.Last-rp.First+1) * sector
	f, err := os.Open(dev)
	if err != nil {
		return err
	}
	defer f.Close()
	// the running system is read from the card as needed, not loaded into RAM
	root, sb, err := ReadSquashfsAt(io.NewSectionReader(f, int64(rp.First)*sector, partBytes), partBytes)
	if err != nil {
		return fmt.Errorf("reading the system partition: %v", err)
	}
	if lookup(root, "etc/archgx-release") == nil {
		return errors.New("the console's system isn't ArchGX")
	}
	v, err := convert(root, payload)
	if err != nil {
		return err
	}
	last := -1
	WriteProgress = func(done, total uint64) {
		if total > 0 {
			if p := int(done * 100 / total); p != last {
				last = p
				progress("build", p)
			}
		}
	}
	FreeSource = true
	img, err := WriteSquashfs(root, sb.BlockSize, uint32(time.Now().Unix()))
	root = nil
	runtime.GC()
	if err != nil {
		return fmt.Errorf("building the new system: %v", err)
	}
	if int64(len(img)) > partBytes {
		return fmt.Errorf("the new system (%.1f MB) doesn't fit the system partition (%.1f MB)", float64(len(img))/1e6, float64(partBytes)/1e6)
	}
	if chk, _, err := ReadSquashfs(img); err != nil || lookup(chk, "etc/archgx-release") == nil {
		return fmt.Errorf("self-check of the new system failed: %v", err)
	}
	if err := os.MkdirAll(dir, 0o755); err != nil {
		return err
	}
	s := sha256.Sum256(img)
	tmp := filepath.Join(dir, "system.img.part")
	if err := os.WriteFile(tmp, img, 0o644); err != nil {
		return fmt.Errorf("saving the new system: %v", err)
	}
	if err := os.Rename(tmp, filepath.Join(dir, "system.img")); err != nil {
		return err
	}
	v = strings.TrimPrefix(strings.TrimSpace(v), "ArchGX ")
	size := len(img)
	info := fmt.Sprintf("%s\n%s\n%d\n", v, hex.EncodeToString(s[:]), size)
	if err := os.WriteFile(filepath.Join(dir, "system.info"), []byte(info), 0o644); err != nil {
		return err
	}
	img = nil
	runtime.GC()
	syscall.Sync()
	// read it back from the card
	rf, err := os.Open(filepath.Join(dir, "system.img"))
	if err != nil {
		return err
	}
	h := sha256.New()
	_, err = io.Copy(h, rf)
	rf.Close()
	if err != nil || !bytes.Equal(h.Sum(nil), s[:]) {
		return errors.New("the new system didn't save correctly to the SD card")
	}
	fmt.Printf("ready %s %d\n", v, size)
	return nil
}

func apply(dir, diskOverride string, reboot bool) error {
	result := func(s string) {
		os.WriteFile(filepath.Join(dir, "result"), []byte(s+"\n"), 0o644)
		syscall.Sync()
	}
	info, err := os.ReadFile(filepath.Join(dir, "system.info"))
	if err != nil {
		return errors.New("no prepared update")
	}
	lines := strings.Split(string(info), "\n")
	if len(lines) < 3 {
		return errors.New("damaged prepared update")
	}
	ver, want := lines[0], lines[1]
	img, err := os.ReadFile(filepath.Join(dir, "system.img"))
	if err != nil {
		return err
	}
	if s := sha256.Sum256(img); hex.EncodeToString(s[:]) != want {
		return errors.New("the prepared system is damaged; nothing was changed")
	}
	dev, rp, err := findSystem(diskOverride)
	if err != nil {
		return err
	}
	partBytes := int64(rp.Last-rp.First+1) * sector
	if r := len(img) % sector; r != 0 {
		img = append(img, make([]byte, sector-r)...)
	}
	if int64(len(img)) > partBytes {
		return errors.New("the prepared system doesn't fit; nothing was changed")
	}
	f, err := os.OpenFile(dev, os.O_RDWR|os.O_SYNC, 0)
	if err != nil {
		return err
	}
	defer f.Close()
	result("writing " + ver) // if the console stops now, the next start can say so
	const chunk = 1 << 20
	write := func() error {
		for off := 0; off < len(img); off += chunk {
			end := min(off+chunk, len(img))
			if _, err := f.WriteAt(img[off:end], int64(rp.First)*sector+int64(off)); err != nil {
				return err
			}
			progress("write", end*100/len(img))
		}
		f.Sync()
		back, err := readAt(f, int64(rp.First)*sector, len(img))
		if err != nil {
			return err
		}
		if !bytes.Equal(back, img) {
			return errors.New("verification failed")
		}
		progress("verify", 100)
		return nil
	}
	err = write()
	if err != nil { // one more try: the old system is already partly overwritten
		progress("retry", 0)
		err = write()
	}
	if err != nil {
		result("failed " + ver + ": " + err.Error())
		return fmt.Errorf("writing the system failed: %v", err)
	}
	result("ok " + ver)
	fmt.Printf("done %s\n", ver)
	if reboot {
		syscall.Sync()
		time.Sleep(500 * time.Millisecond)
		syscall.Reboot(syscall.LINUX_REBOOT_CMD_RESTART)
	}
	return nil
}

func main() {
	// the console has about 250 MB of RAM, shared with the display and sound
	debug.SetGCPercent(20)
	debug.SetMemoryLimit(64 << 20)
	args := os.Args[1:]
	diskOverride := os.Getenv("GXUPDATE_DISK")     // tests: a card image
	reboot := os.Getenv("GXUPDATE_NOREBOOT") == "" // tests
	var rest []string
	for i := 0; i < len(args); i++ {
		switch args[i] {
		case "--disk":
			if i+1 < len(args) {
				diskOverride = args[i+1]
				i++
			}
		case "--no-reboot":
			reboot = false
		default:
			rest = append(rest, args[i])
		}
	}
	if len(rest) >= 1 && strings.HasPrefix(rest[0], "online") {
		if rest[0] == "online" {
			signal_ignore()
		}
		if err := onlineMain(rest[0], rest[1:], diskOverride, reboot); err != nil {
			die(err)
		}
		return
	}
	if len(rest) < 2 {
		fmt.Fprintln(os.Stderr, "usage: gx-update check <file.gxu> | prepare <file.gxu> <dir> | apply <dir> [--no-reboot] | online-check [source] | online-get [source] <dir> | online [source]")
		os.Exit(2)
	}
	var err error
	switch rest[0] {
	case "check":
		var ver string
		var size int64
		ver, _, size, err = readGxu(rest[1], false)
		if err == nil {
			fmt.Printf("ok %s %d\n", ver, size)
		}
	case "prepare":
		if len(rest) < 3 {
			die(errors.New("prepare needs a file and a folder"))
		}
		err = prepare(rest[1], rest[2], diskOverride)
	case "apply":
		signal_ignore()
		err = apply(rest[1], diskOverride, reboot)
	default:
		err = errors.New("unknown command " + rest[0])
	}
	if err != nil {
		die(err)
	}
}

// signal_ignore: the shell that started "apply" may stop while the system
// partition is rewritten; carry on regardless.
func signal_ignore() {
	syscall.Setsid()
	for _, s := range []syscall.Signal{syscall.SIGHUP, syscall.SIGINT, syscall.SIGTERM, syscall.SIGPIPE} {
		ignoreSignal(s)
	}
}
