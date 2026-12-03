// SPDX-License-Identifier: MIT OR Apache-2.0

//go:build unix

package rooted

import (
	"errors"
	"os"
	"runtime"
	"strings"
	"syscall"
	"unicode/utf8"

	"golang.org/x/sys/unix"

	"github.com/3leaps/storageprims/storage"
)

// Root retains an opened, O_NOFOLLOW-verified directory descriptor and os.Root
// handle for handle-relative containment.
type Root struct {
	osRoot  *os.Root
	dirFile *os.File
	rootID  RootID
}

// DirHandle wraps a close-on-exec directory descriptor opened relative to Root.
type DirHandle struct {
	file *os.File
}

// Close releases the underlying directory descriptor.
func (d *DirHandle) Close() error {
	if d == nil || d.file == nil {
		return nil
	}
	err := d.file.Close()
	d.file = nil
	return err
}

// DirScanner streams raw directory entries from an opened directory descriptor
// without resolving paths against process CWD.
type DirScanner struct {
	parentFd *os.File
	streamFd *os.File
	buf      []byte
	bufPos   int
	bufEnd   int
	names    []string
	nameIdx  int
	eof      bool
}

// Close releases the scanner's directory descriptor.
func (s *DirScanner) Close() error {
	if s == nil || s.streamFd == nil {
		return nil
	}
	err := s.streamFd.Close()
	s.streamFd = nil
	s.parentFd = nil
	return err
}

// StagedPut owns a temporary staging file created exclusively in its opened
// destination parent directory.
type StagedPut struct {
	parent       *os.File
	tempName     string
	leafName     string
	file         *os.File
	armedCleanup bool
}

// Open opens path as a confined local storage root without following a symlink
// at the final root component.
func Open(path string) (*Root, *storage.StorageError) {
	sanitized, stErr := sanitizeUnixRootPath(path)
	if stErr != nil {
		return nil, stErr
	}

	fd, err := unix.Open(sanitized, unix.O_RDONLY|unix.O_DIRECTORY|unix.O_NOFOLLOW|unix.O_CLOEXEC, 0)
	if err != nil {
		if errors.Is(err, syscall.ELOOP) || errors.Is(err, syscall.EMLINK) {
			return nil, SymlinkRefusedError(storage.OpProbe)
		}
		if errors.Is(err, syscall.ENOTDIR) {
			// Distinguish symlink root returning ENOTDIR on BSD/macOS O_DIRECTORY|O_NOFOLLOW.
			var lst unix.Stat_t
			if unix.Fstatat(unix.AT_FDCWD, sanitized, &lst, unix.AT_SYMLINK_NOFOLLOW) == nil &&
				(lst.Mode&unix.S_IFMT) == unix.S_IFLNK {
				return nil, SymlinkRefusedError(storage.OpProbe)
			}
			op := storage.OpProbe
			return nil, storage.NewInvalidArgumentError(&op, "root", "configured local root must be a directory")
		}
		return nil, OSError(err, storage.OpProbe)
	}

	var st unix.Stat_t
	if err := unix.Fstat(fd, &st); err != nil {
		_ = unix.Close(fd)
		return nil, OSError(err, storage.OpProbe)
	}
	if (st.Mode & unix.S_IFMT) != unix.S_IFDIR {
		_ = unix.Close(fd)
		op := storage.OpProbe
		return nil, storage.NewInvalidArgumentError(&op, "root", "configured local root must be a directory")
	}

	osRoot, err := os.OpenRoot(sanitized)
	if err != nil {
		_ = unix.Close(fd)
		return nil, OSError(err, storage.OpProbe)
	}
	rootInfo, err := osRoot.Stat(".")
	if err != nil {
		_ = osRoot.Close()
		_ = unix.Close(fd)
		return nil, OSError(err, storage.OpProbe)
	}
	if sysStat, ok := rootInfo.Sys().(*syscall.Stat_t); !ok ||
		sysStat.Dev != st.Dev ||
		sysStat.Ino != st.Ino {
		_ = osRoot.Close()
		_ = unix.Close(fd)
		return nil, SymlinkRefusedError(storage.OpProbe)
	}

	return &Root{
		osRoot:  osRoot,
		dirFile: os.NewFile(uintptr(fd), "storageprims-root"),
		rootID: RootID{
			Lo: uint64(st.Ino),
			Hi: uint64(st.Dev), // #nosec G115 -- raw OS st_dev bit-pattern identifier
		},
	}, nil
}

// SupportsCreateOnly reports whether atomic no-replace rename is available on
// this build target.
func SupportsCreateOnly() bool { return unixSupportsCreateOnly }

// ID returns the process/device/inode identity of r.
func (r *Root) ID() RootID { return r.rootID }

// Close releases the retained os.Root and directory descriptors.
func (r *Root) Close() error {
	var firstErr error
	if r.osRoot != nil {
		if err := r.osRoot.Close(); err != nil && firstErr == nil {
			firstErr = err
		}
		r.osRoot = nil
	}
	if r.dirFile != nil {
		if err := r.dirFile.Close(); err != nil && firstErr == nil {
			firstErr = err
		}
		r.dirFile = nil
	}
	return firstErr
}

// Probe verifies that the retained root directory descriptor remains a valid
// reachable directory.
func (r *Root) Probe() *storage.StorageError {
	rawRoot := int(r.dirFile.Fd())
	curFd, err := unix.Openat(rawRoot, ".", unix.O_RDONLY|unix.O_DIRECTORY|unix.O_NOFOLLOW|unix.O_CLOEXEC, 0)
	runtime.KeepAlive(r.dirFile)
	if err != nil {
		return OSError(err, storage.OpProbe)
	}
	defer func() { _ = unix.Close(curFd) }()

	var st unix.Stat_t
	if err := unix.Fstat(curFd, &st); err != nil {
		return OSError(err, storage.OpProbe)
	}
	if (st.Mode & unix.S_IFMT) != unix.S_IFDIR {
		op := storage.OpProbe
		return storage.NewInvalidArgumentError(&op, "root", "configured local root must be a directory")
	}
	return nil
}

func (r *Root) dupRoot(op storage.StorageOperation, key *string) (*os.File, *storage.StorageError) {
	rawRoot := int(r.dirFile.Fd())
	dupFd, err := unix.FcntlInt(uintptr(rawRoot), unix.F_DUPFD_CLOEXEC, 0)
	runtime.KeepAlive(r.dirFile)
	if err != nil {
		return nil, OSErrorKey(err, op, key)
	}
	return os.NewFile(uintptr(dupFd), "storageprims-dir"), nil
}

// Parent resolves all directory components of key without following symlinks
// and returns an owned parent directory file and leaf name.
func (r *Root) Parent(key string, op storage.StorageOperation) (*os.File, string, *storage.StorageError) {
	if stErr := ValidateKey(key, op); stErr != nil {
		return nil, "", stErr
	}
	parts := strings.Split(key, "/")
	dir, stErr := r.dupRoot(op, &key)
	if stErr != nil {
		return nil, "", stErr
	}
	for i := 0; i < len(parts)-1; i++ {
		part := parts[i]
		rawDir := int(dir.Fd())
		childFd, err := unix.Openat(rawDir, part, unix.O_RDONLY|unix.O_DIRECTORY|unix.O_NOFOLLOW|unix.O_CLOEXEC, 0)
		runtime.KeepAlive(dir)
		_ = dir.Close()
		if err != nil {
			return nil, "", mapAncestorOpenErr(err, op, key)
		}
		dir = os.NewFile(uintptr(childFd), "storageprims-dir")
	}
	return dir, parts[len(parts)-1], nil
}

// OpenRead opens an existing regular file handle-relatively (non-blocking at
// open time so FIFOs are refused immediately without blocking) and returns the
// opened file and its ObjectMetadata.
func (r *Root) OpenRead(key string, op storage.StorageOperation) (*os.File, storage.ObjectMetadata, *storage.StorageError) {
	parent, leaf, stErr := r.Parent(key, op)
	if stErr != nil {
		return nil, storage.ObjectMetadata{}, stErr
	}
	defer func() { _ = parent.Close() }()

	rawParent := int(parent.Fd())
	fd, err := unix.Openat(rawParent, leaf, unix.O_RDONLY|unix.O_NOFOLLOW|unix.O_NONBLOCK|unix.O_CLOEXEC, 0)
	if err != nil {
		mapped := mapLeafOpenErr(err, rawParent, leaf, op, key)
		runtime.KeepAlive(parent)
		return nil, storage.ObjectMetadata{}, mapped
	}
	runtime.KeepAlive(parent)

	var st unix.Stat_t
	if err := unix.Fstat(fd, &st); err != nil {
		_ = unix.Close(fd)
		return nil, storage.ObjectMetadata{}, OSErrorKey(err, op, &key)
	}
	if (st.Mode & unix.S_IFMT) != unix.S_IFREG {
		_ = unix.Close(fd)
		return nil, storage.ObjectMetadata{}, NonRegularObjectError(op)
	}
	_, _ = unix.FcntlInt(uintptr(fd), unix.F_SETFL, unix.O_RDONLY)

	meta, metaErr := statToObjectMetadata(key, &st, op)
	if metaErr != nil {
		_ = unix.Close(fd)
		return nil, storage.ObjectMetadata{}, metaErr
	}
	return os.NewFile(uintptr(fd), "storageprims-read"), meta, nil
}

// HeadMetadata queries metadata for a regular file without following symlinks.
func (r *Root) HeadMetadata(key string) (storage.ObjectMetadata, *storage.StorageError) {
	parent, leaf, stErr := r.Parent(key, storage.OpHead)
	if stErr != nil {
		return storage.ObjectMetadata{}, stErr
	}
	defer func() { _ = parent.Close() }()

	rawParent := int(parent.Fd())
	var st unix.Stat_t
	err := unix.Fstatat(rawParent, leaf, &st, unix.AT_SYMLINK_NOFOLLOW)
	runtime.KeepAlive(parent)
	if err != nil {
		return storage.ObjectMetadata{}, OSErrorKey(err, storage.OpHead, &key)
	}
	switch st.Mode & unix.S_IFMT {
	case unix.S_IFREG:
		return statToObjectMetadata(key, &st, storage.OpHead)
	case unix.S_IFLNK:
		return storage.ObjectMetadata{}, SymlinkRefusedError(storage.OpHead)
	default:
		return storage.ObjectMetadata{}, NonRegularObjectError(storage.OpHead)
	}
}

// DeleteObject unlinks a regular file if present (idempotent on ENOENT,
// refusing symlinks and non-regular entries) and fsyncs its parent directory.
func (r *Root) DeleteObject(key string) *storage.StorageError {
	if stErr := ValidateKey(key, storage.OpDelete); stErr != nil {
		return stErr
	}
	parts := strings.Split(key, "/")
	dir, stErr := r.dupRoot(storage.OpDelete, &key)
	if stErr != nil {
		return stErr
	}
	defer func() {
		if dir != nil {
			_ = dir.Close()
		}
	}()

	for i := 0; i < len(parts)-1; i++ {
		part := parts[i]
		rawDir := int(dir.Fd())
		childFd, err := unix.Openat(rawDir, part, unix.O_RDONLY|unix.O_DIRECTORY|unix.O_NOFOLLOW|unix.O_CLOEXEC, 0)
		runtime.KeepAlive(dir)
		_ = dir.Close()
		dir = nil
		if err != nil {
			if errors.Is(err, syscall.ENOENT) {
				return nil
			}
			return mapAncestorOpenErr(err, storage.OpDelete, key)
		}
		dir = os.NewFile(uintptr(childFd), "storageprims-dir")
	}

	leaf := parts[len(parts)-1]
	rawDir := int(dir.Fd())
	var st unix.Stat_t
	if err := unix.Fstatat(rawDir, leaf, &st, unix.AT_SYMLINK_NOFOLLOW); err != nil {
		runtime.KeepAlive(dir)
		if errors.Is(err, syscall.ENOENT) {
			return nil
		}
		return OSErrorKey(err, storage.OpDelete, &key)
	}
	switch st.Mode & unix.S_IFMT {
	case unix.S_IFREG:
	case unix.S_IFLNK:
		return SymlinkRefusedError(storage.OpDelete)
	default:
		return NonRegularObjectError(storage.OpDelete)
	}

	if err := unix.Unlinkat(rawDir, leaf, 0); err != nil {
		runtime.KeepAlive(dir)
		if errors.Is(err, syscall.ENOENT) {
			return nil
		}
		return OSErrorKey(err, storage.OpDelete, &key)
	}
	if err := unix.Fsync(rawDir); err != nil {
		runtime.KeepAlive(dir)
		return OSErrorKey(err, storage.OpDelete, &key)
	}
	runtime.KeepAlive(dir)
	return nil
}

// CreateStagedPut creates intermediate directories (if needed) and allocates an
// exclusive 0o600 `.storageprims-tmp-*` staging file in the destination parent.
func (r *Root) CreateStagedPut(key string, op storage.StorageOperation) (*StagedPut, *storage.StorageError) {
	if stErr := ValidateKey(key, op); stErr != nil {
		return nil, stErr
	}
	parentDir, stErr := r.ensureParentDirs(key, op)
	if stErr != nil {
		return nil, stErr
	}
	leafName := key
	if idx := strings.LastIndexByte(key, '/'); idx >= 0 {
		leafName = key[idx+1:]
	}

	rawParent := int(parentDir.Fd())
	for range 8 {
		tempName, genErr := GenerateTempName(op)
		if genErr != nil {
			_ = parentDir.Close()
			return nil, genErr
		}
		fd, err := unix.Openat(
			rawParent,
			tempName,
			unix.O_WRONLY|unix.O_CREAT|unix.O_EXCL|unix.O_NOFOLLOW|unix.O_CLOEXEC,
			0o600,
		)
		if err == nil {
			runtime.KeepAlive(parentDir)
			return &StagedPut{
				parent:       parentDir,
				tempName:     tempName,
				leafName:     leafName,
				file:         os.NewFile(uintptr(fd), "storageprims-staged"),
				armedCleanup: true,
			}, nil
		}
		if errors.Is(err, syscall.EEXIST) {
			continue
		}
		runtime.KeepAlive(parentDir)
		_ = parentDir.Close()
		return nil, OSErrorKey(err, op, &key)
	}
	runtime.KeepAlive(parentDir)
	_ = parentDir.Close()
	return nil, storage.NewIOError(&op, errors.New("unable to allocate unique staging entry"))
}

// CreateStagedPutWithTempName is exposed inside internal/rooted for unit tests
// verifying collision refusal on preexisting temp names.
func (r *Root) CreateStagedPutWithTempName(key, tempName string, op storage.StorageOperation) (*StagedPut, *storage.StorageError) {
	if stErr := ValidateKey(key, op); stErr != nil {
		return nil, stErr
	}
	parentDir, stErr := r.ensureParentDirs(key, op)
	if stErr != nil {
		return nil, stErr
	}
	leafName := key
	if idx := strings.LastIndexByte(key, '/'); idx >= 0 {
		leafName = key[idx+1:]
	}
	rawParent := int(parentDir.Fd())
	fd, err := unix.Openat(
		rawParent,
		tempName,
		unix.O_WRONLY|unix.O_CREAT|unix.O_EXCL|unix.O_NOFOLLOW|unix.O_CLOEXEC,
		0o600,
	)
	runtime.KeepAlive(parentDir)
	if err != nil {
		_ = parentDir.Close()
		return nil, OSErrorKey(err, op, &key)
	}
	return &StagedPut{
		parent:       parentDir,
		tempName:     tempName,
		leafName:     leafName,
		file:         os.NewFile(uintptr(fd), "storageprims-staged"),
		armedCleanup: true,
	}, nil
}

func (r *Root) ensureParentDirs(key string, op storage.StorageOperation) (*os.File, *storage.StorageError) {
	parts := strings.Split(key, "/")
	dir, stErr := r.dupRoot(op, &key)
	if stErr != nil {
		return nil, stErr
	}
	for i := 0; i < len(parts)-1; i++ {
		part := parts[i]
		rawDir := int(dir.Fd())
		childFd, err := unix.Openat(rawDir, part, unix.O_RDONLY|unix.O_DIRECTORY|unix.O_NOFOLLOW|unix.O_CLOEXEC, 0)
		if err != nil {
			if errors.Is(err, syscall.ENOENT) {
				created := false
				if mkErr := unix.Mkdirat(rawDir, part, 0o755); mkErr == nil {
					created = true
				} else if !errors.Is(mkErr, syscall.EEXIST) {
					runtime.KeepAlive(dir)
					_ = dir.Close()
					return nil, OSErrorKey(mkErr, op, &key)
				}
				openedFd, openErr := unix.Openat(rawDir, part, unix.O_RDONLY|unix.O_DIRECTORY|unix.O_NOFOLLOW|unix.O_CLOEXEC, 0)
				if openErr != nil {
					runtime.KeepAlive(dir)
					_ = dir.Close()
					return nil, mapAncestorOpenErr(openErr, op, key)
				}
				if created {
					if syncErr := unix.Fsync(rawDir); syncErr != nil {
						runtime.KeepAlive(dir)
						_ = unix.Close(openedFd)
						_ = dir.Close()
						return nil, OSErrorKey(syncErr, op, &key)
					}
				}
				runtime.KeepAlive(dir)
				_ = dir.Close()
				dir = os.NewFile(uintptr(openedFd), "storageprims-dir")
				continue
			}
			runtime.KeepAlive(dir)
			_ = dir.Close()
			return nil, mapAncestorOpenErr(err, op, key)
		}
		runtime.KeepAlive(dir)
		_ = dir.Close()
		dir = os.NewFile(uintptr(childFd), "storageprims-dir")
	}
	return dir, nil
}

// ResolveListBase resolves complete directory components of a list prefix
// without following symlinks and verifies exact component casing on
// case-insensitive volumes.
func (r *Root) ResolveListBase(components []string, charger EntryCharger) (BaseDirKind, *DirHandle, error) {
	dir, stErr := r.dupRoot(storage.OpList, nil)
	if stErr != nil {
		return BaseDirEmpty, nil, stErr
	}
	for _, part := range components {
		if err := charger.CheckDeadline(); err != nil {
			_ = dir.Close()
			return BaseDirEmpty, nil, err
		}
		rawDir := int(dir.Fd())
		childFd, err := unix.Openat(rawDir, part, unix.O_RDONLY|unix.O_DIRECTORY|unix.O_NOFOLLOW|unix.O_CLOEXEC, 0)
		if err == nil {
			childFile := os.NewFile(uintptr(childFd), "storageprims-dir")
			matched, matchErr := matchesExactLeafCase(rawDir, int(childFile.Fd()), part, charger)
			runtime.KeepAlive(dir)
			runtime.KeepAlive(childFile)
			_ = dir.Close()
			if matchErr != nil {
				_ = childFile.Close()
				return BaseDirEmpty, nil, matchErr
			}
			if !matched {
				_ = childFile.Close()
				return BaseDirEmpty, nil, nil
			}
			dir = childFile
			continue
		}
		if errors.Is(err, syscall.ENOENT) {
			runtime.KeepAlive(dir)
			_ = dir.Close()
			return BaseDirEmpty, nil, nil
		}
		if errors.Is(err, syscall.ENOTDIR) {
			var lst unix.Stat_t
			statErr := unix.Fstatat(rawDir, part, &lst, unix.AT_SYMLINK_NOFOLLOW)
			runtime.KeepAlive(dir)
			_ = dir.Close()
			if statErr != nil {
				if errors.Is(statErr, syscall.ENOENT) {
					return BaseDirEmpty, nil, nil
				}
				return BaseDirEmpty, nil, OSError(statErr, storage.OpList)
			}
			switch lst.Mode & unix.S_IFMT {
			case unix.S_IFREG:
				return BaseDirEmpty, nil, nil
			case unix.S_IFLNK:
				return BaseDirEmpty, nil, SymlinkRefusedError(storage.OpList)
			default:
				return BaseDirEmpty, nil, NonRegularObjectError(storage.OpList)
			}
		}
		runtime.KeepAlive(dir)
		_ = dir.Close()
		if errors.Is(err, syscall.ELOOP) || errors.Is(err, syscall.EMLINK) {
			return BaseDirEmpty, nil, SymlinkRefusedError(storage.OpList)
		}
		return BaseDirEmpty, nil, OSError(err, storage.OpList)
	}
	return BaseDirReady, &DirHandle{file: dir}, nil
}

// ReopenBranch reopens a relative descendant directory path from d without
// holding open descriptors for every ancestor depth.
func (d *DirHandle) ReopenBranch(relComponents []string) (*DirHandle, *storage.StorageError) {
	rawBase := int(d.file.Fd())
	dupFd, err := unix.FcntlInt(uintptr(rawBase), unix.F_DUPFD_CLOEXEC, 0)
	runtime.KeepAlive(d.file)
	if err != nil {
		return nil, OSError(err, storage.OpList)
	}
	cur := os.NewFile(uintptr(dupFd), "storageprims-dir")
	for _, part := range relComponents {
		rawCur := int(cur.Fd())
		nextFd, openErr := unix.Openat(rawCur, part, unix.O_RDONLY|unix.O_DIRECTORY|unix.O_NOFOLLOW|unix.O_CLOEXEC, 0)
		runtime.KeepAlive(cur)
		_ = cur.Close()
		if openErr != nil {
			if errors.Is(openErr, syscall.ENOENT) {
				return nil, nil
			}
			if errors.Is(openErr, syscall.ELOOP) || errors.Is(openErr, syscall.EMLINK) {
				return nil, SymlinkRefusedError(storage.OpList)
			}
			if errors.Is(openErr, syscall.ENOTDIR) {
				prov := storage.ProviderLocal
				op := storage.OpList
				return nil, storage.NewOtherError(&prov, &op, "directory branch changed to non-directory or symlink during listing", nil)
			}
			return nil, OSError(openErr, storage.OpList)
		}
		cur = os.NewFile(uintptr(nextFd), "storageprims-dir")
	}
	return &DirHandle{file: cur}, nil
}

// OpenScanner opens a raw directory entry scanner on d.
func (d *DirHandle) OpenScanner() (*DirScanner, *storage.StorageError) {
	rawBase := int(d.file.Fd())
	streamFd, err := unix.Openat(rawBase, ".", unix.O_RDONLY|unix.O_DIRECTORY|unix.O_NOFOLLOW|unix.O_CLOEXEC, 0)
	runtime.KeepAlive(d.file)
	if err != nil {
		return nil, OSError(err, storage.OpList)
	}
	return &DirScanner{
		parentFd: d.file,
		streamFd: os.NewFile(uintptr(streamFd), "storageprims-scan"),
		buf:      make([]byte, 8192),
	}, nil
}

// StatCandidateFile verifies that name is still a regular file on d and
// returns its size and RFC3339 mtime.
func (d *DirHandle) StatCandidateFile(name string) (CandidateStat, *storage.StorageError) {
	rawDir := int(d.file.Fd())
	var st unix.Stat_t
	err := unix.Fstatat(rawDir, name, &st, unix.AT_SYMLINK_NOFOLLOW)
	runtime.KeepAlive(d.file)
	if err != nil {
		if errors.Is(err, syscall.ENOENT) {
			return CandidateStat{Kind: StatMissing}, nil
		}
		return CandidateStat{}, OSError(err, storage.OpList)
	}
	if (st.Mode & unix.S_IFMT) != unix.S_IFREG {
		return CandidateStat{Kind: StatNotRegular}, nil
	}
	if st.Size < 0 {
		op := storage.OpList
		return CandidateStat{}, storage.NewIOError(&op, errors.New("negative regular file size reported by filesystem"))
	}
	return CandidateStat{
		Kind:         StatFile,
		Size:         uint64(st.Size),
		LastModified: statMtimeRFC3339(&st),
	}, nil
}

// NextEntry reads and classifies the next non-dot directory entry.
func (s *DirScanner) NextEntry() (*ScannedEntry, *storage.StorageError) {
	for {
		for s.nameIdx >= len(s.names) {
			s.names = s.names[:0]
			s.nameIdx = 0
			if s.bufPos >= s.bufEnd {
				if s.eof {
					return nil, nil
				}
				rawStream := int(s.streamFd.Fd())
				n, err := unix.ReadDirent(rawStream, s.buf)
				runtime.KeepAlive(s.streamFd)
				if err != nil {
					if errors.Is(err, syscall.EINTR) {
						continue
					}
					return nil, OSError(err, storage.OpList)
				}
				if n <= 0 {
					s.eof = true
					return nil, nil
				}
				s.bufPos = 0
				s.bufEnd = n
			}
			consumed, _, newNames := unix.ParseDirent(s.buf[s.bufPos:s.bufEnd], 64, s.names)
			if consumed <= 0 {
				// Defensive guard against malformed zero-progress buffer tail.
				s.bufPos = s.bufEnd
				continue
			}
			s.bufPos += consumed
			s.names = newNames
		}

		name := s.names[s.nameIdx]
		s.nameIdx++
		if name == "." || name == ".." {
			continue
		}
		if !utf8.ValidString(name) {
			return &ScannedEntry{
				Kind:   ScanUnsupported,
				Reason: "non-UTF-8 directory entry encountered during listing",
			}, nil
		}
		if IsReservedSegment(name) {
			return &ScannedEntry{Kind: ScanExcluded}, nil
		}
		if !IsRepresentableSegment(name) {
			return &ScannedEntry{
				Kind:   ScanUnsupported,
				Reason: "unrepresentable directory entry encountered during listing",
			}, nil
		}

		rawParent := int(s.parentFd.Fd())
		var st unix.Stat_t
		err := unix.Fstatat(rawParent, name, &st, unix.AT_SYMLINK_NOFOLLOW)
		runtime.KeepAlive(s.parentFd)
		if err != nil {
			if errors.Is(err, syscall.ENOENT) {
				return &ScannedEntry{Kind: ScanExcluded}, nil
			}
			return nil, OSError(err, storage.OpList)
		}
		switch st.Mode & unix.S_IFMT {
		case unix.S_IFREG:
			return &ScannedEntry{Kind: ScanFile, Name: name}, nil
		case unix.S_IFDIR:
			return &ScannedEntry{Kind: ScanDirectory, Name: name}, nil
		default:
			return &ScannedEntry{
				Kind:   ScanUnsupported,
				Reason: "non-regular or symlink entry encountered during listing",
			}, nil
		}
	}
}

// File returns the open staged temporary file for writing.
func (s *StagedPut) File() *os.File { return s.file }

// TempName returns the staging entry filename inside its parent directory.
func (s *StagedPut) TempName() string { return s.tempName }

// SyncTemp flushes kernel buffers for the staged temporary file.
func (s *StagedPut) SyncTemp(key string, op storage.StorageOperation) *storage.StorageError {
	if s.file == nil {
		return storage.NewIOError(&op, errors.New("staged temporary file already closed"))
	}
	if err := s.file.Sync(); err != nil {
		return OSErrorKey(err, op, &key)
	}
	return nil
}

// Publish atomically renames the staged temporary file to its destination leaf
// on the retained parent directory descriptor.
func (s *StagedPut) Publish(key string, createOnly bool, op storage.StorageOperation) (storage.CommitKnowledge, *storage.StorageError) {
	if s.file != nil {
		_ = s.file.Close()
		s.file = nil
	}
	if createOnly {
		return s.publishCreateOnly(key, op)
	}

	rawParent := int(s.parent.Fd())
	var st unix.Stat_t
	if err := unix.Fstatat(rawParent, s.leafName, &st, unix.AT_SYMLINK_NOFOLLOW); err == nil {
		switch st.Mode & unix.S_IFMT {
		case unix.S_IFREG:
		case unix.S_IFLNK:
			runtime.KeepAlive(s.parent)
			return storage.CommitNotCommitted, SymlinkRefusedError(op)
		default:
			runtime.KeepAlive(s.parent)
			return storage.CommitNotCommitted, NonRegularObjectError(op)
		}
	} else if !errors.Is(err, syscall.ENOENT) {
		runtime.KeepAlive(s.parent)
		return storage.CommitNotCommitted, OSErrorKey(err, op, &key)
	}

	err := unix.Renameat(rawParent, s.tempName, rawParent, s.leafName)
	runtime.KeepAlive(s.parent)
	if err == nil {
		s.armedCleanup = false
		return storage.CommitCommitted, nil
	}
	return s.classifyRenameFailure(err, key, op)
}

func (s *StagedPut) classifyRenameFailure(err error, key string, op storage.StorageOperation) (storage.CommitKnowledge, *storage.StorageError) {
	var errno syscall.Errno
	detUncommitted := errors.As(err, &errno) && (errno == syscall.EACCES ||
		errno == syscall.EPERM ||
		errno == syscall.EROFS ||
		errno == syscall.ENOSPC ||
		errno == syscall.EDQUOT ||
		errno == syscall.ENAMETOOLONG ||
		errno == syscall.ENOTDIR ||
		errno == syscall.EISDIR ||
		errno == syscall.ELOOP ||
		errno == syscall.ENOENT ||
		errno == syscall.EINVAL ||
		errno == syscall.ENOSYS ||
		errno == syscall.EOPNOTSUPP)
	if detUncommitted {
		return storage.CommitNotCommitted, OSErrorKey(err, op, &key)
	}
	s.armedCleanup = false
	return storage.CommitUnknown, OSErrorKey(err, op, &key)
}

// SyncParent fsyncs the retained destination parent directory descriptor.
func (s *StagedPut) SyncParent(key string, op storage.StorageOperation) *storage.StorageError {
	rawParent := int(s.parent.Fd())
	err := unix.Fsync(rawParent)
	runtime.KeepAlive(s.parent)
	if err != nil {
		return OSErrorKey(err, op, &key)
	}
	return nil
}

// CleanupNow closes the staged temporary file (if still open) before unlinking
// the owned staging entry and closing the retained parent descriptor.
func (s *StagedPut) CleanupNow() {
	if s == nil {
		return
	}
	if s.file != nil {
		_ = s.file.Close()
		s.file = nil
	}
	if s.armedCleanup && s.parent != nil {
		s.armedCleanup = false
		rawParent := int(s.parent.Fd())
		_ = unix.Unlinkat(rawParent, s.tempName, 0)
		runtime.KeepAlive(s.parent)
	}
	if s.parent != nil {
		_ = s.parent.Close()
		s.parent = nil
	}
}

func statToObjectMetadata(key string, st *unix.Stat_t, op storage.StorageOperation) (storage.ObjectMetadata, *storage.StorageError) {
	if st.Size < 0 {
		return storage.ObjectMetadata{}, storage.NewIOError(&op, errors.New("negative regular file size reported by filesystem"))
	}
	return storage.ObjectMetadata{
		Path:         key,
		Size:         uint64(st.Size),
		ETag:         nil,
		ContentType:  nil,
		LastModified: statMtimeRFC3339(st),
		Metadata:     nil,
	}, nil
}

func statMtimeRFC3339(st *unix.Stat_t) *string {
	nsec := int64(st.Mtim.Nsec)
	if nsec < 0 || nsec >= 1_000_000_000 {
		return nil
	}
	return FormatRFC3339UTC(int64(st.Mtim.Sec), uint32(nsec))
}

func mapAncestorOpenErr(err error, op storage.StorageOperation, key string) *storage.StorageError {
	if errors.Is(err, syscall.ELOOP) || errors.Is(err, syscall.EMLINK) {
		return SymlinkRefusedError(op)
	}
	return OSErrorKey(err, op, &key)
}

func mapLeafOpenErr(err error, parentFd int, leaf string, op storage.StorageOperation, key string) *storage.StorageError {
	if errors.Is(err, syscall.ELOOP) || errors.Is(err, syscall.EMLINK) {
		return SymlinkRefusedError(op)
	}
	if errors.Is(err, syscall.EISDIR) {
		return NonRegularObjectError(op)
	}
	var lst unix.Stat_t
	if unix.Fstatat(parentFd, leaf, &lst, unix.AT_SYMLINK_NOFOLLOW) == nil &&
		(lst.Mode&unix.S_IFMT) == unix.S_IFLNK {
		return SymlinkRefusedError(op)
	}
	return OSErrorKey(err, op, &key)
}

func sanitizeUnixRootPath(path string) (string, *storage.StorageError) {
	op := storage.OpProbe
	if path == "" {
		return "", storage.NewInvalidArgumentError(&op, "root", "configured local root path must not be empty")
	}
	if strings.IndexByte(path, 0) >= 0 {
		return "", storage.NewInvalidArgumentError(&op, "root", "configured local root path must not contain interior NUL")
	}
	trimmed := path
	for len(trimmed) > 1 && strings.HasSuffix(trimmed, "/") {
		trimmed = trimmed[:len(trimmed)-1]
	}
	if trimmed == ".." || strings.HasSuffix(trimmed, "/.") || strings.HasSuffix(trimmed, "/..") {
		return "", storage.NewInvalidArgumentError(&op, "root", "configured local root path must not end with '.' or '..' traversal segments")
	}
	return trimmed, nil
}

func scanParentForExactLeaf(parentFd int, childStat *unix.Stat_t, expectedComponent string, charger EntryCharger) (bool, error) {
	streamFd, err := unix.Openat(parentFd, ".", unix.O_RDONLY|unix.O_DIRECTORY|unix.O_NOFOLLOW|unix.O_CLOEXEC, 0)
	if err != nil {
		return false, OSError(err, storage.OpList)
	}
	defer func() { _ = unix.Close(streamFd) }()

	buf := make([]byte, 8192)
	var names []string
	for {
		n, err := unix.ReadDirent(streamFd, buf)
		if err != nil {
			if errors.Is(err, syscall.EINTR) {
				continue
			}
			return false, OSError(err, storage.OpList)
		}
		if n <= 0 {
			return false, nil
		}
		pos := 0
		for pos < n {
			consumed, _, parsed := unix.ParseDirent(buf[pos:n], 64, names[:0])
			if consumed <= 0 {
				pos = n
				break
			}
			pos += consumed
			names = parsed
			for _, name := range names {
				if name == "." || name == ".." {
					continue
				}
				if err := charger.ChargeEntry(); err != nil {
					return false, err
				}
				if name == expectedComponent {
					var st unix.Stat_t
					if statErr := unix.Fstatat(parentFd, name, &st, unix.AT_SYMLINK_NOFOLLOW); statErr != nil {
						if errors.Is(statErr, syscall.ENOENT) {
							return false, nil
						}
						return false, OSError(statErr, storage.OpList)
					}
					return st.Dev == childStat.Dev && st.Ino == childStat.Ino, nil
				}
			}
		}
	}
}
