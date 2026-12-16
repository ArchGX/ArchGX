// SPDX-License-Identifier: GPL-3.0-or-later
// Part of ArchGX (https://github.com/ArchGX/ArchGX)

//go:build gxupdate

package main

import (
	"os"
	"os/signal"
)

func ignoreSignal(s os.Signal) { signal.Ignore(s) }
