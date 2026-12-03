// SPDX-License-Identifier: MIT OR Apache-2.0

//go:build windows

package rooted

import (
	"crypto/rand"
	"encoding/binary"
	"errors"
	"math"
	"os"
	"runtime"
	"strings"
	"syscall"
	"unicode/utf16"
	"unicode/utf8"
	"unsafe"

	"golang.org/x/sys/windows"

	"github.com/3leaps/storageprims/storage"
)

const (
	winFileAddFile         uint32 = 0x00000002
	winFileAddSubdirectory uint32 = 0x00000004
	winFileNameNormalized  uint32 = 0x00000000
	winVolumeNameNone      uint32 = 0x00000004

	dirTraverseAccess uint32 = windows.FILE_LIST_DIRECTORY | windows.FILE_TRAVERSE | windows.FILE_READ_ATTRIBUTES | windows.SYNCHRONIZE
	dirMutateAccess   uint32 = dirTraverseAccess | winFileAddFile | winFileAddSubdirectory
	dirShareAll       uint32 = windows.FILE_SHARE_READ | windows.FILE_SHARE_WRITE | windows.FILE_SHARE_DELETE

	// NTCreateFile dispositions and options.
	ntFileCreate              uint32 = 0x00000002
	ntFileOpen                uint32 = 0x00000001
	ntFileOpenIf              uint32 = 0x00000003
	ntFileDirectoryFile       uint32 = 0x00000001
	ntFileNonDirectoryFile    uint32 = 0x00000040
	ntFileSynchronousIONonAlt uint32 = 0x00000020
	ntFileOpenReparsePoint    uint32 = 0x00200000
	ntObjCaseInsensitive      uint32 = 0x00000040

	// FileInformationClass values for GetFileInformationByHandleEx / SetFileInformationByHandle.
	winFileBasicInfo                  uint32 = 0
	winFileStandardInfo               uint32 = 1
	winFileRenameInfo                 uint32 = 3
	winFileDispositionInfo            uint32 = 4
	winFileAttributeTagInfo           uint32 = 9
	winFileIdBothDirectoryInfo        uint32 = 10
	winFileIdBothDirectoryRestartInfo uint32 = 11
	winFileIdInfo                     uint32 = 18
	winFileDispositionInfoEx          uint32 = 21

	// FileInformationClass values for NtSetInformationFile / NtQueryDirectoryFile.
	ntClassFileRenameInformation      uint32 = 10
	ntClassFileIdBothDirectoryInfo    uint32 = 37
	ntClassFileRenameInformationEx    uint32 = 65
	fileRenameFlagReplaceIfExists     uint32 = 0x00000001
	fileRenameFlagPosixSemantics      uint32 = 0x00000002
	fileDispositionFlagDelete         uint32 = 0x00000001
	fileDispositionFlagPosixSemantics uint32 = 0x00000002

	// NTSTATUS codes.
	ntStatusNoSuchFile             windows.NTStatus = 0xC000000F
	ntStatusObjectNameNotFound     windows.NTStatus = 0xC0000034
	ntStatusObjectNameCollision    windows.NTStatus = 0xC0000035
	ntStatusObjectPathNotFound     windows.NTStatus = 0xC000003A
	ntStatusDeletePending          windows.NTStatus = 0xC0000056
	ntStatusFileIsADirectory       windows.NTStatus = 0xC00000BA
	ntStatusNotADirectory          windows.NTStatus = 0xC0000103
	ntStatusIOReparseTagNotHandled windows.NTStatus = 0xC0000279
	ntStatusStoppedOnSymlink       windows.NTStatus = 0xC00002F0
)

var (
	modNtdll                 = windows.NewLazySystemDLL("ntdll.dll")
	procNtQueryDirectoryFile = modNtdll.NewProc("NtQueryDirectoryFile")
)

type winFileAttributeTagInfoStruct struct {
	FileAttributes uint32
	ReparseTag     uint32
}

type winFileBasicInfoStruct struct {
	CreationTime   int64
	LastAccessTime int64
	LastWriteTime  int64
	ChangeTime     int64
	FileAttributes uint32
	_              uint32
}

type winFileStandardInfoStruct struct {
	AllocationSize int64
	EndOfFile      int64
	NumberOfLinks  uint32
	DeletePending  byte
	Directory      byte
	_              [2]byte
}

type winFileIdInfoStruct struct {
	VolumeSerialNumber uint64
	FileId             [16]byte
}

type winFileDispositionInfoExStruct struct {
	Flags uint32
}

type winFileDispositionInfoStruct struct {
	DeleteFile byte
}

// FILE_ID_BOTH_DIR_INFO header layout on 64-bit Windows (104 bytes before FileName[0]):
//
//	 0: NextEntryOffset (uint32)
//	 4: FileIndex (uint32)
//	 8: CreationTime (int64)
//	16: LastAccessTime (int64)
//	24: LastWriteTime (int64)
//	32: ChangeTime (int64)
//	40: EndOfFile (int64)
//	48: AllocationSize (int64)
//	56: FileAttributes (uint32)
//	60: FileNameLength (uint32)
//	64: EaSize (uint32)
//	68: ShortNameLength (int8)
//	69: _padding (byte)
//	70: ShortName ([12]uint16 = 24 bytes -> 70..94)
//	94: _padding2 ([2]byte -> 96)
//	96: FileId (int64 -> 96..104)
//
// 104: FileName ([1]uint16)
const fileIdBothDirInfoNameOffset = 104

// FILE_RENAME_INFO layout on 64-bit Windows (sizeof = 24, FileName at offset 20):
//
//	 0: Flags / ReplaceIfExists (uint32; padding to 8)
//	 8: RootDirectory (uintptr)
//	16: FileNameLength (uint32)
//	20: FileName ([1]uint16; 2-byte trailing pad to 24)
type fileRenameInfo struct {
	Flags          uint32
	_              uint32
	RootDirectory  windows.Handle
	FileNameLength uint32
	FileName       [1]uint16
	_              uint16
}

// Root retains an opened, reparse-verified directory handle and os.Root handle.
type Root struct {
	osRoot  *os.Root
	dirFile *os.File
	rootID  RootID
}

// DirHandle wraps a non-inheritable Windows directory handle.
type DirHandle struct {
	file *os.File
}

func (d *DirHandle) Close() error {
	if d == nil || d.file == nil {
		return nil
	}
	err := d.file.Close()
	d.file = nil
	return err
}

// DirScanner enumerates directory entries via GetFileInformationByHandleEx.
type DirScanner struct {
	file         *os.File
	buffer       []uint64
	cursorOffset int
	hasCursor    bool
	firstCall    bool
	exhausted    bool
}

func (s *DirScanner) Close() error {
	if s == nil || s.file == nil {
		return nil
	}
	err := s.file.Close()
	s.file = nil
	return err
}

// StagedPut owns a temporary staging file created exclusively in its destination parent.
type StagedPut struct {
	parent        *os.File
	tempName      string
	leafName      string
	file          *os.File
	cleanupHandle *os.File
	armedCleanup  bool
}

// SupportsCreateOnly reports true on Windows (NtSetInformationFile ReplaceIfExists=false).
func SupportsCreateOnly() bool { return true }

// Open opens path as a confined local storage root on Windows without following
// a reparse point on the final root component.
func Open(path string) (*Root, *storage.StorageError) {
	rawWide := utf16.Encode([]rune(path))
	sanitized, stErr := sanitizeWindowsRootWide(rawWide)
	if stErr != nil {
		return nil, stErr
	}
	withNul := append(append([]uint16(nil), sanitized...), 0)

	raw, err := windows.CreateFile(
		&withNul[0],
		dirMutateAccess,
		dirShareAll,
		nil,
		windows.OPEN_EXISTING,
		windows.FILE_FLAG_BACKUP_SEMANTICS|windows.FILE_FLAG_OPEN_REPARSE_POINT,
		0,
	)
	if err != nil {
		if errors.Is(err, windows.ERROR_ACCESS_DENIED) {
			raw, err = windows.CreateFile(
				&withNul[0],
				dirTraverseAccess,
				dirShareAll,
				nil,
				windows.OPEN_EXISTING,
				windows.FILE_FLAG_BACKUP_SEMANTICS|windows.FILE_FLAG_OPEN_REPARSE_POINT,
				0,
			)
		}
		if err != nil {
			return nil, OSError(err, storage.OpProbe)
		}
	}

	dirFile := os.NewFile(uintptr(raw), "storageprims-root")
	if vErr := verifyDiskDirectoryHandle(windows.Handle(dirFile.Fd()), storage.OpProbe); vErr != nil {
		runtime.KeepAlive(dirFile)
		_ = dirFile.Close()
		return nil, vErr
	}
	rootID, idErr := queryRootID(windows.Handle(dirFile.Fd()))
	runtime.KeepAlive(dirFile)
	if idErr != nil {
		_ = dirFile.Close()
		return nil, idErr
	}

	sanitizedStr := string(utf16.Decode(sanitized))
	osRoot, openRootErr := os.OpenRoot(sanitizedStr)
	if openRootErr != nil {
		_ = dirFile.Close()
		return nil, OSError(openRootErr, storage.OpProbe)
	}

	return &Root{
		osRoot:  osRoot,
		dirFile: dirFile,
		rootID:  rootID,
	}, nil
}

func (r *Root) ID() RootID { return r.rootID }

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

func (r *Root) Probe() *storage.StorageError {
	err := verifyDiskDirectoryHandle(windows.Handle(r.dirFile.Fd()), storage.OpProbe)
	runtime.KeepAlive(r.dirFile)
	return err
}

func dupWinHandle(f *os.File, op storage.StorageOperation, key *string) (*os.File, *storage.StorageError) {
	proc := windows.CurrentProcess()
	var dup windows.Handle
	err := windows.DuplicateHandle(
		proc,
		windows.Handle(f.Fd()),
		proc,
		&dup,
		0,
		false, // non-inheritable
		windows.DUPLICATE_SAME_ACCESS,
	)
	runtime.KeepAlive(f)
	if err != nil {
		return nil, OSErrorKey(err, op, key)
	}
	return os.NewFile(uintptr(dup), "storageprims-win-dup"), nil
}

func (r *Root) Parent(key string, op storage.StorageOperation) (*os.File, string, *storage.StorageError) {
	if stErr := ValidateKey(key, op); stErr != nil {
		return nil, "", stErr
	}
	parts := strings.Split(key, "/")
	cur, stErr := dupWinHandle(r.dirFile, op, &key)
	if stErr != nil {
		return nil, "", stErr
	}
	for i := 0; i < len(parts)-1; i++ {
		next, openErr := ntOpenChildDir(cur, parts[i], dirTraverseAccess, op, &key)
		_ = cur.Close()
		if openErr != nil {
			return nil, "", openErr
		}
		cur = next
	}
	return cur, parts[len(parts)-1], nil
}

func (r *Root) OpenRead(key string, op storage.StorageOperation) (*os.File, storage.ObjectMetadata, *storage.StorageError) {
	parent, leaf, stErr := r.Parent(key, op)
	if stErr != nil {
		return nil, storage.ObjectMetadata{}, stErr
	}
	defer func() { _ = parent.Close() }()

	f, openErr := ntOpenLeafFile(
		parent,
		leaf,
		windows.FILE_GENERIC_READ|windows.FILE_READ_ATTRIBUTES|windows.SYNCHRONIZE,
		dirShareAll,
		op,
		key,
	)
	if openErr != nil {
		return nil, storage.ObjectMetadata{}, openErr
	}
	meta, metaErr := queryObjectMetadata(windows.Handle(f.Fd()), key, op)
	runtime.KeepAlive(f)
	if metaErr != nil {
		_ = f.Close()
		return nil, storage.ObjectMetadata{}, metaErr
	}
	return f, meta, nil
}

func (r *Root) HeadMetadata(key string) (storage.ObjectMetadata, *storage.StorageError) {
	parent, leaf, stErr := r.Parent(key, storage.OpHead)
	if stErr != nil {
		return storage.ObjectMetadata{}, stErr
	}
	defer func() { _ = parent.Close() }()

	f, openErr := ntOpenLeafFile(
		parent,
		leaf,
		windows.FILE_READ_ATTRIBUTES|windows.SYNCHRONIZE,
		dirShareAll,
		storage.OpHead,
		key,
	)
	if openErr != nil {
		return storage.ObjectMetadata{}, openErr
	}
	defer func() { _ = f.Close() }()
	meta, metaErr := queryObjectMetadata(windows.Handle(f.Fd()), key, storage.OpHead)
	runtime.KeepAlive(f)
	return meta, metaErr
}

func (r *Root) DeleteObject(key string) *storage.StorageError {
	if stErr := ValidateKey(key, storage.OpDelete); stErr != nil {
		return stErr
	}
	parts := strings.Split(key, "/")
	cur, stErr := dupWinHandle(r.dirFile, storage.OpDelete, &key)
	if stErr != nil {
		return stErr
	}
	defer func() {
		if cur != nil {
			_ = cur.Close()
		}
	}()

	for i := 0; i < len(parts)-1; i++ {
		next, found, openErr := ntTryOpenChildDir(cur, parts[i], dirTraverseAccess, storage.OpDelete, &key)
		_ = cur.Close()
		cur = nil
		if openErr != nil {
			return openErr
		}
		if !found {
			return nil
		}
		cur = next
	}

	leaf := parts[len(parts)-1]
	leafFile, openErr := ntOpenLeafFile(
		cur,
		leaf,
		windows.DELETE|windows.FILE_READ_ATTRIBUTES|windows.SYNCHRONIZE,
		dirShareAll,
		storage.OpDelete,
		key,
	)
	if openErr != nil {
		if openErr.Kind() == storage.KindNotFound {
			return nil
		}
		return openErr
	}
	defer func() { _ = leafFile.Close() }()
	delErr := markHandleDeleted(windows.Handle(leafFile.Fd()), key, storage.OpDelete)
	runtime.KeepAlive(leafFile)
	return delErr
}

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

	for range 8 {
		tempName, genErr := GenerateTempName(op)
		if genErr != nil {
			_ = parentDir.Close()
			return nil, genErr
		}
		f, collided, createErr := ntCreateExclusiveTemp(parentDir, tempName, op, key)
		if createErr != nil {
			_ = parentDir.Close()
			return nil, createErr
		}
		if collided {
			continue
		}
		cleanupDup, dupErr := dupWinHandle(f, op, &key)
		if dupErr != nil {
			_ = markHandleDeleted(windows.Handle(f.Fd()), tempName, op)
			runtime.KeepAlive(f)
			_ = f.Close()
			_ = parentDir.Close()
			return nil, dupErr
		}
		return &StagedPut{
			parent:        parentDir,
			tempName:      tempName,
			leafName:      leafName,
			file:          f,
			cleanupHandle: cleanupDup,
			armedCleanup:  true,
		}, nil
	}
	_ = parentDir.Close()
	return nil, storage.NewIOError(&op, errors.New("unable to allocate unique staging entry"))
}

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
	f, collided, createErr := ntCreateExclusiveTemp(parentDir, tempName, op, key)
	if createErr != nil {
		_ = parentDir.Close()
		return nil, createErr
	}
	if collided {
		_ = parentDir.Close()
		return nil, OSErrorKey(windows.ERROR_FILE_EXISTS, op, &key)
	}
	cleanupDup, dupErr := dupWinHandle(f, op, &key)
	if dupErr != nil {
		_ = markHandleDeleted(windows.Handle(f.Fd()), tempName, op)
		runtime.KeepAlive(f)
		_ = f.Close()
		_ = parentDir.Close()
		return nil, dupErr
	}
	return &StagedPut{
		parent:        parentDir,
		tempName:      tempName,
		leafName:      leafName,
		file:          f,
		cleanupHandle: cleanupDup,
		armedCleanup:  true,
	}, nil
}

func (r *Root) ensureParentDirs(key string, op storage.StorageOperation) (*os.File, *storage.StorageError) {
	parts := strings.Split(key, "/")
	if len(parts) == 1 {
		return ntOpenSelfDir(r.dirFile, dirMutateAccess, op, &key)
	}
	cur, stErr := dupWinHandle(r.dirFile, op, &key)
	if stErr != nil {
		return nil, stErr
	}
	for i := 0; i < len(parts)-1; i++ {
		next, openErr := ntOpenOrCreateChildDir(cur, parts[i], op, key)
		_ = cur.Close()
		if openErr != nil {
			return nil, openErr
		}
		cur = next
	}
	return cur, nil
}

func (r *Root) ResolveListBase(components []string, charger EntryCharger) (BaseDirKind, *DirHandle, error) {
	cur, stErr := dupWinHandle(r.dirFile, storage.OpList, nil)
	if stErr != nil {
		return BaseDirEmpty, nil, stErr
	}
	for _, part := range components {
		if err := charger.CheckDeadline(); err != nil {
			_ = cur.Close()
			return BaseDirEmpty, nil, err
		}
		child, actualName, isDir, resErr := ntResolveListComponent(cur, part)
		_ = cur.Close()
		if resErr != nil {
			return BaseDirEmpty, nil, resErr
		}
		if !isDir {
			return BaseDirEmpty, nil, nil
		}
		if actualName != part {
			_ = child.Close()
			return BaseDirEmpty, nil, nil
		}
		cur = child
	}
	return BaseDirReady, &DirHandle{file: cur}, nil
}

func (d *DirHandle) ReopenBranch(relComponents []string) (*DirHandle, *storage.StorageError) {
	cur, stErr := dupWinHandle(d.file, storage.OpList, nil)
	if stErr != nil {
		return nil, stErr
	}
	for _, part := range relComponents {
		next, found, openErr := ntTryOpenChildDir(cur, part, dirTraverseAccess, storage.OpList, nil)
		_ = cur.Close()
		if openErr != nil {
			return nil, openErr
		}
		if !found {
			return nil, nil
		}
		cur = next
	}
	return &DirHandle{file: cur}, nil
}

func (d *DirHandle) OpenScanner() (*DirScanner, *storage.StorageError) {
	streamFile, stErr := ntOpenSelfDir(d.file, dirTraverseAccess, storage.OpList, nil)
	if stErr != nil {
		return nil, stErr
	}
	return &DirScanner{
		file:      streamFile,
		buffer:    make([]uint64, 2048),
		firstCall: true,
	}, nil
}

func (d *DirHandle) StatCandidateFile(name string) (CandidateStat, *storage.StorageError) {
	wide := utf16.Encode([]rune(name))
	us, stErr := makeUnicodeString(wide, storage.OpList)
	if stErr != nil {
		return CandidateStat{}, stErr
	}
	rawParent := windows.Handle(d.file.Fd())
	oa := makeObjectAttributes(rawParent, &us)
	var iosb windows.IO_STATUS_BLOCK
	var raw windows.Handle
	ntErr := windows.NtCreateFile(
		&raw,
		windows.FILE_READ_ATTRIBUTES|windows.SYNCHRONIZE,
		&oa,
		&iosb,
		nil,
		0,
		dirShareAll,
		ntFileOpen,
		ntFileNonDirectoryFile|ntFileOpenReparsePoint|ntFileSynchronousIONonAlt,
		0,
		0,
	)
	runtime.KeepAlive(d.file)
	runtime.KeepAlive(wide)
	if ntErr != nil {
		var status windows.NTStatus
		if errors.As(ntErr, &status) {
			if status == ntStatusObjectNameNotFound || status == ntStatusDeletePending {
				return CandidateStat{Kind: StatMissing}, nil
			}
			if status == ntStatusFileIsADirectory || status == ntStatusStoppedOnSymlink || status == ntStatusIOReparseTagNotHandled {
				return CandidateStat{Kind: StatNotRegular}, nil
			}
			return CandidateStat{}, ntStatusToError(status, storage.OpList, nil)
		}
		return CandidateStat{}, OSError(ntErr, storage.OpList)
	}
	f := os.NewFile(uintptr(raw), "storageprims-cand")
	defer func() { _ = f.Close() }()

	tag, tagErr := queryTagInfo(windows.Handle(f.Fd()), storage.OpList)
	if tagErr != nil {
		runtime.KeepAlive(f)
		return CandidateStat{}, tagErr
	}
	if (tag.FileAttributes&windows.FILE_ATTRIBUTE_REPARSE_POINT) != 0 ||
		(tag.FileAttributes&windows.FILE_ATTRIBUTE_DIRECTORY) != 0 ||
		(tag.FileAttributes&windows.FILE_ATTRIBUTE_DEVICE) != 0 {
		runtime.KeepAlive(f)
		return CandidateStat{Kind: StatNotRegular}, nil
	}
	meta, metaErr := queryObjectMetadata(windows.Handle(f.Fd()), name, storage.OpList)
	runtime.KeepAlive(f)
	if metaErr != nil {
		return CandidateStat{}, metaErr
	}
	return CandidateStat{
		Kind:         StatFile,
		Size:         meta.Size,
		LastModified: meta.LastModified,
	}, nil
}

func (s *DirScanner) NextEntry() (*ScannedEntry, *storage.StorageError) {
	for {
		if s.hasCursor {
			byteLen := len(s.buffer) * 8
			rec, nextOff, hasNext, decErr := decodeDirRecordAt(s.buffer, byteLen, s.cursorOffset, storage.OpList)
			if decErr != nil {
				return nil, decErr
			}
			s.cursorOffset = nextOff
			s.hasCursor = hasNext
			if isDotUTF16(rec.nameU16) {
				continue
			}
			classified := classifyDirRecord(&rec)
			return &classified, nil
		}
		if s.exhausted {
			return nil, nil
		}
		class := winFileIdBothDirectoryInfo
		if s.firstCall {
			s.firstCall = false
			class = winFileIdBothDirectoryRestartInfo
		}
		bufBytes := len(s.buffer) * 8
		if bufBytes <= 0 || uint64(bufBytes) > math.MaxUint32 {
			op := storage.OpList
			return nil, storage.NewIOError(&op, errors.New("directory scan buffer size out of bounds"))
		}
		byteLen := uint32(bufBytes)
		err := windows.GetFileInformationByHandleEx(
			windows.Handle(s.file.Fd()),
			class,
			(*byte)(unsafe.Pointer(&s.buffer[0])),
			byteLen,
		)
		runtime.KeepAlive(s.file)
		if err != nil {
			if errors.Is(err, windows.ERROR_NO_MORE_FILES) {
				s.exhausted = true
				return nil, nil
			}
			return nil, OSError(err, storage.OpList)
		}
		s.cursorOffset = 0
		s.hasCursor = true
	}
}

type rawDirRecord struct {
	fileAttributes uint32
	fileID         uint64
	shortNameLen   uint8
	shortName      [12]uint16
	nameU16        []uint16
}

func decodeDirRecordAt(buffer []uint64, validBytes, offset int, op storage.StorageOperation) (rawDirRecord, int, bool, *storage.StorageError) {
	totalCap := len(buffer) * 8
	bound := min(validBytes, totalCap)
	if bound < fileIdBothDirInfoNameOffset || offset < 0 || offset%8 != 0 || offset+fileIdBothDirInfoNameOffset > bound {
		return rawDirRecord{}, 0, false, corruptDirBufferError(op)
	}
	rawBytes := unsafe.Slice((*byte)(unsafe.Pointer(&buffer[0])), bound)
	hdr := rawBytes[offset:]
	nextEntryOffset := int(binary.LittleEndian.Uint32(hdr[0:4]))
	fileAttributes := binary.LittleEndian.Uint32(hdr[56:60])
	nameBytes := int(binary.LittleEndian.Uint32(hdr[60:64]))
	shortNameLen := hdr[68]
	var shortName [12]uint16
	for i := range 12 {
		shortName[i] = binary.LittleEndian.Uint16(hdr[70+i*2 : 72+i*2])
	}
	fileID := binary.LittleEndian.Uint64(hdr[96:104])

	recordBound := bound
	nextOff := 0
	hasNext := false
	if nextEntryOffset != 0 {
		nextOff = offset + nextEntryOffset
		if nextOff <= offset || nextOff > bound || nextOff%8 != 0 {
			return rawDirRecord{}, 0, false, corruptDirBufferError(op)
		}
		recordBound = nextOff
		hasNext = true
	}
	if nameBytes < 0 || nameBytes%2 != 0 || offset+fileIdBothDirInfoNameOffset+nameBytes > recordBound {
		return rawDirRecord{}, 0, false, corruptDirBufferError(op)
	}
	u16Count := nameBytes / 2
	nameU16 := make([]uint16, u16Count)
	nameSlice := rawBytes[offset+fileIdBothDirInfoNameOffset : offset+fileIdBothDirInfoNameOffset+nameBytes]
	for i := range u16Count {
		nameU16[i] = binary.LittleEndian.Uint16(nameSlice[i*2 : i*2+2])
	}
	return rawDirRecord{
		fileAttributes: fileAttributes,
		fileID:         fileID,
		shortNameLen:   shortNameLen,
		shortName:      shortName,
		nameU16:        nameU16,
	}, nextOff, hasNext, nil
}

func corruptDirBufferError(op storage.StorageOperation) *storage.StorageError {
	return storage.NewIOError(&op, errors.New("malformed directory information record returned by filesystem"))
}

func isDotUTF16(u16 []uint16) bool {
	return (len(u16) == 1 && u16[0] == '.') || (len(u16) == 2 && u16[0] == '.' && u16[1] == '.')
}

func decodeStrictUTF16(u16 []uint16) (string, bool) {
	for i := 0; i < len(u16); i++ {
		w := u16[i]
		if w >= 0xD800 && w <= 0xDBFF {
			if i+1 >= len(u16) || u16[i+1] < 0xDC00 || u16[i+1] > 0xDFFF {
				return "", false
			}
			i++
		} else if w >= 0xDC00 && w <= 0xDFFF {
			return "", false
		}
	}
	s := string(utf16.Decode(u16))
	if !utf8.ValidString(s) {
		return "", false
	}
	return s, true
}

func classifyDirRecord(rec *rawDirRecord) ScannedEntry {
	name, ok := decodeStrictUTF16(rec.nameU16)
	if !ok {
		return ScannedEntry{
			Kind:   ScanUnsupported,
			Reason: "ill-formed UTF-16 directory entry encountered during listing",
		}
	}
	shortReserved := false
	if rec.shortNameLen > 0 && rec.shortNameLen <= 24 {
		shortU16 := min(int(rec.shortNameLen)/2, len(rec.shortName))
		if shortStr, ok := decodeStrictUTF16(rec.shortName[:shortU16]); ok && IsReservedSegment(shortStr) {
			shortReserved = true
		}
	}
	if IsReservedSegment(name) || shortReserved {
		return ScannedEntry{Kind: ScanExcluded}
	}
	if (rec.fileAttributes & windows.FILE_ATTRIBUTE_REPARSE_POINT) != 0 {
		return ScannedEntry{Kind: ScanUnsupported, Reason: "reparse point encountered during listing"}
	}
	if (rec.fileAttributes & windows.FILE_ATTRIBUTE_DEVICE) != 0 {
		return ScannedEntry{Kind: ScanUnsupported, Reason: "device entry encountered during listing"}
	}
	if !IsRepresentableSegment(name) {
		return ScannedEntry{Kind: ScanUnsupported, Reason: "unrepresentable directory entry encountered during listing"}
	}
	if (rec.fileAttributes & windows.FILE_ATTRIBUTE_DIRECTORY) != 0 {
		return ScannedEntry{Kind: ScanDirectory, Name: name}
	}
	return ScannedEntry{Kind: ScanFile, Name: name}
}

func (s *StagedPut) File() *os.File   { return s.file }
func (s *StagedPut) TempName() string { return s.tempName }

func (s *StagedPut) SyncTemp(key string, op storage.StorageOperation) *storage.StorageError {
	if s.file == nil {
		return storage.NewIOError(&op, errors.New("staged temporary file already closed"))
	}
	err := windows.FlushFileBuffers(windows.Handle(s.file.Fd()))
	runtime.KeepAlive(s.file)
	if err != nil {
		return OSErrorKey(err, op, &key)
	}
	return nil
}

func (s *StagedPut) Publish(key string, createOnly bool, op storage.StorageOperation) (storage.CommitKnowledge, *storage.StorageError) {
	if vErr := verifyDestinationLeafNotReparseOrDir(s.parent, s.leafName, op); vErr != nil {
		return storage.CommitNotCommitted, vErr
	}
	if s.cleanupHandle != nil {
		_ = s.cleanupHandle.Close()
		s.cleanupHandle = nil
	}
	rawFile := windows.Handle(s.file.Fd())
	rawParent := windows.Handle(s.parent.Fd())
	wideLeaf := utf16.Encode([]rune(s.leafName))

	var renameErr syscall.Errno
	if createOnly {
		renameErr = setRenameInfo(rawFile, rawParent, wideLeaf, false, false)
	} else {
		renameErr = setRenameInfo(rawFile, rawParent, wideLeaf, true, true)
		if renameErr == windows.ERROR_INVALID_PARAMETER || renameErr == windows.ERROR_NOT_SUPPORTED || renameErr == windows.ERROR_INVALID_FUNCTION {
			renameErr = setRenameInfo(rawFile, rawParent, wideLeaf, true, false)
		}
	}
	runtime.KeepAlive(s.file)
	runtime.KeepAlive(s.parent)

	if renameErr == 0 {
		s.armedCleanup = false
		_ = s.file.Close()
		s.file = nil
		return storage.CommitCommitted, nil
	}
	if createOnly && (renameErr == windows.ERROR_ALREADY_EXISTS || renameErr == windows.ERROR_FILE_EXISTS) {
		return storage.CommitNotCommitted, storage.NewConflictError(
			storage.ProviderLocal,
			op,
			&key,
			storage.ConflictAlreadyExists,
			"destination object already exists",
		)
	}
	detUncommitted := renameErr == windows.ERROR_ACCESS_DENIED ||
		renameErr == windows.ERROR_ALREADY_EXISTS ||
		renameErr == windows.ERROR_FILE_EXISTS ||
		renameErr == windows.ERROR_DIRECTORY ||
		renameErr == windows.ERROR_INVALID_PARAMETER ||
		renameErr == windows.ERROR_NOT_SUPPORTED
	stErr := OSErrorKey(renameErr, op, &key)
	if detUncommitted {
		return storage.CommitNotCommitted, stErr
	}
	s.armedCleanup = false
	_ = s.file.Close()
	s.file = nil
	return storage.CommitUnknown, stErr
}

// SyncParent is a no-op on Windows per DDR-0012.
func (s *StagedPut) SyncParent(_ string, _ storage.StorageOperation) *storage.StorageError {
	return nil
}

func (s *StagedPut) CleanupNow() {
	if s == nil {
		return
	}
	if !s.armedCleanup {
		if s.file != nil {
			_ = s.file.Close()
			s.file = nil
		}
		if s.cleanupHandle != nil {
			_ = s.cleanupHandle.Close()
			s.cleanupHandle = nil
		}
		if s.parent != nil {
			_ = s.parent.Close()
			s.parent = nil
		}
		return
	}
	s.armedCleanup = false
	deleted := false
	if s.file != nil {
		if markHandleDeleted(windows.Handle(s.file.Fd()), s.tempName, storage.OpPut) == nil {
			deleted = true
		}
		runtime.KeepAlive(s.file)
		_ = s.file.Close()
		s.file = nil
	}
	if s.cleanupHandle != nil {
		if !deleted && markHandleDeleted(windows.Handle(s.cleanupHandle.Fd()), s.tempName, storage.OpPut) == nil {
			deleted = true
		}
		runtime.KeepAlive(s.cleanupHandle)
		_ = s.cleanupHandle.Close()
		s.cleanupHandle = nil
	}
	if !deleted && s.parent != nil {
		if f, err := ntTryOpenTempForDelete(s.parent, s.tempName); err == nil && f != nil {
			_ = markHandleDeleted(windows.Handle(f.Fd()), s.tempName, storage.OpPut)
			runtime.KeepAlive(f)
			_ = f.Close()
		}
	}
	if s.parent != nil {
		_ = s.parent.Close()
		s.parent = nil
	}
}

func setRenameInfo(fileHandle, parentHandle windows.Handle, wideLeaf []uint16, replaceIfExists, useEx bool) syscall.Errno {
	nameBytes := len(wideLeaf) * 2
	nameOffset := int(unsafe.Offsetof(fileRenameInfo{}.FileName))
	structSize := int(unsafe.Sizeof(fileRenameInfo{}))
	totalBytes := structSize + nameBytes
	if nameBytes <= 0 || totalBytes < structSize || uint64(nameBytes) > math.MaxUint32 || uint64(totalBytes) > math.MaxUint32 {
		return windows.ERROR_INVALID_PARAMETER
	}
	wordCount := (totalBytes + 7) / 8
	backing := make([]uint64, max(wordCount, 4))
	raw := unsafe.Slice((*byte)(unsafe.Pointer(&backing[0])), len(backing)*8)
	hdr := (*fileRenameInfo)(unsafe.Pointer(&backing[0]))
	if useEx {
		if replaceIfExists {
			hdr.Flags = fileRenameFlagReplaceIfExists | fileRenameFlagPosixSemantics
		} else {
			hdr.Flags = fileRenameFlagPosixSemantics
		}
	} else if replaceIfExists {
		raw[0] = 1
	}
	hdr.RootDirectory = parentHandle
	hdr.FileNameLength = uint32(nameBytes)
	for i, w := range wideLeaf {
		binary.LittleEndian.PutUint16(raw[nameOffset+i*2:nameOffset+i*2+2], w)
	}
	class := ntClassFileRenameInformation
	if useEx {
		class = ntClassFileRenameInformationEx
	}
	var iosb windows.IO_STATUS_BLOCK
	ntErr := windows.NtSetInformationFile(fileHandle, &iosb, &raw[0], uint32(totalBytes), class)
	runtime.KeepAlive(backing)
	if ntErr == nil {
		return 0
	}
	var status windows.NTStatus
	if errors.As(ntErr, &status) {
		return status.Errno()
	}
	return windows.ERROR_GEN_FAILURE
}

func verifyDestinationLeafNotReparseOrDir(parent *os.File, leaf string, op storage.StorageOperation) *storage.StorageError {
	wide := utf16.Encode([]rune(leaf))
	us, stErr := makeUnicodeString(wide, op)
	if stErr != nil {
		return stErr
	}
	oa := makeObjectAttributes(windows.Handle(parent.Fd()), &us)
	var iosb windows.IO_STATUS_BLOCK
	var raw windows.Handle
	ntErr := windows.NtCreateFile(
		&raw,
		windows.FILE_READ_ATTRIBUTES|windows.SYNCHRONIZE,
		&oa,
		&iosb,
		nil,
		0,
		dirShareAll,
		ntFileOpen,
		ntFileOpenReparsePoint|ntFileSynchronousIONonAlt,
		0,
		0,
	)
	runtime.KeepAlive(parent)
	runtime.KeepAlive(wide)
	if ntErr != nil {
		var status windows.NTStatus
		if errors.As(ntErr, &status) {
			if status == ntStatusObjectNameNotFound || status == ntStatusDeletePending {
				return nil
			}
			if status == ntStatusStoppedOnSymlink || status == ntStatusIOReparseTagNotHandled {
				return SymlinkRefusedError(op)
			}
			return ntStatusToError(status, op, nil)
		}
		return OSError(ntErr, op)
	}
	f := os.NewFile(uintptr(raw), "storageprims-dest-check")
	defer func() { _ = f.Close() }()
	tag, tagErr := queryTagInfo(windows.Handle(f.Fd()), op)
	if tagErr != nil {
		return tagErr
	}
	if (tag.FileAttributes & windows.FILE_ATTRIBUTE_REPARSE_POINT) != 0 {
		return SymlinkRefusedError(op)
	}
	if (tag.FileAttributes&windows.FILE_ATTRIBUTE_DIRECTORY) != 0 || (tag.FileAttributes&windows.FILE_ATTRIBUTE_DEVICE) != 0 {
		return NonRegularObjectError(op)
	}
	_, _, resErr := verifyNotReservedLongName(parent, f, leaf, op)
	return resErr
}

func verifyDiskDirectoryHandle(h windows.Handle, op storage.StorageOperation) *storage.StorageError {
	ft, err := windows.GetFileType(h)
	if err != nil || ft != windows.FILE_TYPE_DISK {
		return storage.NewInvalidArgumentError(&op, "root", "configured local root must reside on a disk filesystem")
	}
	tag, tagErr := queryTagInfo(h, op)
	if tagErr != nil {
		return tagErr
	}
	if (tag.FileAttributes & windows.FILE_ATTRIBUTE_REPARSE_POINT) != 0 {
		return SymlinkRefusedError(op)
	}
	if (tag.FileAttributes & windows.FILE_ATTRIBUTE_DIRECTORY) == 0 {
		return storage.NewInvalidArgumentError(&op, "root", "configured local root must be a directory")
	}
	return nil
}

func queryRootID(h windows.Handle) (RootID, *storage.StorageError) {
	var idInfo winFileIdInfoStruct
	err := windows.GetFileInformationByHandleEx(
		h,
		winFileIdInfo,
		(*byte)(unsafe.Pointer(&idInfo)),
		uint32(unsafe.Sizeof(idInfo)),
	)
	if err == nil {
		fidLo := binary.LittleEndian.Uint64(idInfo.FileId[0:8])
		fidHi := binary.LittleEndian.Uint64(idInfo.FileId[8:16])
		vol := idInfo.VolumeSerialNumber
		return RootID{
			Lo: fidLo ^ (vol<<17 | vol>>(64-17)),
			Hi: fidHi ^ vol,
		}, nil
	}
	var fallback [16]byte
	if _, rErr := rand.Read(fallback[:]); rErr != nil {
		op := storage.OpProbe
		return RootID{}, storage.NewIOError(&op, errors.New("system random source unavailable"))
	}
	return RootID{
		Lo: binary.LittleEndian.Uint64(fallback[0:8]),
		Hi: binary.LittleEndian.Uint64(fallback[8:16]),
	}, nil
}

func queryTagInfo(h windows.Handle, op storage.StorageOperation) (winFileAttributeTagInfoStruct, *storage.StorageError) {
	var info winFileAttributeTagInfoStruct
	if err := windows.GetFileInformationByHandleEx(
		h,
		winFileAttributeTagInfo,
		(*byte)(unsafe.Pointer(&info)),
		uint32(unsafe.Sizeof(info)),
	); err != nil {
		return winFileAttributeTagInfoStruct{}, OSError(err, op)
	}
	return info, nil
}

func queryObjectMetadata(h windows.Handle, key string, op storage.StorageOperation) (storage.ObjectMetadata, *storage.StorageError) {
	var basic winFileBasicInfoStruct
	if err := windows.GetFileInformationByHandleEx(
		h,
		winFileBasicInfo,
		(*byte)(unsafe.Pointer(&basic)),
		uint32(unsafe.Sizeof(basic)),
	); err != nil {
		return storage.ObjectMetadata{}, OSErrorKey(err, op, &key)
	}
	var standard winFileStandardInfoStruct
	if err := windows.GetFileInformationByHandleEx(
		h,
		winFileStandardInfo,
		(*byte)(unsafe.Pointer(&standard)),
		uint32(unsafe.Sizeof(standard)),
	); err != nil {
		return storage.ObjectMetadata{}, OSErrorKey(err, op, &key)
	}
	if standard.Directory != 0 {
		return storage.ObjectMetadata{}, NonRegularObjectError(op)
	}
	if standard.EndOfFile < 0 {
		return storage.ObjectMetadata{}, storage.NewIOError(&op, errors.New("negative regular file size reported by filesystem"))
	}
	return storage.ObjectMetadata{
		Path:         key,
		Size:         uint64(standard.EndOfFile),
		LastModified: FormatWindowsFiletime(basic.LastWriteTime),
	}, nil
}

func makeUnicodeString(wide []uint16, op storage.StorageOperation) (windows.NTUnicodeString, *storage.StorageError) {
	if len(wide) == 0 {
		return windows.NTUnicodeString{}, nil
	}
	byteLen := len(wide) * 2
	if byteLen > 0xFFFF {
		return windows.NTUnicodeString{}, storage.NewInvalidArgumentError(&op, "key", "component exceeds UTF-16 length limit")
	}
	return windows.NTUnicodeString{
		Length:        uint16(byteLen),
		MaximumLength: uint16(byteLen),
		Buffer:        &wide[0],
	}, nil
}

func makeObjectAttributes(root windows.Handle, name *windows.NTUnicodeString) windows.OBJECT_ATTRIBUTES {
	return windows.OBJECT_ATTRIBUTES{
		Length:        uint32(unsafe.Sizeof(windows.OBJECT_ATTRIBUTES{})),
		RootDirectory: root,
		ObjectName:    name,
		Attributes:    ntObjCaseInsensitive, // omits OBJ_INHERIT so every handle is non-inheritable
	}
}

func ntStatusToError(status windows.NTStatus, op storage.StorageOperation, key *string) *storage.StorageError {
	if status == ntStatusStoppedOnSymlink || status == ntStatusIOReparseTagNotHandled {
		return SymlinkRefusedError(op)
	}
	errno := status.Errno()
	if errno != 0 {
		return OSErrorKey(errno, op, key)
	}
	return storage.NewIOError(&op, errors.New("contained NT filesystem call failed"))
}

func ntOpenSelfDir(dir *os.File, access uint32, op storage.StorageOperation, key *string) (*os.File, *storage.StorageError) {
	var empty []uint16
	us, _ := makeUnicodeString(empty, op)
	oa := makeObjectAttributes(windows.Handle(dir.Fd()), &us)
	var iosb windows.IO_STATUS_BLOCK
	var raw windows.Handle
	ntErr := windows.NtCreateFile(
		&raw,
		access,
		&oa,
		&iosb,
		nil,
		0,
		dirShareAll,
		ntFileOpen,
		ntFileDirectoryFile|ntFileOpenReparsePoint|ntFileSynchronousIONonAlt,
		0,
		0,
	)
	runtime.KeepAlive(dir)
	if ntErr != nil {
		var status windows.NTStatus
		if errors.As(ntErr, &status) {
			return nil, ntStatusToError(status, op, key)
		}
		return nil, OSErrorKey(ntErr, op, key)
	}
	f := os.NewFile(uintptr(raw), "storageprims-win-self")
	tag, tagErr := queryTagInfo(windows.Handle(f.Fd()), op)
	runtime.KeepAlive(f)
	if tagErr != nil {
		_ = f.Close()
		return nil, tagErr
	}
	if (tag.FileAttributes & windows.FILE_ATTRIBUTE_REPARSE_POINT) != 0 {
		_ = f.Close()
		return nil, SymlinkRefusedError(op)
	}
	return f, nil
}

func ntTryOpenChildDir(parent *os.File, part string, access uint32, op storage.StorageOperation, key *string) (*os.File, bool, *storage.StorageError) {
	wide := utf16.Encode([]rune(part))
	us, stErr := makeUnicodeString(wide, op)
	if stErr != nil {
		return nil, false, stErr
	}
	oa := makeObjectAttributes(windows.Handle(parent.Fd()), &us)
	var iosb windows.IO_STATUS_BLOCK
	var raw windows.Handle
	ntErr := windows.NtCreateFile(
		&raw,
		access,
		&oa,
		&iosb,
		nil,
		0,
		dirShareAll,
		ntFileOpen,
		ntFileDirectoryFile|ntFileOpenReparsePoint|ntFileSynchronousIONonAlt,
		0,
		0,
	)
	runtime.KeepAlive(parent)
	runtime.KeepAlive(wide)
	if ntErr != nil {
		var status windows.NTStatus
		if errors.As(ntErr, &status) {
			if status == ntStatusObjectNameNotFound || status == ntStatusObjectPathNotFound || status == ntStatusDeletePending {
				return nil, false, nil
			}
			return nil, false, ntStatusToError(status, op, key)
		}
		return nil, false, OSErrorKey(ntErr, op, key)
	}
	f := os.NewFile(uintptr(raw), "storageprims-win-dir")
	tag, tagErr := queryTagInfo(windows.Handle(f.Fd()), op)
	if tagErr != nil {
		_ = f.Close()
		return nil, false, tagErr
	}
	if (tag.FileAttributes & windows.FILE_ATTRIBUTE_REPARSE_POINT) != 0 {
		_ = f.Close()
		return nil, false, SymlinkRefusedError(op)
	}
	_, present, resErr := verifyNotReservedLongName(parent, f, part, op)
	if resErr != nil {
		_ = f.Close()
		return nil, false, resErr
	}
	if !present {
		_ = f.Close()
		return nil, false, nil
	}
	return f, true, nil
}

func ntOpenChildDir(parent *os.File, part string, access uint32, op storage.StorageOperation, key *string) (*os.File, *storage.StorageError) {
	f, found, stErr := ntTryOpenChildDir(parent, part, access, op, key)
	if stErr != nil {
		return nil, stErr
	}
	if !found {
		rel := "[relative object]"
		if key != nil {
			rel = *key
		}
		return nil, storage.NewNotFoundError(storage.ProviderLocal, op, rel)
	}
	return f, nil
}

func ntOpenOrCreateChildDir(parent *os.File, part string, op storage.StorageOperation, key string) (*os.File, *storage.StorageError) {
	wide := utf16.Encode([]rune(part))
	us, stErr := makeUnicodeString(wide, op)
	if stErr != nil {
		return nil, stErr
	}
	oa := makeObjectAttributes(windows.Handle(parent.Fd()), &us)
	var iosb windows.IO_STATUS_BLOCK
	var raw windows.Handle
	ntErr := windows.NtCreateFile(
		&raw,
		dirMutateAccess,
		&oa,
		&iosb,
		nil,
		windows.FILE_ATTRIBUTE_NORMAL,
		dirShareAll,
		ntFileOpenIf,
		ntFileDirectoryFile|ntFileOpenReparsePoint|ntFileSynchronousIONonAlt,
		0,
		0,
	)
	runtime.KeepAlive(parent)
	runtime.KeepAlive(wide)
	if ntErr != nil {
		var status windows.NTStatus
		if errors.As(ntErr, &status) {
			return nil, ntStatusToError(status, op, &key)
		}
		return nil, OSErrorKey(ntErr, op, &key)
	}
	f := os.NewFile(uintptr(raw), "storageprims-win-dir")
	tag, tagErr := queryTagInfo(windows.Handle(f.Fd()), op)
	if tagErr != nil {
		_ = f.Close()
		return nil, tagErr
	}
	if (tag.FileAttributes & windows.FILE_ATTRIBUTE_REPARSE_POINT) != 0 {
		_ = f.Close()
		return nil, SymlinkRefusedError(op)
	}
	_, present, resErr := verifyNotReservedLongName(parent, f, part, op)
	if resErr != nil {
		_ = f.Close()
		return nil, resErr
	}
	if !present {
		_ = f.Close()
		return nil, storage.NewNotFoundError(storage.ProviderLocal, op, key)
	}
	return f, nil
}

func ntResolveListComponent(parent *os.File, part string) (*os.File, string, bool, *storage.StorageError) {
	wide := utf16.Encode([]rune(part))
	us, stErr := makeUnicodeString(wide, storage.OpList)
	if stErr != nil {
		return nil, "", false, stErr
	}
	oa := makeObjectAttributes(windows.Handle(parent.Fd()), &us)
	var iosb windows.IO_STATUS_BLOCK
	var raw windows.Handle
	ntErr := windows.NtCreateFile(
		&raw,
		dirTraverseAccess,
		&oa,
		&iosb,
		nil,
		0,
		dirShareAll,
		ntFileOpen,
		ntFileDirectoryFile|ntFileOpenReparsePoint|ntFileSynchronousIONonAlt,
		0,
		0,
	)
	runtime.KeepAlive(parent)
	runtime.KeepAlive(wide)
	if ntErr == nil {
		f := os.NewFile(uintptr(raw), "storageprims-win-list-dir")
		tag, tagErr := queryTagInfo(windows.Handle(f.Fd()), storage.OpList)
		if tagErr != nil {
			_ = f.Close()
			return nil, "", false, tagErr
		}
		if (tag.FileAttributes & windows.FILE_ATTRIBUTE_REPARSE_POINT) != 0 {
			_ = f.Close()
			return nil, "", false, SymlinkRefusedError(storage.OpList)
		}
		actual, present, resErr := verifyNotReservedLongName(parent, f, part, storage.OpList)
		if resErr != nil {
			_ = f.Close()
			return nil, "", false, resErr
		}
		if !present {
			_ = f.Close()
			return nil, "", false, nil
		}
		return f, actual, true, nil
	}

	var status windows.NTStatus
	if !errors.As(ntErr, &status) {
		return nil, "", false, OSError(ntErr, storage.OpList)
	}
	if status == ntStatusObjectNameNotFound || status == ntStatusObjectPathNotFound || status == ntStatusDeletePending {
		return nil, "", false, nil
	}
	if status == ntStatusNotADirectory {
		var rawAny windows.Handle
		var iosbAny windows.IO_STATUS_BLOCK
		oaAny := makeObjectAttributes(windows.Handle(parent.Fd()), &us)
		anyErr := windows.NtCreateFile(
			&rawAny,
			windows.FILE_READ_ATTRIBUTES|windows.SYNCHRONIZE,
			&oaAny,
			&iosbAny,
			nil,
			0,
			dirShareAll,
			ntFileOpen,
			ntFileOpenReparsePoint|ntFileSynchronousIONonAlt,
			0,
			0,
		)
		runtime.KeepAlive(parent)
		runtime.KeepAlive(wide)
		if anyErr != nil {
			var anySt windows.NTStatus
			if errors.As(anyErr, &anySt) {
				if anySt == ntStatusObjectNameNotFound || anySt == ntStatusDeletePending {
					return nil, "", false, nil
				}
				return nil, "", false, ntStatusToError(anySt, storage.OpList, nil)
			}
			return nil, "", false, OSError(anyErr, storage.OpList)
		}
		f := os.NewFile(uintptr(rawAny), "storageprims-win-any")
		defer func() { _ = f.Close() }()
		tag, tagErr := queryTagInfo(windows.Handle(f.Fd()), storage.OpList)
		if tagErr != nil {
			return nil, "", false, tagErr
		}
		if (tag.FileAttributes & windows.FILE_ATTRIBUTE_REPARSE_POINT) != 0 {
			return nil, "", false, SymlinkRefusedError(storage.OpList)
		}
		if (tag.FileAttributes & windows.FILE_ATTRIBUTE_DEVICE) != 0 {
			return nil, "", false, NonRegularObjectError(storage.OpList)
		}
		if _, _, resErr := verifyNotReservedLongName(parent, f, part, storage.OpList); resErr != nil {
			return nil, "", false, resErr
		}
		return nil, "", false, nil
	}
	return nil, "", false, ntStatusToError(status, storage.OpList, nil)
}

func ntOpenLeafFile(parent *os.File, leaf string, access, share uint32, op storage.StorageOperation, key string) (*os.File, *storage.StorageError) {
	wide := utf16.Encode([]rune(leaf))
	us, stErr := makeUnicodeString(wide, op)
	if stErr != nil {
		return nil, stErr
	}
	oa := makeObjectAttributes(windows.Handle(parent.Fd()), &us)
	var iosb windows.IO_STATUS_BLOCK
	var raw windows.Handle
	ntErr := windows.NtCreateFile(
		&raw,
		access,
		&oa,
		&iosb,
		nil,
		0,
		share,
		ntFileOpen,
		ntFileNonDirectoryFile|ntFileOpenReparsePoint|ntFileSynchronousIONonAlt,
		0,
		0,
	)
	runtime.KeepAlive(parent)
	runtime.KeepAlive(wide)
	if ntErr != nil {
		var status windows.NTStatus
		if errors.As(ntErr, &status) {
			if status == ntStatusFileIsADirectory {
				var dirRaw windows.Handle
				var dirIosb windows.IO_STATUS_BLOCK
				oaDir := makeObjectAttributes(windows.Handle(parent.Fd()), &us)
				if windows.NtCreateFile(
					&dirRaw,
					windows.FILE_READ_ATTRIBUTES|windows.SYNCHRONIZE,
					&oaDir,
					&dirIosb,
					nil,
					0,
					dirShareAll,
					ntFileOpen,
					ntFileOpenReparsePoint|ntFileSynchronousIONonAlt,
					0,
					0,
				) == nil {
					dirFile := os.NewFile(uintptr(dirRaw), "storageprims-win-dircheck")
					if tag, tErr := queryTagInfo(windows.Handle(dirFile.Fd()), op); tErr == nil &&
						(tag.FileAttributes&windows.FILE_ATTRIBUTE_REPARSE_POINT) != 0 {
						_ = dirFile.Close()
						return nil, SymlinkRefusedError(op)
					}
					_ = dirFile.Close()
				}
				return nil, NonRegularObjectError(op)
			}
			return nil, ntStatusToError(status, op, &key)
		}
		return nil, OSErrorKey(ntErr, op, &key)
	}
	f := os.NewFile(uintptr(raw), "storageprims-win-leaf")
	ft, ftErr := windows.GetFileType(windows.Handle(f.Fd()))
	if ftErr != nil || ft != windows.FILE_TYPE_DISK {
		_ = f.Close()
		return nil, NonRegularObjectError(op)
	}
	tag, tagErr := queryTagInfo(windows.Handle(f.Fd()), op)
	if tagErr != nil {
		_ = f.Close()
		return nil, tagErr
	}
	if (tag.FileAttributes & windows.FILE_ATTRIBUTE_REPARSE_POINT) != 0 {
		_ = f.Close()
		return nil, SymlinkRefusedError(op)
	}
	if (tag.FileAttributes&windows.FILE_ATTRIBUTE_DIRECTORY) != 0 || (tag.FileAttributes&windows.FILE_ATTRIBUTE_DEVICE) != 0 {
		_ = f.Close()
		return nil, NonRegularObjectError(op)
	}
	_, present, resErr := verifyNotReservedLongName(parent, f, leaf, op)
	if resErr != nil {
		_ = f.Close()
		return nil, resErr
	}
	if !present {
		_ = f.Close()
		return nil, storage.NewNotFoundError(storage.ProviderLocal, op, key)
	}
	return f, nil
}

func ntCreateExclusiveTemp(parent *os.File, tempName string, op storage.StorageOperation, key string) (*os.File, bool, *storage.StorageError) {
	wide := utf16.Encode([]rune(tempName))
	us, stErr := makeUnicodeString(wide, op)
	if stErr != nil {
		return nil, false, stErr
	}
	oa := makeObjectAttributes(windows.Handle(parent.Fd()), &us)
	var iosb windows.IO_STATUS_BLOCK
	var raw windows.Handle
	ntErr := windows.NtCreateFile(
		&raw,
		windows.FILE_GENERIC_WRITE|windows.FILE_READ_ATTRIBUTES|windows.DELETE|windows.SYNCHRONIZE,
		&oa,
		&iosb,
		nil,
		windows.FILE_ATTRIBUTE_NORMAL,
		windows.FILE_SHARE_DELETE,
		ntFileCreate,
		ntFileNonDirectoryFile|ntFileOpenReparsePoint|ntFileSynchronousIONonAlt,
		0,
		0,
	)
	runtime.KeepAlive(parent)
	runtime.KeepAlive(wide)
	if ntErr != nil {
		var status windows.NTStatus
		if errors.As(ntErr, &status) {
			if status == ntStatusObjectNameCollision {
				return nil, true, nil
			}
			return nil, false, ntStatusToError(status, op, &key)
		}
		return nil, false, OSErrorKey(ntErr, op, &key)
	}
	return os.NewFile(uintptr(raw), "storageprims-win-temp"), false, nil
}

func ntTryOpenTempForDelete(parent *os.File, tempName string) (*os.File, *storage.StorageError) {
	wide := utf16.Encode([]rune(tempName))
	us, stErr := makeUnicodeString(wide, storage.OpPut)
	if stErr != nil {
		return nil, stErr
	}
	oa := makeObjectAttributes(windows.Handle(parent.Fd()), &us)
	var iosb windows.IO_STATUS_BLOCK
	var raw windows.Handle
	ntErr := windows.NtCreateFile(
		&raw,
		windows.DELETE|windows.FILE_READ_ATTRIBUTES|windows.SYNCHRONIZE,
		&oa,
		&iosb,
		nil,
		0,
		dirShareAll,
		ntFileOpen,
		ntFileNonDirectoryFile|ntFileOpenReparsePoint|ntFileSynchronousIONonAlt,
		0,
		0,
	)
	runtime.KeepAlive(parent)
	runtime.KeepAlive(wide)
	if ntErr != nil {
		var status windows.NTStatus
		if errors.As(ntErr, &status) {
			if status == ntStatusObjectNameNotFound || status == ntStatusObjectPathNotFound || status == ntStatusDeletePending {
				return nil, nil
			}
			return nil, ntStatusToError(status, storage.OpPut, nil)
		}
		return nil, OSError(ntErr, storage.OpPut)
	}
	f := os.NewFile(uintptr(raw), "storageprims-win-tempdel")
	ft, ftErr := windows.GetFileType(windows.Handle(f.Fd()))
	if ftErr != nil || ft != windows.FILE_TYPE_DISK {
		_ = f.Close()
		return nil, nil
	}
	tag, tagErr := queryTagInfo(windows.Handle(f.Fd()), storage.OpPut)
	if tagErr != nil {
		_ = f.Close()
		return nil, tagErr
	}
	if (tag.FileAttributes&windows.FILE_ATTRIBUTE_REPARSE_POINT) != 0 ||
		(tag.FileAttributes&windows.FILE_ATTRIBUTE_DIRECTORY) != 0 ||
		(tag.FileAttributes&windows.FILE_ATTRIBUTE_DEVICE) != 0 {
		_ = f.Close()
		return nil, nil
	}
	return f, nil
}

func markHandleDeleted(h windows.Handle, key string, op storage.StorageOperation) *storage.StorageError {
	ex := winFileDispositionInfoExStruct{
		Flags: fileDispositionFlagDelete | fileDispositionFlagPosixSemantics,
	}
	err := windows.SetFileInformationByHandle(
		h,
		winFileDispositionInfoEx,
		(*byte)(unsafe.Pointer(&ex)),
		uint32(unsafe.Sizeof(ex)),
	)
	if err == nil {
		return nil
	}
	if errors.Is(err, windows.ERROR_INVALID_PARAMETER) || errors.Is(err, windows.ERROR_NOT_SUPPORTED) || errors.Is(err, windows.ERROR_INVALID_FUNCTION) {
		legacy := winFileDispositionInfoStruct{DeleteFile: 1}
		if legErr := windows.SetFileInformationByHandle(
			h,
			winFileDispositionInfo,
			(*byte)(unsafe.Pointer(&legacy)),
			uint32(unsafe.Sizeof(legacy)),
		); legErr == nil {
			return nil
		} else {
			return OSErrorKey(legErr, op, &key)
		}
	}
	return OSErrorKey(err, op, &key)
}

func verifyNotReservedLongName(parent, child *os.File, lookupSegment string, op storage.StorageOperation) (string, bool, *storage.StorageError) {
	leaf, present, stErr := resolveOnDiskLeafName(parent, child, lookupSegment, op)
	if stErr != nil || !present {
		return "", false, stErr
	}
	if IsReservedSegment(leaf) {
		return "", false, storage.NewInvalidArgumentError(&op, "key", "short-name or alias resolved into reserved temporary namespace")
	}
	return leaf, true, nil
}

func resolveOnDiskLeafName(parent, child *os.File, lookupSegment string, op storage.StorageOperation) (string, bool, *storage.StorageError) {
	expectedID, hasID := queryFileIDLow64(windows.Handle(child.Fd()))
	runtime.KeepAlive(child)

	scanFile, stErr := ntOpenSelfDir(parent, dirTraverseAccess, op, nil)
	if stErr != nil {
		return "", false, stErr
	}
	defer func() { _ = scanFile.Close() }()

	wide := utf16.Encode([]rune(lookupSegment))
	us, uErr := makeUnicodeString(wide, op)
	if uErr != nil {
		return "", false, uErr
	}
	var iosb windows.IO_STATUS_BLOCK
	backing := make([]uint64, 256)
	byteLen := uintptr(len(backing) * 8)

	r0, _, _ := procNtQueryDirectoryFile.Call(
		scanFile.Fd(),
		0,
		0,
		0,
		uintptr(unsafe.Pointer(&iosb)),
		uintptr(unsafe.Pointer(&backing[0])),
		byteLen,
		uintptr(ntClassFileIdBothDirectoryInfo),
		0, // ReturnSingleEntry = FALSE (inspect all matching records)
		uintptr(unsafe.Pointer(&us)),
		1, // RestartScan = TRUE
	)
	runtime.KeepAlive(scanFile)
	runtime.KeepAlive(wide)
	runtime.KeepAlive(backing)

	status := windows.NTStatus(uint32(r0)) // #nosec G115 -- NTSTATUS occupies the low 32 bits of the syscall return register
	if (status & 0x80000000) == 0 {
		written := min(int(iosb.Information), len(backing)*8)
		offset := 0
		for {
			rec, nextOff, hasNext, decErr := decodeDirRecordAt(backing, written, offset, op)
			if decErr != nil {
				return "", false, decErr
			}
			if !hasID || rec.fileID == expectedID {
				decoded, ok := decodeStrictUTF16(rec.nameU16)
				if !ok {
					return "", false, storage.NewIOError(&op, errors.New("ill-formed UTF-16 component name in directory entry"))
				}
				return decoded, true, nil
			}
			if !hasNext {
				break
			}
			offset = nextOff
		}
	} else if status != ntStatusNoSuchFile && status != ntStatusObjectNameNotFound && status != ntStatusDeletePending {
		return "", false, ntStatusToError(status, op, nil)
	}

	return queryNormalizedFinalLeafName(windows.Handle(child.Fd()), op)
}

func queryFileIDLow64(h windows.Handle) (uint64, bool) {
	var idInfo winFileIdInfoStruct
	if err := windows.GetFileInformationByHandleEx(
		h,
		winFileIdInfo,
		(*byte)(unsafe.Pointer(&idInfo)),
		uint32(unsafe.Sizeof(idInfo)),
	); err != nil {
		return 0, false
	}
	for i := 8; i < 16; i++ {
		if idInfo.FileId[i] != 0 {
			return 0, false
		}
	}
	return binary.LittleEndian.Uint64(idInfo.FileId[0:8]), true
}

func queryNormalizedFinalLeafName(h windows.Handle, op storage.StorageOperation) (string, bool, *storage.StorageError) {
	const initCap uint32 = 1024
	buf := make([]uint16, initCap)
	n, err := windows.GetFinalPathNameByHandle(h, &buf[0], initCap, winFileNameNormalized|winVolumeNameNone)
	if err == nil && n >= initCap && n < math.MaxUint32 {
		growCap := n + 1
		buf = make([]uint16, growCap)
		n, err = windows.GetFinalPathNameByHandle(h, &buf[0], growCap, winFileNameNormalized|winVolumeNameNone)
	}
	if err != nil || n == 0 || int(n) >= len(buf) {
		if errors.Is(err, windows.ERROR_FILE_NOT_FOUND) || errors.Is(err, windows.ERROR_PATH_NOT_FOUND) || errors.Is(err, windows.ERROR_ACCESS_DENIED) {
			return "", false, nil
		}
		if err != nil {
			return "", false, OSError(err, op)
		}
		return "", false, nil
	}
	slice := buf[:n]
	if len(slice) > 0 && slice[len(slice)-1] == '\\' {
		slice = slice[:len(slice)-1]
	}
	lastSep := -1
	for i := len(slice) - 1; i >= 0; i-- {
		if slice[i] == '\\' {
			lastSep = i
			break
		}
	}
	leafU16 := slice
	if lastSep >= 0 {
		leafU16 = slice[lastSep+1:]
	}
	if len(leafU16) == 0 {
		return "", false, nil
	}
	decoded, ok := decodeStrictUTF16(leafU16)
	if !ok {
		return "", false, storage.NewIOError(&op, errors.New("ill-formed UTF-16 component name on handle"))
	}
	return decoded, true, nil
}

func isWinSep(ch uint16) bool {
	return ch == '\\' || ch == '/'
}

func eqIgnoreASCIICaseU16(slice []uint16, asciiLower string) bool {
	if len(slice) != len(asciiLower) {
		return false
	}
	for i, w := range slice {
		if w > 0x7F {
			return false
		}
		b := byte(w)
		if b >= 'A' && b <= 'Z' {
			b += 'a' - 'A'
		}
		if b != asciiLower[i] {
			return false
		}
	}
	return true
}

func uncSharePrefixLen(wide []uint16, start int) int {
	idx := start
	for idx < len(wide) && !isWinSep(wide[idx]) {
		idx++
	}
	for idx < len(wide) && isWinSep(wide[idx]) {
		idx++
	}
	for idx < len(wide) && !isWinSep(wide[idx]) {
		idx++
	}
	if idx < len(wide) && isWinSep(wide[idx]) {
		return idx + 1
	}
	return idx
}

func windowsRootPrefixLen(wide []uint16) int {
	if len(wide) >= 4 && wide[0] == '\\' && wide[1] == '\\' && wide[2] == '?' && wide[3] == '\\' {
		if len(wide) >= 7 && wide[5] == ':' && wide[6] == '\\' {
			return 7
		}
		if len(wide) >= 11 && eqIgnoreASCIICaseU16(wide[4:11], "volume{") {
			for rel := 11; rel < len(wide); rel++ {
				if wide[rel] == '}' {
					if rel+1 < len(wide) && wide[rel+1] == '\\' {
						return rel + 2
					}
					break
				}
			}
		}
		if len(wide) >= 8 && eqIgnoreASCIICaseU16(wide[4:7], "unc") && wide[7] == '\\' {
			return uncSharePrefixLen(wide, 8)
		}
		return 4
	}
	if len(wide) >= 4 && isWinSep(wide[0]) && isWinSep(wide[1]) && wide[2] == '.' && isWinSep(wide[3]) {
		if len(wide) >= 7 && wide[5] == ':' && isWinSep(wide[6]) {
			return 7
		}
		return 4
	}
	if len(wide) >= 2 && isWinSep(wide[0]) && isWinSep(wide[1]) {
		return uncSharePrefixLen(wide, 2)
	}
	if len(wide) >= 3 && wide[1] == ':' && isWinSep(wide[2]) {
		return 3
	}
	if len(wide) >= 2 && wide[1] == ':' {
		return 2
	}
	if len(wide) > 0 && isWinSep(wide[0]) {
		return 1
	}
	return 0
}

func sanitizeWindowsRootWide(wide []uint16) ([]uint16, *storage.StorageError) {
	op := storage.OpProbe
	if len(wide) == 0 {
		return nil, storage.NewInvalidArgumentError(&op, "root", "configured local root path must not be empty")
	}
	for _, w := range wide {
		if w == 0 {
			return nil, storage.NewInvalidArgumentError(&op, "root", "configured local root path must not contain interior NUL")
		}
	}
	minLen := windowsRootPrefixLen(wide)
	end := len(wide)
	for end > minLen && isWinSep(wide[end-1]) {
		end--
	}
	trimmed := wide[:end]
	if (len(trimmed) != 1 || trimmed[0] != '.') && len(trimmed) > 0 && (trimmed[len(trimmed)-1] == '.' || trimmed[len(trimmed)-1] == ' ') {
		return nil, storage.NewInvalidArgumentError(
			&op,
			"root",
			"configured local root path must not end with '.'/'..' segments or trailing dots/spaces",
		)
	}
	out := make([]uint16, len(trimmed))
	copy(out, trimmed)
	return out, nil
}
