// SPDX-License-Identifier: MIT OR Apache-2.0

//go:build windows

package rooted

import (
	"path/filepath"
	"testing"
	"unicode/utf16"
	"unsafe"

	"golang.org/x/sys/windows"

	"github.com/3leaps/storageprims/storage"
)

var procGetHandleInformation = windows.NewLazySystemDLL("kernel32.dll").NewProc("GetHandleInformation")

func assertNonInheritable(t *testing.T, h windows.Handle) {
	t.Helper()
	var flags uint32
	r1, _, err := procGetHandleInformation.Call(uintptr(h), uintptr(unsafe.Pointer(&flags)))
	if r1 == 0 {
		t.Fatalf("GetHandleInformation: %v", err)
	}
	if flags&windows.HANDLE_FLAG_INHERIT != 0 {
		t.Fatalf("expected non-inheritable handle, flags=%#x", flags)
	}
}

func TestWindowsRootPathSanitizationAndNonInheritableHandles(t *testing.T) {
	enc := func(s string) []uint16 { return utf16.Encode([]rune(s)) }
	dec := func(w []uint16) string { return string(utf16.Decode(w)) }

	for _, tc := range [][2]string{
		{`C:\\`, `C:\`},
		{`\\?\C:\\`, `\\?\C:\`},
		{`\\?\Volume{01234567-89ab-cdef-0123-456789abcdef}\\`, `\\?\Volume{01234567-89ab-cdef-0123-456789abcdef}\`},
		{`C:\store\root\/`, `C:\store\root`},
		{`.\`, `.`},
	} {
		got, stErr := sanitizeWindowsRootWide(enc(tc[0]))
		if stErr != nil || dec(got) != tc[1] {
			t.Fatalf("sanitize(%q) = (%q, %v), want %q", tc[0], dec(got), stErr, tc[1])
		}
	}

	for _, invalid := range []string{
		"",
		"..",
		`.\.`,
		`C:\store\root\.`,
		`C:\store\root\..`,
		`C:\store\root\...`,
		`C:\store\root\. `,
		`C:\store\root\ `,
		`C:\store\root `,
		`C:.`,
		`C:..`,
		`C: `,
	} {
		if _, stErr := sanitizeWindowsRootWide(enc(invalid)); stErr == nil {
			t.Fatalf("expected %q to be rejected", invalid)
		}
	}

	fx := t.TempDir()
	root, stErr := Open(fx)
	if stErr != nil {
		t.Fatal(stErr)
	}
	defer func() { _ = root.Close() }()
	assertNonInheritable(t, windows.Handle(root.dirFile.Fd()))

	staged, stErr := root.CreateStagedPut("branch/once.bin", storage.OpPut)
	if stErr != nil {
		t.Fatal(stErr)
	}
	assertNonInheritable(t, windows.Handle(staged.parent.Fd()))
	assertNonInheritable(t, windows.Handle(staged.file.Fd()))
	assertNonInheritable(t, windows.Handle(staged.cleanupHandle.Fd()))
	tempName := staged.TempName()
	if _, err := staged.File().Write([]byte("partial")); err != nil {
		t.Fatal(err)
	}
	staged.CleanupNow()
	p, err := windows.UTF16PtrFromString(filepath.Join(fx, "branch", tempName))
	if err != nil {
		t.Fatal(err)
	}
	if _, err := windows.GetFileAttributes(p); err == nil {
		t.Fatalf("expected aborted staging entry %q deleted", tempName)
	}
}
