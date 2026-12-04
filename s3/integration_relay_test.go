//go:build integration

// SPDX-License-Identifier: MIT OR Apache-2.0

package s3_test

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

func TestIntegrationRelayBetweenTwoIndependentS3Handles(t *testing.T) {
	ctx := context.Background()
	srcBucket, _ := createTestBucket(t, true)  // versioned source bucket!
	dstBucket, _ := createTestBucket(t, false) // unversioned destination bucket!

	srcRoot := "tenant-alpha/exports"
	dstRoot := "tenant-bravo/imports"
	src := newLocalstackProvider(t, srcBucket, &srcRoot)
	dst := newLocalstackProvider(t, dstBucket, &dstRoot)

	// Seed v1 manifest in versioned source bucket
	v1Body := []byte(`{"revision":1,"payload":"alpha-v1"}`)
	v1Len := uint64(len(v1Body))
	ct := "application/json"
	if _, err := src.Put(ctx, "dataset/manifest.json", bytes.NewReader(v1Body), storage.PutOptions{
		ContentLength: &v1Len,
		ContentType:   &ct,
		Metadata:      map[string]string{"origin": "alpha", "revision": "1"},
	}); err != nil {
		t.Fatal(err)
	}
	obsV1, err := src.ObserveSource(ctx, "dataset/manifest.json")
	if err != nil || obsV1.Receipt.Validator == nil || obsV1.Receipt.NativeVersion == nil {
		t.Fatalf("ObserveSource v1 failed: %+v err=%v", obsV1, err)
	}
	v1ETag := *obsV1.Receipt.Validator
	v1Version := *obsV1.Receipt.NativeVersion

	budget, err := ops.NewTransferBudget(64*1024, 16, 15*time.Second)
	if err != nil {
		t.Fatal(err)
	}

	// Stage 1: Guarded ValidatorMatch(v1ETag) S3->S3 relay with MustNotExist + ContentTypeAndUserMetadata
	selV1ETag, err := src.BindGuardedRead("dataset/manifest.json", storage.ValidatorMatchSelector(v1ETag))
	if err != nil {
		t.Fatal(err)
	}
	rec1, fail1 := ops.RelayCopy(
		src,
		dst,
		ops.NewRelayRequest(
			storage.ReadGuarded(selV1ETag),
			"staged/manifest.json",
			storage.PreconditionMustNotExist(),
			ops.MetadataPolicyContentTypeAndUserMetadata,
			budget,
		),
		storage.NewCancellation(),
	)
	if fail1 != nil {
		t.Fatalf("Stage 1 S3->S3 relay failed: %v (cause: %v)", fail1, fail1.Cause())
	}
	if rec1.Strategy() != storage.CopyStrategyRelay || rec1.Enforcement() != storage.ReadEnforcementValidatorMatch {
		t.Fatalf("Stage 1 unexpected strategy/enforcement: %v / %v", rec1.Strategy(), rec1.Enforcement())
	}
	if rec1.Source().Path != "dataset/manifest.json" || rec1.Destination().Path != "staged/manifest.json" {
		t.Fatalf("Stage 1 paths were not root-stripped: src=%q dst=%q", rec1.Source().Path, rec1.Destination().Path)
	}
	dstFirstETag := *rec1.Destination().ETag

	dstHead1, err := dst.Head(ctx, "staged/manifest.json")
	if err != nil || dstHead1.ContentType == nil || *dstHead1.ContentType != "application/json" || dstHead1.Metadata["revision"] != "1" {
		t.Fatalf("Stage 1 dst Head mismatch: %+v err=%v", dstHead1, err)
	}

	// Stage 2: Duplicate MustNotExist relay fails with FailureDestination + CommitNotCommitted + ConflictAlreadyExists
	_, fail2 := ops.RelayCopy(
		src,
		dst,
		ops.NewRelayRequest(
			storage.ReadGuarded(selV1ETag),
			"staged/manifest.json",
			storage.PreconditionMustNotExist(),
			ops.MetadataPolicyContentTypeAndUserMetadata,
			budget,
		),
		storage.NewCancellation(),
	)
	if fail2 == nil || fail2.Kind() != ops.FailureDestination || fail2.Commit() != storage.CommitNotCommitted {
		t.Fatalf("Stage 2 expected duplicate NotCommitted failure, got %#v", fail2)
	}
	if ck, ok := storage.IsConflict(fail2); !ok || ck != storage.ConflictAlreadyExists {
		t.Fatalf("Stage 2 expected ConflictAlreadyExists, got %v (%v)", ck, ok)
	}

	// Stage 3: Overwrite source with v2; stale ValidatorMatch(v1ETag) fails at SourceOpen + NotStarted + TokenMismatch
	v2Body := []byte(`{"revision":2,"payload":"alpha-v2-updated"}`)
	v2Len := uint64(len(v2Body))
	if _, err := src.Put(ctx, "dataset/manifest.json", bytes.NewReader(v2Body), storage.PutOptions{
		ContentLength: &v2Len,
		ContentType:   &ct,
		Metadata:      map[string]string{"origin": "alpha", "revision": "2"},
	}); err != nil {
		t.Fatal(err)
	}
	_, fail3 := ops.RelayCopy(
		src,
		dst,
		ops.NewRelayRequest(
			storage.ReadGuarded(selV1ETag),
			"staged/never-created.json",
			storage.PreconditionMustNotExist(),
			ops.MetadataPolicyNone,
			budget,
		),
		storage.NewCancellation(),
	)
	if fail3 == nil || fail3.Kind() != ops.FailureSourceOpen || fail3.Commit() != storage.CommitNotStarted {
		t.Fatalf("Stage 3 expected stale SourceOpen NotStarted failure, got %#v", fail3)
	}
	if ck, ok := storage.IsConflict(fail3); !ok || ck != storage.ConflictTokenMismatch {
		t.Fatalf("Stage 3 expected ConflictTokenMismatch, got %v (%v)", ck, ok)
	}
	if _, err := dst.Head(ctx, "staged/never-created.json"); !storage.IsNotFound(err) {
		t.Fatalf("Stage 3 expected staged/never-created.json absent, got %v", err)
	}

	// Stage 4: Relay current v2 into staged/manifest.json with PreconditionMatch(dstFirstETag)
	rec4, fail4 := ops.RelayCopy(
		src,
		dst,
		ops.NewRelayRequest(
			storage.ReadCurrent("dataset/manifest.json"),
			"staged/manifest.json",
			storage.PreconditionMatch(dstFirstETag),
			ops.MetadataPolicyContentTypeAndUserMetadata,
			budget,
		),
		storage.NewCancellation(),
	)
	if fail4 != nil {
		t.Fatalf("Stage 4 Match relay failed: %v", fail4)
	}
	dstSecondETag := *rec4.Destination().ETag

	// Stage 5: Relay pinned NativeVersion(v1Version) from src into staged/manifest.json with PreconditionMatch(dstSecondETag)
	selV1Ver, err := src.BindGuardedRead("dataset/manifest.json", storage.NativeVersionSelector(v1Version))
	if err != nil {
		t.Fatal(err)
	}
	rec5, fail5 := ops.RelayCopy(
		src,
		dst,
		ops.NewRelayRequest(
			storage.ReadGuarded(selV1Ver),
			"staged/manifest.json",
			storage.PreconditionMatch(dstSecondETag),
			ops.MetadataPolicyContentTypeAndUserMetadata,
			budget,
		),
		storage.NewCancellation(),
	)
	if fail5 != nil || rec5.Enforcement() != storage.ReadEnforcementNativeVersion {
		t.Fatalf("Stage 5 NativeVersion relay failed: rec=%v fail=%v", rec5, fail5)
	}
	rcFinal, err := dst.Get(ctx, "staged/manifest.json")
	if err != nil {
		t.Fatal(err)
	}
	gotFinal, _ := io.ReadAll(rcFinal)
	_ = rcFinal.Close()
	if !bytes.Equal(gotFinal, v1Body) {
		t.Fatalf("Stage 5 expected restored v1 body %q, got %q", v1Body, gotFinal)
	}
	dstHead5, err := dst.Head(ctx, "staged/manifest.json")
	if err != nil || dstHead5.Metadata["revision"] != "1" {
		t.Fatalf("Stage 5 expected restored v1 metadata, got %+v err=%v", dstHead5, err)
	}
}

func TestIntegrationRelayBidirectionalBetweenLocalAndLocalStackS3(t *testing.T) {
	ctx := context.Background()
	bucket, _ := createTestBucket(t, false)
	hybridRoot := "hybrid-root"
	s3Prov := newLocalstackProvider(t, bucket, &hybridRoot)

	locProv, err := local.New(t.TempDir())
	if err != nil {
		t.Fatal(err)
	}
	defer func() { _ = locProv.Close() }()

	blob := []byte("bidirectional-local-s3-blob")
	blobLen := uint64(len(blob))
	var zero uint64
	if _, err := locProv.Put(ctx, "outbox/blob.bin", bytes.NewReader(blob), storage.PutOptions{ContentLength: &blobLen}); err != nil {
		t.Fatal(err)
	}
	if _, err := locProv.Put(ctx, "outbox/empty.bin", bytes.NewReader(nil), storage.PutOptions{ContentLength: &zero}); err != nil {
		t.Fatal(err)
	}

	budget, _ := ops.NewTransferBudget(64*1024, 32, 15*time.Second)

	// Local -> S3 (both non-empty and 0-byte)
	if _, fail := ops.RelayCopy(
		locProv,
		s3Prov,
		ops.NewRelayRequest(storage.ReadCurrent("outbox/blob.bin"), "s3box/blob.bin", storage.PreconditionMustNotExist(), ops.MetadataPolicyNone, budget),
		storage.NewCancellation(),
	); fail != nil {
		t.Fatalf("Local->S3 blob relay failed: %v", fail)
	}
	if _, fail := ops.RelayCopy(
		locProv,
		s3Prov,
		ops.NewRelayRequest(storage.ReadCurrent("outbox/empty.bin"), "s3box/empty.bin", storage.PreconditionMustNotExist(), ops.MetadataPolicyNone, budget),
		storage.NewCancellation(),
	); fail != nil {
		t.Fatalf("Local->S3 empty relay failed: %v", fail)
	}

	// S3 -> Local: observe S3 ETag, verify ContentTypeOnly refuses preflight into local, then relay guarded ValidatorMatch!
	obs, err := s3Prov.ObserveSource(ctx, "s3box/blob.bin")
	if err != nil || obs.Receipt.Validator == nil {
		t.Fatalf("ObserveSource failed: %+v %v", obs, err)
	}
	sel, err := s3Prov.BindGuardedRead("s3box/blob.bin", storage.ValidatorMatchSelector(*obs.Receipt.Validator))
	if err != nil {
		t.Fatal(err)
	}

	_, metaFail := ops.RelayCopy(
		s3Prov,
		locProv,
		ops.NewRelayRequest(storage.ReadGuarded(sel), "inbox/refused.bin", storage.PreconditionMustNotExist(), ops.MetadataPolicyContentTypeOnly, budget),
		storage.NewCancellation(),
	)
	if metaFail == nil || metaFail.Kind() != ops.FailureAdmission || metaFail.Commit() != storage.CommitNotStarted {
		t.Fatalf("expected S3->Local ContentTypeOnly refusal, got %#v", metaFail)
	}
	if _, err := locProv.Head(ctx, "inbox/refused.bin"); !storage.IsNotFound(err) {
		t.Fatalf("expected inbox/refused.bin absent, got %v", err)
	}

	recBack, failBack := ops.RelayCopy(
		s3Prov,
		locProv,
		ops.NewRelayRequest(storage.ReadGuarded(sel), "inbox/blob.bin", storage.PreconditionMustNotExist(), ops.MetadataPolicyNone, budget),
		storage.NewCancellation(),
	)
	if failBack != nil || recBack.Enforcement() != storage.ReadEnforcementValidatorMatch {
		t.Fatalf("S3->Local guarded relay failed: rec=%v fail=%v", recBack, failBack)
	}
	rcLocal, err := locProv.Get(ctx, "inbox/blob.bin")
	if err != nil {
		t.Fatal(err)
	}
	gotLocal, _ := io.ReadAll(rcLocal)
	_ = rcLocal.Close()
	if !bytes.Equal(gotLocal, blob) {
		t.Fatalf("S3->Local payload mismatch: %q", gotLocal)
	}
}
