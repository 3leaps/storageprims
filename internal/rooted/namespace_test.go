// SPDX-License-Identifier: MIT OR Apache-2.0

package rooted

import (
	"strings"
	"testing"

	"github.com/3leaps/storageprims/storage"
)

func TestNamespaceValidationAndReservedAliases(t *testing.T) {
	for _, bad := range []string{"", "/a", "a/", "a//b", ".", "../a", "a/../b", "a/./b", "a\x00b"} {
		if err := ValidateKey(bad, storage.OpPut); err == nil {
			t.Fatalf("expected invalid key %q to fail", bad)
		}
	}
	if err := ValidateKey(strings.Repeat("é", 512), storage.OpPut); err != nil {
		t.Fatalf("1024 UTF-8 bytes rejected: %v", err)
	}
	if err := ValidateKey(strings.Repeat("é", 512)+"a", storage.OpPut); err == nil {
		t.Fatal("1025 UTF-8 bytes accepted")
	}

	for _, reserved := range []string{
		".storageprims-tmp",
		".storageprims-tmp-0123abcdef",
		".STORAGEPRIMS-TMP-0123ABCDEF",
		".\u017ftorageprim\u017f-tmp-99",
		".storagepr\u0130ms-tmp-99",
		".storagepr\u0131ms-tmp-99",
		".storageprims-tmp...",
		".storageprims-tmp   ",
		"nested/.Storageprims-Tmp-42/file.bin",
		"nested/.storageprims-tmp",
	} {
		if err := ValidateKey(reserved, storage.OpPut); err == nil {
			t.Fatalf("expected reserved rejection for %q", reserved)
		}
	}
	for _, allowed := range []string{
		".storage",
		".storageprims",
		"storageprims-tmp-123",
		"nested/.storageprims-other",
		".gitignore",
		"a-b/a.txt",
	} {
		if err := ValidateKey(allowed, storage.OpPut); err != nil {
			t.Fatalf("expected %q to remain caller-usable: %v", allowed, err)
		}
	}

	for _, winBad := range []string{"CON", "con.txt", "COM1", "LPT9.log", "aux", "NUL", "a:", `a\b`, "a.", "a ", "a*", "COM¹.txt"} {
		if !WindowsInvalid(winBad) {
			t.Fatalf("expected WindowsInvalid(%q) = true", winBad)
		}
	}
	for _, winGood := range []string{"console", "COM10", "LPT0", "résumé.txt", "sample.bin"} {
		if WindowsInvalid(winGood) {
			t.Fatalf("expected WindowsInvalid(%q) = false", winGood)
		}
	}

	if got := FormatRFC3339UTC(0, 0); got == nil || *got != "1970-01-01T00:00:00Z" {
		t.Fatalf("FormatRFC3339UTC(0) = %v", got)
	}
	if got := FormatRFC3339UTC(951_827_696, 0); got == nil || *got != "2000-02-29T12:34:56Z" {
		t.Fatalf("FormatRFC3339UTC(leap) = %v", got)
	}
	if got := FormatWindowsFiletime(116_444_736_000_000_000); got == nil || *got != "1970-01-01T00:00:00Z" {
		t.Fatalf("FormatWindowsFiletime(epoch) = %v", got)
	}
}
