// SPDX-License-Identifier: MIT OR Apache-2.0

package ops_test

import (
	"bytes"
	"context"
	"io"
	"testing"
	"time"

	"github.com/3leaps/storageprims/local"
	"github.com/3leaps/storageprims/ops"
	"github.com/3leaps/storageprims/storage"
)

func TestRelayCopyBetweenIndependentLocalRoots(t *testing.T) {
	ctx := context.Background()
	srcDir := t.TempDir()
	dstDir := t.TempDir()

	src, err := local.New(srcDir)
	if err != nil {
		t.Fatal(err)
	}
	defer func() { _ = src.Close() }()

	dst, err := local.New(dstDir)
	if err != nil {
		t.Fatal(err)
	}
	defer func() { _ = dst.Close() }()

	// Seed 200 KiB multi-chunk payload in source.
	payload := make([]byte, 200*1024)
	for i := range payload {
		payload[i] = byte((i * 31) & 0xff)
	}
	sz := uint64(len(payload))
	if _, err := src.Put(ctx, "artifacts/bundle.bin", bytes.NewReader(payload), storage.PutOptions{
		ContentLength: &sz,
	}); err != nil {
		t.Fatal(err)
	}

	budget, err := ops.NewTransferBudget(512*1024, 8*1024, 10*time.Second)
	if err != nil {
		t.Fatal(err)
	}

	// Stage 1: Multi-chunk MustNotExist relay succeeds.
	req := ops.NewRelayRequest(
		storage.ReadCurrent("artifacts/bundle.bin"),
		"mirror/bundle.bin",
		storage.PreconditionMustNotExist(),
		ops.MetadataPolicyNone,
		budget,
	)
	rec, fail := ops.RelayCopy(src, dst, req, storage.NewCancellation())
	if fail != nil {
		t.Fatalf("expected multi-chunk local relay success, got %v (cause: %v)", fail, fail.Cause())
	}
	if rec.Strategy() != storage.CopyStrategyRelay || rec.Enforcement() != storage.ReadEnforcementUnguarded {
		t.Fatalf("unexpected receipt strategy/enforcement: %v / %v", rec.Strategy(), rec.Enforcement())
	}
	if rec.SourceBytesConsumed() != sz || rec.DestinationBytesHandedOff() != sz {
		t.Fatalf("unexpected counters: (%d, %d)", rec.SourceBytesConsumed(), rec.DestinationBytesHandedOff())
	}

	rc, err := dst.Get(ctx, "mirror/bundle.bin")
	if err != nil {
		t.Fatal(err)
	}
	got, err := io.ReadAll(rc)
	_ = rc.Close()
	if err != nil || !bytes.Equal(got, payload) {
		t.Fatalf("relayed payload mismatch (len=%d err=%v)", len(got), err)
	}

	// Stage 2: Duplicate MustNotExist relay fails cleanly with ConflictAlreadyExists + NotCommitted.
	_, dupFail := ops.RelayCopy(src, dst, req, storage.NewCancellation())
	if dupFail == nil || dupFail.Kind() != ops.FailureDestination || dupFail.Commit() != storage.CommitNotCommitted {
		t.Fatalf("expected duplicate MustNotExist NotCommitted failure, got %#v", dupFail)
	}
	if ck, ok := storage.IsConflict(dupFail); !ok || ck != storage.ConflictAlreadyExists {
		t.Fatalf("expected ConflictAlreadyExists, got %v (%v)", ck, ok)
	}

	// Stage 3: Zero-byte relay succeeds.
	var zero uint64
	if _, err := src.Put(ctx, "empty.txt", bytes.NewReader(nil), storage.PutOptions{ContentLength: &zero}); err != nil {
		t.Fatal(err)
	}
	emptyReq := ops.NewRelayRequest(
		storage.ReadCurrent("empty.txt"),
		"mirror/empty.txt",
		storage.PreconditionNone(),
		ops.MetadataPolicyNone,
		budget,
	)
	emptyRec, emptyFail := ops.RelayCopy(src, dst, emptyReq, storage.NewCancellation())
	if emptyFail != nil || emptyRec.SourceBytesConsumed() != 0 || emptyRec.DestinationBytesHandedOff() != 0 {
		t.Fatalf("zero-byte local relay failed: rec=%v fail=%v", emptyRec, emptyFail)
	}

	// Stage 4: MetadataPolicyContentTypeOnly refuses at preflight into LocalProvider.
	metaReq := ops.NewRelayRequest(
		storage.ReadCurrent("empty.txt"),
		"mirror/never-created-meta.txt",
		storage.PreconditionNone(),
		ops.MetadataPolicyContentTypeOnly,
		budget,
	)
	_, metaFail := ops.RelayCopy(src, dst, metaReq, storage.NewCancellation())
	if metaFail == nil || metaFail.Kind() != ops.FailureAdmission || metaFail.Commit() != storage.CommitNotStarted || metaFail.Cause().Kind() != storage.ExtErrUnsupportedMetadata {
		t.Fatalf("expected preflight metadata refusal, got %#v", metaFail)
	}
	if _, err := dst.Head(ctx, "mirror/never-created-meta.txt"); !storage.IsNotFound(err) {
		t.Fatalf("expected mirror/never-created-meta.txt absent, got %v", err)
	}

	// Stage 5: Caller budget smaller than 200 KiB refuses before destination write.
	smallBudget, err := ops.NewTransferBudget(1024, 512, 5*time.Second)
	if err != nil {
		t.Fatal(err)
	}
	smallReq := ops.NewRelayRequest(
		storage.ReadCurrent("artifacts/bundle.bin"),
		"mirror/never-created-oversize.bin",
		storage.PreconditionNone(),
		ops.MetadataPolicyNone,
		smallBudget,
	)
	_, smallFail := ops.RelayCopy(src, dst, smallReq, storage.NewCancellation())
	if smallFail == nil || smallFail.Kind() != ops.FailureAdmission || smallFail.Commit() != storage.CommitNotStarted || smallFail.Cause().Kind() != storage.ExtErrLengthLimit {
		t.Fatalf("expected caller length limit refusal, got %#v", smallFail)
	}
	if _, err := dst.Head(ctx, "mirror/never-created-oversize.bin"); !storage.IsNotFound(err) {
		t.Fatalf("expected mirror/never-created-oversize.bin absent, got %v", err)
	}
}
