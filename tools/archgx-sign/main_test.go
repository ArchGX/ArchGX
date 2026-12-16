package main

import (
	"crypto/ed25519"
	"os"
	"path/filepath"
	"testing"
)

func TestSignVerify(t *testing.T) {
	d := t.TempDir()
	key, err := makeKey(filepath.Join(d, "k", "archgx-signing.key"))
	if err != nil {
		t.Fatal(err)
	}
	if k2, err := loadKey(filepath.Join(d, "k", "archgx-signing.key")); err != nil || !k2.Equal(key) {
		t.Fatal("reload", err)
	}
	src := os.Getenv("ARCHIVE")
	if src == "" {
		t.Skip("ARCHIVE not set")
	}
	b, _ := os.ReadFile(src)
	a := filepath.Join(d, filepath.Base(src))
	os.WriteFile(a, b, 0o644)
	out, err := sign(key, a)
	if err != nil {
		t.Fatal(err)
	}
	pub := key.Public().(ed25519.PublicKey)
	if v, err := Verify(out, pub); err != nil || v != "GP2.4-beta7" {
		t.Fatal(v, err)
	}
	other, _, _ := ed25519.GenerateKey(nil)
	if _, err := Verify(out, other); err == nil {
		t.Fatal("other key accepted")
	}
	g, _ := os.ReadFile(out)
	g[len(g)-100] ^= 1
	os.WriteFile(out, g, 0o644)
	if _, err := Verify(out, pub); err == nil {
		t.Fatal("tampered file accepted")
	}
	g[len(g)-100] ^= 1
	os.WriteFile(out, g[:len(g)-1], 0o644)
	if _, err := Verify(out, pub); err == nil {
		t.Fatal("short file accepted")
	}
	if _, err := makeKey(filepath.Join(d, "k", "archgx-signing.key")); err == nil {
		t.Fatal("overwrote an existing key")
	}
}
