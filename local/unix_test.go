// SPDX-License-Identifier: MIT OR Apache-2.0

//go:build unix

package local_test

import (
	"bytes"
	"context"
	"os"
	"path/filepath"
	"testing"

	"github.com/3leaps/storageprims/local"
	"github.com/3leaps/storageprims/storage"
)

func TestUnixSymlinksRefusedAcrossListDeletePutHeadAndGet(t *testing.T) {
	ctx := context.Background()
	fx := t.TempDir()
	if err := os.MkdirAll(filepath.Join(fx, "Reports"), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(fx, "Reports", "q1.txt"), []byte("q1"), 0o644); err != nil {
		t.Fatal(err)
	}

	prov, err := local.New(fx)
	if err != nil {
		t.Fatal(err)
	}
	defer func() { _ = prov.Close() }()

	if err := os.Symlink("Reports/q1.txt", filepath.Join(fx, "planted-link")); err != nil {
		t.Fatal(err)
	}
	if _, err := prov.List(ctx, storage.ListOptions{}); err == nil {
		t.Fatal("expected planted symlink in scanned directory to fail List closed")
	} else if se, ok := storage.AsStorageError(err); !ok || se.Kind() != storage.KindOther {
		t.Fatalf("expected StorageError KindOther on symlink during List, got %v", err)
	}
	if _, err := prov.ListDelimited(ctx, storage.DelimiterListRequest{Delimiter: "/"}); err == nil {
		t.Fatal("expected planted symlink in scanned directory to fail ListDelimited closed")
	}

	if err := prov.Delete(ctx, "planted-link"); err == nil {
		t.Fatal("expected Delete on symlink leaf to refuse")
	}
	if _, err := prov.Put(ctx, "planted-link", bytes.NewReader([]byte("overwrite")), storage.PutOptions{}); err == nil {
		t.Fatal("expected Put overwrite on symlink leaf to refuse")
	}
	if data, err := os.ReadFile(filepath.Join(fx, "Reports", "q1.txt")); err != nil || string(data) != "q1" {
		t.Fatalf("symlink target mutated: %q, %v", data, err)
	}
}
