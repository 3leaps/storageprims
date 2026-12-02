// SPDX-License-Identifier: MIT OR Apache-2.0

//go:build unix && !darwin

package rooted

import (
	"errors"
	"strings"
	"syscall"

	"golang.org/x/sys/unix"

	"github.com/3leaps/storageprims/storage"
)

func matchesExactLeafCase(parentFd, dirFd int, expectedComponent string, charger EntryCharger) (bool, error) {
	var childStat unix.Stat_t
	if err := unix.Fstat(dirFd, &childStat); err != nil {
		return false, OSError(err, storage.OpList)
	}

	if isPlainASCII(expectedComponent) && !strings.HasSuffix(expectedComponent, ".") && !strings.HasSuffix(expectedComponent, " ") {
		alphaIdx := -1
		for i := 0; i < len(expectedComponent); i++ {
			b := expectedComponent[i]
			if (b >= 'a' && b <= 'z') || (b >= 'A' && b <= 'Z') {
				alphaIdx = i
				break
			}
		}
		if alphaIdx < 0 {
			return true, nil
		}
		flipped := []byte(expectedComponent)
		flipped[alphaIdx] ^= 0x20
		var altStat unix.Stat_t
		err := unix.Fstatat(parentFd, string(flipped), &altStat, unix.AT_SYMLINK_NOFOLLOW)
		if errors.Is(err, syscall.ENOENT) {
			return true, nil
		}
		if err == nil {
			if uint64(altStat.Dev) != uint64(childStat.Dev) || uint64(altStat.Ino) != uint64(childStat.Ino) {
				return true, nil
			}
		} else {
			return false, OSError(err, storage.OpList)
		}
	}

	return scanParentForExactLeaf(parentFd, &childStat, expectedComponent, charger)
}

func isPlainASCII(s string) bool {
	for i := 0; i < len(s); i++ {
		if s[i] >= 0x80 {
			return false
		}
	}
	return true
}
