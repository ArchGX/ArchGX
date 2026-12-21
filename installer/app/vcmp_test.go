//go:build gxupdate

package main

import "testing"

func TestCompareVersions(t *testing.T) {
	cases := []struct {
		a, b string
		w    int
	}{
		{"GP2.3", "GP2.4-beta21", -1}, {"GP2.4", "GP2.4-beta21", 1}, {"GP2.5", "GP2.4", 1},
		{"GP2", "GP2.0", 0}, {"GP2.4-beta21-test", "GP2.4-beta21", 1}, {"GP2.4-beta9", "GP2.4-beta21", -1},
		{"GP10", "GP2.9", 1}, {"GP2.4-beta21", "GP2.4-beta21", 0},
	}
	for _, c := range cases {
		if g := compareVersions(c.a, c.b); (g > 0) != (c.w > 0) || (g < 0) != (c.w < 0) {
			t.Errorf("%s vs %s = %d, want %d", c.a, c.b, g, c.w)
		}
	}
}
