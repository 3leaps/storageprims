// SPDX-License-Identifier: MIT OR Apache-2.0

// Package rooted implements unexported handle-relative no-links filesystem
// confinement, atomic staging, and directory scanning for the local storage
// provider. It exposes zero types through any public Go package.
package rooted

import (
	"encoding/binary"
	"errors"
	"io/fs"
	"syscall"

	"github.com/3leaps/storageprims/storage"
)

const (
	MaxKeyBytes        = 1024
	ReservedTempPrefix = ".storageprims-tmp"
)

// RootID is a 128-bit process-scoped directory identity (device+inode on Unix,
// volume+file-id on Windows) used to scope continuation tokens.
type RootID struct {
	Lo uint64
	Hi uint64
}

func (id RootID) BytesLE() [16]byte {
	var out [16]byte
	binary.LittleEndian.PutUint64(out[0:8], id.Lo)
	binary.LittleEndian.PutUint64(out[8:16], id.Hi)
	return out
}

// EntryCharger tracks listing work-ledger entries and deadlines during
// prefix resolution and directory scans.
type EntryCharger interface {
	CheckDeadline() error
	ChargeEntry() error
}

// BaseDirKind indicates whether a listing prefix base directory resolved to an
// open handle or an empty result (absent or regular-file prefix).
type BaseDirKind uint8

const (
	BaseDirEmpty BaseDirKind = iota
	BaseDirReady
)

// ScannedEntryKind classifies a directory entry returned by DirScanner.
type ScannedEntryKind uint8

const (
	ScanExcluded ScannedEntryKind = iota
	ScanFile
	ScanDirectory
	ScanUnsupported
)

// ScannedEntry describes one directory entry observed during a scan.
type ScannedEntry struct {
	Kind   ScannedEntryKind
	Name   string
	Reason string
}

// CandidateStatKind classifies the result of handle-relative file metadata
// verification before emitting an ObjectSummary.
type CandidateStatKind uint8

const (
	StatMissing CandidateStatKind = iota
	StatFile
	StatNotRegular
)

// CandidateStat holds verified regular-file metadata for a listing candidate.
type CandidateStat struct {
	Kind         CandidateStatKind
	Size         uint64
	LastModified *string
}

// OSError maps a raw OS/filesystem error to a path-free *storage.StorageError.
func OSError(err error, op storage.StorageOperation) *storage.StorageError {
	return OSErrorKey(err, op, nil)
}

// OSErrorKey maps a raw OS/filesystem error to a path-free *storage.StorageError
// while retaining a caller-validated relative object key where appropriate.
// It never attaches os.PathError, os.LinkError, or raw OS path strings.
func OSErrorKey(err error, op storage.StorageOperation, validatedKey *string) *storage.StorageError {
	if errors.Is(err, fs.ErrNotExist) {
		rel := "[relative object]"
		if validatedKey != nil {
			rel = *validatedKey
		}
		return storage.NewNotFoundError(storage.ProviderLocal, op, rel)
	}
	if errors.Is(err, fs.ErrPermission) {
		return storage.NewAccessDeniedError(storage.ProviderLocal, op, validatedKey, "contained filesystem access denied")
	}
	var errno syscall.Errno
	if errors.As(err, &errno) && errno != 0 {
		return storage.NewIOError(&op, errno)
	}
	return storage.NewIOError(&op, errors.New("contained filesystem operation failed"))
}

// NonRegularObjectError returns the canonical InvalidArgument error for
// non-regular filesystem entries (directories, FIFOs, sockets, device nodes).
func NonRegularObjectError(op storage.StorageOperation) *storage.StorageError {
	return storage.NewInvalidArgumentError(&op, "key", "local byte objects must be regular files")
}

// SymlinkRefusedError returns the canonical path-free IO error for refused
// symlinks, junctions, and reparse points.
func SymlinkRefusedError(op storage.StorageOperation) *storage.StorageError {
	return storage.NewIOError(&op, errors.New("contained symlink or reparse point refused"))
}
