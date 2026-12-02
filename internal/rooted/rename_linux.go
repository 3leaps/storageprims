// SPDX-License-Identifier: MIT OR Apache-2.0

//go:build linux || android

package rooted

import (
	"errors"
	"runtime"
	"syscall"

	"golang.org/x/sys/unix"

	"github.com/3leaps/storageprims/storage"
)

const unixSupportsCreateOnly = true

func (s *StagedPut) publishCreateOnly(key string, op storage.StorageOperation) (storage.CommitKnowledge, *storage.StorageError) {
	rawParent := int(s.parent.Fd())
	err := unix.Renameat2(rawParent, s.tempName, rawParent, s.leafName, unix.RENAME_NOREPLACE)
	if err == nil {
		runtime.KeepAlive(s.parent)
		s.armedCleanup = false
		return storage.CommitCommitted, nil
	}
	if errors.Is(err, syscall.EEXIST) {
		var st unix.Stat_t
		if unix.Fstatat(rawParent, s.leafName, &st, unix.AT_SYMLINK_NOFOLLOW) == nil {
			switch st.Mode & unix.S_IFMT {
			case unix.S_IFREG:
			case unix.S_IFLNK:
				runtime.KeepAlive(s.parent)
				return storage.CommitNotCommitted, SymlinkRefusedError(op)
			default:
				runtime.KeepAlive(s.parent)
				return storage.CommitNotCommitted, NonRegularObjectError(op)
			}
		}
		runtime.KeepAlive(s.parent)
		return storage.CommitNotCommitted, storage.NewConflictError(
			storage.ProviderLocal,
			op,
			&key,
			storage.ConflictAlreadyExists,
			"destination object already exists",
		)
	}
	runtime.KeepAlive(s.parent)
	if errors.Is(err, syscall.ENOSYS) || errors.Is(err, syscall.EINVAL) ||
		errors.Is(err, syscall.ENOTSUP) || errors.Is(err, syscall.EOPNOTSUPP) {
		return storage.CommitNotCommitted, storage.NewProviderUnavailableError(
			storage.ProviderLocal,
			op,
			"atomic create-only rename is unavailable on this filesystem",
		)
	}
	return s.classifyRenameFailure(err, key, op)
}
