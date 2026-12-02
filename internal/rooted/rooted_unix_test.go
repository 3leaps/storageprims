// SPDX-License-Identifier: MIT OR Apache-2.0

//go:build unix

package rooted

import (
	"errors"
	"fmt"
	"io"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"golang.org/x/sys/unix"

	"github.com/3leaps/storageprims/storage"
)

func assertSafeChain(t *testing.T, err error, rootPath string) {
	t.Helper()
	for cur := err; cur != nil; cur = errors.Unwrap(cur) {
		formatted := fmt.Sprintf("%v %+v %#v", cur, cur, cur)
		if strings.Contains(formatted, rootPath) {
			t.Fatalf("root path %q leaked in error chain: %s", rootPath, formatted)
		}
	}
}

func assertCloexec(t *testing.T, f *os.File) {
	t.Helper()
	flags, err := unix.FcntlInt(f.Fd(), unix.F_GETFD, 0)
	if err != nil {
		t.Fatalf("F_GETFD: %v", err)
	}
	if flags&unix.FD_CLOEXEC == 0 {
		t.Fatalf("expected FD_CLOEXEC set on fd %d, got flags %#x", f.Fd(), flags)
	}
}

func TestUnixRootSymlinkContainmentCloexecFifoAndCreateOnly(t *testing.T) {
	fx := t.TempDir()
	realRoot := filepath.Join(fx, "root")
	if err := os.MkdirAll(filepath.Join(realRoot, "sub"), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(realRoot, "sub", "sample.bin"), []byte("contained"), 0o644); err != nil {
		t.Fatal(err)
	}
	linkRoot := filepath.Join(fx, "root-link")
	if err := os.Symlink("root", linkRoot); err != nil {
		t.Fatal(err)
	}

	for _, cand := range []string{
		linkRoot,
		linkRoot + "/",
		linkRoot + "//",
		linkRoot + "/.",
		linkRoot + "/..",
	} {
		r, stErr := Open(cand)
		if stErr == nil {
			_ = r.Close()
			t.Fatalf("expected symlink root candidate %q to be refused", cand)
		}
		assertSafeChain(t, stErr, fx)
	}

	// Trailing slash on a real directory root succeeds.
	rSlash, stErr := Open(realRoot + "/")
	if stErr != nil {
		t.Fatalf("Open(realRoot+/): %v", stErr)
	}
	_ = rSlash.Close()

	if err := os.Symlink("sub", filepath.Join(realRoot, "branch-link")); err != nil {
		t.Fatal(err)
	}
	if err := os.Symlink("sub/sample.bin", filepath.Join(realRoot, "leaf-link")); err != nil {
		t.Fatal(err)
	}

	root, stErr := Open(realRoot)
	if stErr != nil {
		t.Fatal(stErr)
	}
	defer func() { _ = root.Close() }()
	assertCloexec(t, root.dirFile)

	f, meta, stErr := root.OpenRead("sub/sample.bin", storage.OpGet)
	if stErr != nil {
		t.Fatal(stErr)
	}
	assertCloexec(t, f)
	data, err := io.ReadAll(f)
	_ = f.Close()
	if err != nil || string(data) != "contained" || meta.Size != 9 {
		t.Fatalf("OpenRead got (%q, %d, %v)", data, meta.Size, err)
	}

	for _, badKey := range []string{"branch-link/sample.bin", "leaf-link", "sub", "missing.bin", "../outside.bin"} {
		_, _, stErr := root.OpenRead(badKey, storage.OpGet)
		if stErr == nil {
			t.Fatalf("expected %q to fail", badKey)
		}
		assertSafeChain(t, stErr, fx)
	}

	// FIFO opened non-blocking then refused as non-regular object.
	fifoPath := filepath.Join(realRoot, "pipe")
	if err := unix.Mkfifo(fifoPath, 0o600); err != nil {
		t.Fatalf("Mkfifo: %v", err)
	}
	_, _, fifoErr := root.OpenRead("pipe", storage.OpGet)
	if fifoErr == nil || fifoErr.Kind() != storage.KindInvalidArgument {
		t.Fatalf("expected InvalidArgument on FIFO, got %v", fifoErr)
	}
	assertSafeChain(t, fifoErr, fx)

	// Temp collision refuses without deleting preexisting entry.
	colliding := filepath.Join(realRoot, ".storageprims-tmp-preexisting")
	if err := os.WriteFile(colliding, []byte("keep-me"), 0o600); err != nil {
		t.Fatal(err)
	}
	if _, colErr := root.CreateStagedPutWithTempName("target.bin", ".storageprims-tmp-preexisting", storage.OpPut); colErr == nil {
		t.Fatal("expected temp collision refusal")
	} else {
		assertSafeChain(t, colErr, fx)
	}
	if kept, err := os.ReadFile(colliding); err != nil || string(kept) != "keep-me" {
		t.Fatalf("preexisting temp entry disturbed: %q, %v", kept, err)
	}

	// Create-only atomic single-winner publish + cleanup of losing temp entry.
	first, stErr := root.CreateStagedPut("once.bin", storage.OpPut)
	if stErr != nil {
		t.Fatal(stErr)
	}
	assertCloexec(t, first.parent)
	assertCloexec(t, first.file)
	info, err := first.file.Stat()
	if err != nil || info.Mode().Perm() != 0o600 {
		t.Fatalf("expected 0o600 staged temp permissions, got %v (err=%v)", info, err)
	}
	if _, err := first.File().Write([]byte("winner")); err != nil {
		t.Fatal(err)
	}
	if stErr := first.SyncTemp("once.bin", storage.OpPut); stErr != nil {
		t.Fatal(stErr)
	}
	if ck, stErr := first.Publish("once.bin", true, storage.OpPut); stErr != nil || ck != storage.CommitCommitted {
		t.Fatalf("first Publish: (%v, %v)", ck, stErr)
	}
	if stErr := first.SyncParent("once.bin", storage.OpPut); stErr != nil {
		t.Fatal(stErr)
	}
	first.CleanupNow()

	second, stErr := root.CreateStagedPut("once.bin", storage.OpPut)
	if stErr != nil {
		t.Fatal(stErr)
	}
	secondTemp := second.TempName()
	if _, err := second.File().Write([]byte("loser")); err != nil {
		t.Fatal(err)
	}
	if stErr := second.SyncTemp("once.bin", storage.OpPut); stErr != nil {
		t.Fatal(stErr)
	}
	ck, pubErr := second.Publish("once.bin", true, storage.OpPut)
	if pubErr == nil || ck != storage.CommitNotCommitted || pubErr.Kind() != storage.KindConflict || pubErr.ConflictKind() != storage.ConflictAlreadyExists {
		t.Fatalf("second Publish: (%v, %v)", ck, pubErr)
	}
	second.CleanupNow()
	if _, err := os.Lstat(filepath.Join(realRoot, secondTemp)); !os.IsNotExist(err) {
		t.Fatalf("expected losing temp %q unlinked, err=%v", secondTemp, err)
	}
}
