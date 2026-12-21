// SPDX-License-Identifier: GPL-3.0-or-later
// Part of ArchGX (https://github.com/ArchGX/ArchGX)

//go:build gxupdate

// Online updates (GP2.4-beta21): the latest published GitHub release.
//
//	gx-update online-check [source]        "uptodate <latest>" | "available <version> <bytes>"
//	gx-update online-get [source] <dir>     downloads the update into <dir>, checks its
//	                                        signature: "downloaded <version> <file>"
//	gx-update online [source]               over SSH: check, download into the SD card's
//	                                        updates folder, install and restart
//
// source (optional): "owner/repo", a GitHub repository or releases API URL, or a
// direct .gxu URL (tests). Default: the ArchGX/ArchGX releases. Only the latest
// published release counts (GitHub leaves drafts and pre-releases out), so
// betas never reach the public. The .gxu signature is checked as for any file;
// HTTPS only carries it.
package main

import (
	"crypto/tls"
	"crypto/x509"
	_ "embed"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"os"
	"os/exec"
	"path/filepath"
	"regexp"
	"strconv"
	"strings"
	"time"
)

const defaultSource = "ArchGX/ArchGX"

// Mozilla's CA list (Ubuntu ca-certificates): the console has none of its own.
//
//go:embed cacerts.pem
var caPEM []byte

// buildDate (-X main.buildDate=YYYY-MM-DD): the console has no clock that
// survives a power cut, so certificates are checked at no earlier than this.
var buildDate string

func httpClient() *http.Client {
	pool := x509.NewCertPool()
	pool.AppendCertsFromPEM(caPEM)
	if extra := os.Getenv("GXUPDATE_CAFILE"); extra != "" { // tests: a proxy's own CA
		if b, err := os.ReadFile(extra); err == nil {
			pool.AppendCertsFromPEM(b)
		}
	}
	floor, _ := time.Parse("2006-01-02", buildDate)
	return &http.Client{
		Timeout: 10 * time.Minute,
		Transport: &http.Transport{
			Proxy:               http.ProxyFromEnvironment,
			DialContext:         (&net.Dialer{Timeout: 20 * time.Second}).DialContext,
			TLSHandshakeTimeout: 20 * time.Second,
			TLSClientConfig: &tls.Config{
				RootCAs: pool,
				Time: func() time.Time {
					if now := time.Now(); now.After(floor) {
						return now
					}
					return floor
				},
			},
		},
	}
}

// compareVersions: <0 if a is older than b. GP2 = GP2.0; "-betaN" comes before
// the release; anything after that ("-test") after the plain beta.
func compareVersions(a, b string) int {
	pa, pb := parseVersion(a), parseVersion(b)
	for i := 0; i < len(pa) || i < len(pb); i++ {
		var x, y int
		if i < len(pa) {
			x = pa[i]
		}
		if i < len(pb) {
			y = pb[i]
		}
		if x != y {
			if x < y {
				return -1
			}
			return 1
		}
	}
	return strings.Compare(versionSuffix(a), versionSuffix(b))
}

var verRe = regexp.MustCompile(`^GP(\d+(?:\.\d+)*)(?:-beta(\d+))?`)

// parseVersion: four numbers (major parts padded to 3) then the beta number,
// with a release counting as beta "infinity".
func parseVersion(v string) []int {
	m := verRe.FindStringSubmatch(v)
	if m == nil {
		return []int{-1}
	}
	var out []int
	for _, p := range strings.Split(m[1], ".") {
		n, _ := strconv.Atoi(p)
		out = append(out, n)
	}
	for len(out) < 3 {
		out = append(out, 0)
	}
	if m[2] == "" {
		out = append(out, 1<<30)
	} else {
		n, _ := strconv.Atoi(m[2])
		out = append(out, n)
	}
	return out
}

func versionSuffix(v string) string {
	if m := verRe.FindString(v); m != "" {
		return v[len(m):]
	}
	return v
}

func currentVersion() string {
	if v := os.Getenv("GXUPDATE_VERSION"); v != "" { // tests
		return v
	}
	b, _ := os.ReadFile("/etc/archgx-release")
	return strings.TrimPrefix(strings.TrimSpace(string(b)), "ArchGX ")
}

type release struct {
	version string // from the .gxu name (archgx-<version>.gxu), else the tag
	url     string // the .gxu download, "" if the release has none
	size    int64
	tag     string
}

// releaseAPI turns a source into the URL to ask (or a direct .gxu link).
func releaseAPI(src string) (string, bool) {
	src = strings.TrimSpace(src)
	if src == "" {
		src = defaultSource
	}
	if strings.HasSuffix(strings.ToLower(src), ".gxu") {
		return src, true
	}
	if strings.HasPrefix(src, "https://api.github.com/") || strings.HasPrefix(src, "http://") {
		return src, false
	}
	src = strings.TrimPrefix(src, "https://github.com/")
	src = strings.TrimSuffix(strings.TrimSuffix(src, "/"), ".git")
	return "https://api.github.com/repos/" + src + "/releases/latest", false
}

var gxuName = regexp.MustCompile(`^archgx-(.+)\.gxu$`)

func latestRelease(c *http.Client, src string) (release, error) {
	api, direct := releaseAPI(src)
	if direct {
		m := gxuName.FindStringSubmatch(filepath.Base(api))
		if m == nil {
			return release{}, errors.New("the update link must end in archgx-<version>.gxu")
		}
		return release{version: m[1], url: api, size: -1, tag: m[1]}, nil
	}
	req, _ := http.NewRequest("GET", api, nil)
	req.Header.Set("Accept", "application/vnd.github+json")
	req.Header.Set("User-Agent", "ArchGX/"+currentVersion())
	resp, err := c.Do(req)
	if err != nil {
		return release{}, netError(err)
	}
	defer resp.Body.Close()
	if resp.StatusCode == 404 {
		return release{}, errors.New("no published release found")
	}
	if resp.StatusCode != 200 {
		return release{}, fmt.Errorf("GitHub answered %s", resp.Status)
	}
	var r struct {
		Tag    string `json:"tag_name"`
		Assets []struct {
			Name string `json:"name"`
			URL  string `json:"browser_download_url"`
			Size int64  `json:"size"`
		} `json:"assets"`
	}
	if err := json.NewDecoder(io.LimitReader(resp.Body, 4<<20)).Decode(&r); err != nil {
		return release{}, errors.New("GitHub's answer couldn't be read")
	}
	rel := release{version: r.Tag, tag: r.Tag}
	for _, a := range r.Assets {
		if m := gxuName.FindStringSubmatch(a.Name); m != nil {
			rel.version, rel.url, rel.size = m[1], a.URL, a.Size
			break
		}
	}
	return rel, nil
}

func netError(err error) error {
	s := err.Error()
	switch {
	case strings.Contains(s, "no such host"), strings.Contains(s, "server misbehaving"),
		strings.Contains(s, "network is unreachable"), strings.Contains(s, "connection refused"):
		return errors.New("couldn't reach the internet (is WiFi on?)")
	case strings.Contains(s, "certificate"):
		return errors.New("the server's certificate wasn't accepted")
	case strings.Contains(s, "timeout"), strings.Contains(s, "deadline"):
		return errors.New("the connection timed out")
	}
	return err
}

// onlineCheck prints the state; returns the release when one is available.
func onlineCheck(c *http.Client, src string) (release, bool, error) {
	rel, err := latestRelease(c, src)
	if err != nil {
		return rel, false, err
	}
	cur := currentVersion()
	if rel.url == "" || compareVersions(rel.version, cur) <= 0 {
		fmt.Printf("uptodate %s\n", rel.tag)
		return rel, false, nil
	}
	fmt.Printf("available %s %d\n", rel.version, rel.size)
	return rel, true, nil
}

// download fetches the .gxu into dir and checks it; returns the file.
func download(c *http.Client, rel release, dir string) (string, error) {
	if err := os.MkdirAll(dir, 0755); err != nil {
		return "", err
	}
	final := filepath.Join(dir, "archgx-"+rel.version+".gxu")
	if v, _, _, err := readGxu(final, false); err == nil && v == rel.version {
		return final, nil // downloaded before (e.g. by the check at start)
	}
	part := final + ".part"
	req, _ := http.NewRequest("GET", rel.url, nil)
	req.Header.Set("User-Agent", "ArchGX/"+currentVersion())
	resp, err := c.Do(req)
	if err != nil {
		return "", netError(err)
	}
	defer resp.Body.Close()
	if resp.StatusCode != 200 {
		return "", fmt.Errorf("the download answered %s", resp.Status)
	}
	total := resp.ContentLength
	if total <= 0 {
		total = rel.size
	}
	if total > 200<<20 {
		return "", errors.New("the update file is too big")
	}
	f, err := os.Create(part)
	if err != nil {
		return "", err
	}
	var done int64
	last := -1
	buf := make([]byte, 64<<10)
	for {
		n, rerr := resp.Body.Read(buf)
		if n > 0 {
			if _, werr := f.Write(buf[:n]); werr != nil {
				f.Close()
				os.Remove(part)
				return "", fmt.Errorf("the SD card couldn't be written: %v", werr)
			}
			done += int64(n)
			if done > 200<<20 {
				f.Close()
				os.Remove(part)
				return "", errors.New("the update file is too big")
			}
			if total > 0 {
				if p := int(done * 100 / total); p != last {
					last = p
					fmt.Printf("progress download %d\n", p)
				}
			}
		}
		if rerr == io.EOF {
			break
		}
		if rerr != nil {
			f.Close()
			os.Remove(part)
			return "", netError(rerr)
		}
	}
	if err := f.Sync(); err != nil {
		f.Close()
		os.Remove(part)
		return "", err
	}
	f.Close()
	if total > 0 && done != total {
		os.Remove(part)
		return "", errors.New("the download was cut short")
	}
	ver, _, _, err := readGxu(part, false)
	if err != nil {
		os.Remove(part)
		return "", fmt.Errorf("the downloaded file isn't a valid update: %v", err)
	}
	if ver != rel.version {
		os.Remove(part)
		return "", fmt.Errorf("the downloaded file is %s, not %s", ver, rel.version)
	}
	if err := os.Rename(part, final); err != nil {
		os.Remove(part)
		return "", err
	}
	return final, nil
}

// onlineMain handles the three online commands; args after the command name.
func onlineMain(cmd string, args []string, diskOverride string, reboot bool) error {
	c := httpClient()
	src := os.Getenv("GXUPDATE_SOURCE")
	switch cmd {
	case "online-check":
		if len(args) > 0 {
			src = args[0]
		}
		_, _, err := onlineCheck(c, src)
		return err
	case "online-get":
		if len(args) == 0 {
			return errors.New("online-get needs a folder")
		}
		dir := args[len(args)-1]
		if len(args) > 1 {
			src = args[0]
		}
		rel, ok, err := onlineCheck(c, src)
		if err != nil || !ok {
			return err
		}
		file, err := download(c, rel, dir)
		if err != nil {
			return err
		}
		fmt.Printf("downloaded %s %s\n", rel.version, file)
		return nil
	case "online": // SSH: the whole update in one command
		if len(args) > 0 {
			src = args[0]
		} else if src == "" {
			if b, err := os.ReadFile("/userdata/rom/ArchGX/update-url.txt"); err == nil {
				src = strings.TrimSpace(strings.SplitN(string(b), "\n", 2)[0])
			}
		}
		fmt.Printf("running %s, checking %s\n", currentVersion(), func() string { a, _ := releaseAPI(src); return a }())
		rel, ok, err := onlineCheck(c, src)
		if err != nil || !ok {
			return err
		}
		file, err := download(c, rel, "/userdata/rom/updates")
		if err != nil {
			return err
		}
		fmt.Printf("downloaded %s %s\n", rel.version, file)
		work := "/userdata/rom/.update"
		os.RemoveAll(work)
		if err := prepare(file, work, diskOverride); err != nil {
			os.RemoveAll(work)
			return err
		}
		// write the system from a copy in RAM: the partition being rewritten is the running one
		self, _ := os.Executable()
		ram := "/tmp/gx-update-ram"
		data, err := os.ReadFile(self)
		if err == nil {
			err = os.WriteFile(ram, data, 0755)
		}
		if err != nil {
			return fmt.Errorf("couldn't copy gx-update to RAM: %v", err)
		}
		fmt.Println("writing the system: don't switch off")
		a := []string{"apply", work}
		if !reboot {
			a = append(a, "--no-reboot")
		}
		if diskOverride != "" {
			a = append(a, "--disk", diskOverride)
		}
		run := exec.Command(ram, a...)
		run.Stdout, run.Stderr = os.Stdout, os.Stderr
		return run.Run()
	}
	return errors.New("unknown command " + cmd)
}
