// SPDX-License-Identifier: MIT OR Apache-2.0

//go:build darwin

package rooted

import (
	"bytes"
	"runtime"
	"unsafe"

	"golang.org/x/sys/unix"
)

func matchesExactLeafCase(parentFd, dirFd int, expectedComponent string, charger EntryCharger) (bool, error) {
	var buf [unix.PathMax]byte
	_, err := unix.FcntlInt(uintptr(dirFd), unix.F_GETPATH, int(uintptr(unsafe.Pointer(&buf[0]))))
	runtime.KeepAlive(&buf)
	if err == nil {
		end := bytes.IndexByte(buf[:], 0)
		if end < 0 {
			end = len(buf)
		}
		raw := bytes.TrimSuffix(buf[:end], []byte("/"))
		leaf := raw
		if slash := bytes.LastIndexByte(raw, '/'); slash >= 0 {
			leaf = raw[slash+1:]
		}
		return string(leaf) == expectedComponent, nil
	}

	var childStat unix.Stat_t
	if stErr := unix.Fstat(dirFd, &childStat); stErr != nil {
		return false, OSError(stErr, "list")
	}
	return scanParentForExactLeaf(parentFd, &childStat, expectedComponent, charger)
}
