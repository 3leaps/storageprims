// SPDX-License-Identifier: MIT OR Apache-2.0

package local

import (
	"bytes"
	"context"
	"errors"
	"fmt"
	"io"
	"math"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/3leaps/storageprims/internal/rooted"
	"github.com/3leaps/storageprims/storage"
)

func assertErrorChainRedactsRoot(t *testing.T, err error, rootPath string) {
	t.Helper()
	for cur := err; cur != nil; cur = errors.Unwrap(cur) {
		formatted := fmt.Sprintf("%v %+v %#v", cur, cur, cur)
		if strings.Contains(formatted, rootPath) {
			t.Fatalf("root path %q leaked in error chain: %s", rootPath, formatted)
		}
	}
}

type failingReader struct {
	prefix  []byte
	emitted bool
}

func (f *failingReader) Read(p []byte) (int, error) {
	if !f.emitted {
		f.emitted = true
		n := copy(p, f.prefix)
		return n, nil
	}
	return 0, errors.New("synthetic body read failure")
}

func collectReader(t *testing.T, rc io.ReadCloser) []byte {
	t.Helper()
	defer func() { _ = rc.Close() }()
	data, err := io.ReadAll(rc)
	if err != nil {
		t.Fatalf("ReadAll: %v", err)
	}
	return data
}

func TestCapabilitiesProbeAndBasicCRUDConformance(t *testing.T) {
	ctx := context.Background()
	fx := t.TempDir()
	prov, err := New(fx)
	if err != nil {
		t.Fatal(err)
	}
	defer func() { _ = prov.Close() }()

	if strings.Contains(fmt.Sprintf("%v %+v %#v", prov, prov, prov), fx) {
		t.Fatal("Provider formatting leaked root path")
	}
	if prov.ProviderKind() != storage.ProviderLocal {
		t.Fatalf("ProviderKind = %v", prov.ProviderKind())
	}
	wantCaps := []storage.Capability{
		storage.CapDelimiterListing,
		storage.CapCredentialProbe,
		storage.CapConditionalPut,
	}
	if !slices.Equal(prov.Capabilities(), wantCaps) {
		t.Fatalf("Capabilities = %v, want %v", prov.Capabilities(), wantCaps)
	}
	if prov.GuardedReads() != nil || prov.ReadResponses() == nil || prov.AdmittedPuts() == nil {
		t.Fatal("unexpected optional extension discovery")
	}

	delim, err := storage.RequireDelimiterListing(prov)
	if err != nil {
		t.Fatal(err)
	}
	if !delim.SupportsDelimiter("/") || delim.SupportsDelimiter("-") || delim.SupportsDelimiter("") {
		t.Fatal("unexpected SupportsDelimiter result")
	}

	probe, err := prov.Probe(ctx)
	if err != nil {
		t.Fatal(err)
	}
	if probe.Provider != storage.ProviderLocal ||
		probe.Endpoint != nil ||
		probe.CredentialSource != storage.CredentialKindNone() ||
		probe.Scope != storage.ProbeScopeConfiguredContainer {
		t.Fatalf("unexpected ProbeResult: %+v", probe)
	}

	payload := []byte("0123456789abcdef")
	pLen := uint64(len(payload))
	putRes, err := prov.Put(ctx, "nested/dir/object.bin", bytes.NewReader(payload), storage.PutOptions{
		ContentLength: &pLen,
	})
	if err != nil {
		t.Fatal(err)
	}
	if putRes.Path != "nested/dir/object.bin" || putRes.Size == nil || *putRes.Size != 16 || putRes.ETag != nil {
		t.Fatalf("unexpected PutResult: %+v", putRes)
	}

	meta, err := prov.Head(ctx, "nested/dir/object.bin")
	if err != nil {
		t.Fatal(err)
	}
	if meta.Path != "nested/dir/object.bin" || meta.Size != 16 || meta.LastModified == nil || !strings.HasSuffix(*meta.LastModified, "Z") {
		t.Fatalf("unexpected Head metadata: %+v", meta)
	}

	rc, err := prov.Get(ctx, "nested/dir/object.bin")
	if err != nil {
		t.Fatal(err)
	}
	if got := collectReader(t, rc); !bytes.Equal(got, payload) {
		t.Fatalf("Get bytes = %q", got)
	}

	// Exact range and clamped-past-EOF range.
	rMid, err := prov.GetRange(ctx, storage.GetRangeRequest{Key: "nested/dir/object.bin", Offset: 4, Length: 6})
	if err != nil {
		t.Fatal(err)
	}
	if got := collectReader(t, rMid); string(got) != "456789" {
		t.Fatalf("mid range = %q", got)
	}

	rClamp, err := prov.GetRange(ctx, storage.GetRangeRequest{Key: "nested/dir/object.bin", Offset: 12, Length: 100})
	if err != nil {
		t.Fatal(err)
	}
	if got := collectReader(t, rClamp); string(got) != "cdef" {
		t.Fatalf("clamped range = %q", got)
	}

	for _, badRange := range []struct {
		req     storage.GetRangeRequest
		wantArg string
	}{
		{storage.GetRangeRequest{Key: "nested/dir/object.bin", Offset: 0, Length: 0}, "length"},
		{storage.GetRangeRequest{Key: "nested/dir/object.bin", Offset: 16, Length: 1}, "offset"},
		{storage.GetRangeRequest{Key: "nested/dir/object.bin", Offset: math.MaxUint64, Length: 2}, "length"},
	} {
		_, err := prov.GetRange(ctx, badRange.req)
		se, ok := storage.AsStorageError(err)
		if !ok || se.Kind() != storage.KindInvalidArgument || se.Argument() != badRange.wantArg {
			t.Fatalf("GetRange(%+v): got (%v, %v), want InvalidArgument(%q)", badRange.req, se, err, badRange.wantArg)
		}
	}

	// In-root copy and self-copy.
	copied, err := prov.Copy(ctx, storage.CopyRequest{Source: "nested/dir/object.bin", Destination: "copied/out.bin"})
	if err != nil {
		t.Fatal(err)
	}
	if copied.Strategy != storage.CopyStrategyNative || copied.BytesCopied == nil || *copied.BytesCopied != 16 {
		t.Fatalf("unexpected CopyResult: %+v", copied)
	}
	selfCopied, err := prov.Copy(ctx, storage.CopyRequest{Source: "copied/out.bin", Destination: "copied/out.bin"})
	if err != nil || selfCopied.BytesCopied == nil || *selfCopied.BytesCopied != 16 {
		t.Fatalf("self-copy failed: %+v, %v", selfCopied, err)
	}
	rcCopied, err := prov.Get(ctx, "copied/out.bin")
	if err != nil {
		t.Fatal(err)
	}
	if got := collectReader(t, rcCopied); !bytes.Equal(got, payload) {
		t.Fatalf("copied content = %q", got)
	}

	// Idempotent Delete.
	if err := prov.Delete(ctx, "copied/out.bin"); err != nil {
		t.Fatal(err)
	}
	if err := prov.Delete(ctx, "copied/out.bin"); err != nil {
		t.Fatal(err)
	}
	if err := prov.Delete(ctx, "never-existed-dir/never-existed.bin"); err != nil {
		t.Fatal(err)
	}
	_, headMissingErr := prov.Head(ctx, "copied/out.bin")
	if !storage.IsNotFound(headMissingErr) {
		t.Fatalf("expected NotFound after Delete, got %v", headMissingErr)
	}
	assertErrorChainRedactsRoot(t, headMissingErr, fx)
}

func TestKeyLengthCeilingAndFailedWriteCleanup(t *testing.T) {
	ctx := context.Background()
	fx := t.TempDir()
	prov, err := New(fx)
	if err != nil {
		t.Fatal(err)
	}
	defer func() { _ = prov.Close() }()

	prefixDir := "uncreated-parent"
	mid := strings.Join([]string{
		strings.Repeat("m", 200),
		strings.Repeat("n", 200),
		strings.Repeat("p", 200),
		strings.Repeat("q", 200),
	}, "/")
	rem := 1025 - len(prefixDir) - 1 - len(mid) - 1
	oversizeKey := prefixDir + "/" + mid + "/" + strings.Repeat("x", rem)
	if len(oversizeKey) != 1025 {
		t.Fatalf("oversizeKey len = %d", len(oversizeKey))
	}
	if _, err := prov.Put(ctx, oversizeKey, bytes.NewReader([]byte("abc")), storage.PutOptions{}); err == nil {
		t.Fatal("expected 1025-byte key rejection")
	}
	if _, err := os.Stat(filepath.Join(fx, prefixDir)); !os.IsNotExist(err) {
		t.Fatalf("expected %q not created before key validation", prefixDir)
	}

	exactRem := 1024 - len("ok-parent/") - len(mid) - 1
	exactKey := "ok-parent/" + mid + "/" + strings.Repeat("y", exactRem)
	if len(exactKey) != 1024 {
		t.Fatalf("exactKey len = %d", len(exactKey))
	}
	if _, err := prov.Put(ctx, exactKey, bytes.NewReader([]byte("ok")), storage.PutOptions{}); err != nil {
		t.Fatalf("1024-byte key failed: %v", err)
	}

	overlongSegKey := "seg-parent/" + strings.Repeat("z", 300)
	if _, err := prov.Put(ctx, overlongSegKey, bytes.NewReader([]byte("no")), storage.PutOptions{}); err == nil {
		t.Fatal("expected >255-byte single segment to fail")
	}

	ten := uint64(10)
	if _, err := prov.Put(ctx, "mismatch.bin", bytes.NewReader([]byte("short")), storage.PutOptions{ContentLength: &ten}); err == nil {
		t.Fatal("expected short stream mismatch failure")
	}
	if _, err := os.Stat(filepath.Join(fx, "mismatch.bin")); !os.IsNotExist(err) {
		t.Fatal("mismatch.bin should not exist")
	}

	_, streamErr := prov.Put(ctx, "broken.bin", &failingReader{prefix: []byte("part")}, storage.PutOptions{})
	if se, ok := storage.AsStorageError(streamErr); !ok || se.Kind() != storage.KindIO {
		t.Fatalf("expected IO error on failing stream, got %v", streamErr)
	}
	assertErrorChainRedactsRoot(t, streamErr, fx)
	if _, err := os.Stat(filepath.Join(fx, "broken.bin")); !os.IsNotExist(err) {
		t.Fatal("broken.bin should not exist")
	}

	entries, err := os.ReadDir(fx)
	if err != nil {
		t.Fatal(err)
	}
	for _, ent := range entries {
		if strings.HasPrefix(ent.Name(), ".storageprims-tmp") {
			t.Fatalf("unexpected leftover staging file: %s", ent.Name())
		}
	}
}

func TestConcurrentCreateOnlySingleWinnerWithoutTempResidue(t *testing.T) {
	ctx := context.Background()
	fx := t.TempDir()
	prov, err := New(fx)
	if err != nil {
		t.Fatal(err)
	}
	defer func() { _ = prov.Close() }()

	const contenders = 16
	start := make(chan struct{})
	var wg sync.WaitGroup
	var mu sync.Mutex
	var winners [][]byte
	conflicts := 0

	for idx := range contenders {
		wg.Add(1)
		go func(i int) {
			defer wg.Done()
			payload := []byte(fmt.Sprintf("contender-%02d", i))
			pLen := uint64(len(payload))
			<-start
			_, putErr := prov.Put(ctx, "race/winner.txt", bytes.NewReader(payload), storage.PutOptions{
				ContentLength: &pLen,
				Precondition:  storage.PreconditionMustNotExist(),
			})
			mu.Lock()
			defer mu.Unlock()
			if putErr == nil {
				winners = append(winners, payload)
				return
			}
			if ck, ok := storage.IsConflict(putErr); ok && ck == storage.ConflictAlreadyExists {
				conflicts++
				return
			}
			t.Errorf("unexpected error in create-only race: %v", putErr)
		}(idx)
	}
	close(start)
	wg.Wait()

	if len(winners) != 1 || conflicts != contenders-1 {
		t.Fatalf("winners=%d conflicts=%d", len(winners), conflicts)
	}
	rc, err := prov.Get(ctx, "race/winner.txt")
	if err != nil {
		t.Fatal(err)
	}
	if stored := collectReader(t, rc); !bytes.Equal(stored, winners[0]) {
		t.Fatalf("stored=%q want=%q", stored, winners[0])
	}
	raceEntries, err := os.ReadDir(filepath.Join(fx, "race"))
	if err != nil {
		t.Fatal(err)
	}
	if len(raceEntries) != 1 || raceEntries[0].Name() != "winner.txt" {
		t.Fatalf("unexpected race directory entries: %v", raceEntries)
	}
}

func TestReadResponseAdmittedPutAndSyncFaultCommitKnowledge(t *testing.T) {
	fx := t.TempDir()
	prov, err := New(fx)
	if err != nil {
		t.Fatal(err)
	}
	defer func() { _ = prov.Close() }()

	sup := prov.PutSupport()
	if sup.Mode() != storage.WriteModeSinglePart || !sup.Unconditional() || !sup.CreateOnly() ||
		sup.ValidatorMatch() || sup.ContentType() || sup.UserMetadata() || sup.MaxContentLength() != math.MaxUint64 {
		t.Fatalf("unexpected PutSupport: %+v", sup)
	}

	three := uint64(3)
	ct := "text/plain"
	if _, extErr := prov.AdmitPut("meta.bin", storage.PutOptions{ContentLength: &three, ContentType: &ct}, storage.WriteModeSinglePart); extErr == nil || extErr.Kind() != storage.ExtErrUnsupportedMetadata {
		t.Fatalf("expected UnsupportedMetadata for content_type, got %v", extErr)
	}
	if _, extErr := prov.AdmitPut("meta.bin", storage.PutOptions{ContentLength: &three, Metadata: map[string]string{"k": "v"}}, storage.WriteModeSinglePart); extErr == nil || extErr.Kind() != storage.ExtErrUnsupportedMetadata {
		t.Fatalf("expected UnsupportedMetadata for metadata, got %v", extErr)
	}
	if _, extErr := prov.AdmitPut("match.bin", storage.PutOptions{ContentLength: &three, Precondition: storage.PreconditionMatch(`"etag"`)}, storage.WriteModeSinglePart); extErr == nil || extErr.Kind() != storage.ExtErrUnsupportedPredicate {
		t.Fatalf("expected UnsupportedPredicate, got %v", extErr)
	}
	if _, extErr := prov.AdmitPut("len.bin", storage.PutOptions{}, storage.WriteModeSinglePart); extErr == nil || extErr.Kind() != storage.ExtErrLengthRequired {
		t.Fatalf("expected LengthRequired, got %v", extErr)
	}

	seven := uint64(7)
	prep, extErr := prov.AdmitPut("deferred-dir/item.bin", storage.PutOptions{
		ContentLength: &seven,
		Precondition:  storage.PreconditionMustNotExist(),
	}, storage.WriteModeSinglePart)
	if extErr != nil {
		t.Fatal(extErr)
	}
	if _, err := os.Stat(filepath.Join(fx, "deferred-dir")); !os.IsNotExist(err) {
		t.Fatal("AdmitPut performed filesystem I/O prematurely")
	}

	preCancelled := storage.NewCancellation()
	preCancelled.Cancel()
	prepCancel, _ := prov.AdmitPut("never-started/item.bin", storage.PutOptions{ContentLength: &seven}, storage.WriteModeSinglePart)
	_, failNotStarted := prepCancel.Execute(bytes.NewReader([]byte("payload")), storage.NewOperationControl(time.Now().Add(5*time.Second), preCancelled))
	if failNotStarted == nil || failNotStarted.Commit() != storage.CommitNotStarted || failNotStarted.Err().Kind() != storage.ExtErrCancelled {
		t.Fatalf("expected CommitNotStarted + ExtErrCancelled, got %v", failNotStarted)
	}
	if _, err := os.Stat(filepath.Join(fx, "never-started")); !os.IsNotExist(err) {
		t.Fatal("never-started dir should not exist")
	}

	ctrl := storage.NewOperationControl(time.Now().Add(5*time.Second), storage.NewCancellation())
	putRes, putFail := prep.Execute(bytes.NewReader([]byte("payload")), ctrl)
	if putFail != nil {
		t.Fatalf("Execute failed: %v", putFail)
	}
	if putRes.Path != "deferred-dir/item.bin" || putRes.Size == nil || *putRes.Size != 7 {
		t.Fatalf("unexpected PutResult: %+v", putRes)
	}

	// Single-use enforcement on PreparedPut.
	if _, secondFail := prep.Execute(bytes.NewReader([]byte("payload")), ctrl); secondFail == nil || secondFail.Commit() != storage.CommitNotStarted {
		t.Fatalf("expected second Execute on single-use PreparedPut to fail CommitNotStarted, got %v", secondFail)
	}

	rs := prov.ReadSupport()
	if !rs.Current() || rs.NativeVersion() || rs.ValidatorMatch() {
		t.Fatalf("unexpected ReadSupport: %+v", rs)
	}
	resp, rErr := prov.ReadResponse(storage.ReadCurrent("deferred-dir/item.bin"), ctrl)
	if rErr != nil {
		t.Fatalf("ReadResponse: %v", rErr)
	}
	if resp.Enforcement() != storage.ReadEnforcementUnguarded ||
		resp.Receipt().Path != "deferred-dir/item.bin" ||
		resp.Receipt().TotalSize == nil || *resp.Receipt().TotalSize != 7 ||
		resp.Receipt().NativeVersion != nil || resp.Receipt().Validator != nil {
		t.Fatalf("unexpected ReadResponse receipt/enforcement: %+v", resp.Receipt())
	}
	if ctVal, ok := resp.Metadata().ContentType().Value(); !ok || ctVal != nil {
		t.Fatalf("expected Available(nil) ContentType, got (%v, %v)", ctVal, ok)
	}
	if mdVal, ok := resp.Metadata().UserMetadata().Value(); !ok || len(mdVal) != 0 {
		t.Fatalf("expected Available(empty) UserMetadata, got (%v, %v)", mdVal, ok)
	}
	reader, _, _, _ := resp.IntoParts()
	if got := collectReader(t, reader); string(got) != "payload" {
		t.Fatalf("ReadResponse body = %q", got)
	}

	// SyncFault tests: pre-publish -> NotCommitted + unlinked; post-publish -> Committed + preserved!
	five := uint64(5)
	four := uint64(4)
	prov.setSyncFault(syncFaultBeforePublish)
	prepBefore, _ := prov.AdmitPut("before.bin", storage.PutOptions{ContentLength: &five}, storage.WriteModeSinglePart)
	_, failBefore := prepBefore.Execute(bytes.NewReader([]byte("alpha")), storage.NewOperationControl(time.Now().Add(5*time.Second), storage.NewCancellation()))
	if failBefore == nil || failBefore.Commit() != storage.CommitNotCommitted {
		t.Fatalf("expected CommitNotCommitted on pre-publish sync fault, got %v", failBefore)
	}
	if _, err := os.Stat(filepath.Join(fx, "before.bin")); !os.IsNotExist(err) {
		t.Fatal("before.bin should not exist")
	}

	prov.setSyncFault(syncFaultAfterPublish)
	prepAfter, _ := prov.AdmitPut("after.bin", storage.PutOptions{ContentLength: &four}, storage.WriteModeSinglePart)
	_, failAfter := prepAfter.Execute(bytes.NewReader([]byte("beta")), storage.NewOperationControl(time.Now().Add(5*time.Second), storage.NewCancellation()))
	if failAfter == nil || failAfter.Commit() != storage.CommitCommitted {
		t.Fatalf("expected CommitCommitted on post-publish sync fault, got %v", failAfter)
	}
	if data, err := os.ReadFile(filepath.Join(fx, "after.bin")); err != nil || string(data) != "beta" {
		t.Fatalf("after.bin not preserved: (%q, %v)", data, err)
	}

	prov.setSyncFault(syncFaultCancelAfterPublish)
	prepCancelAfter, _ := prov.AdmitPut("cancel-after.bin", storage.PutOptions{ContentLength: &five}, storage.WriteModeSinglePart)
	_, failCancelAfter := prepCancelAfter.Execute(bytes.NewReader([]byte("gamma")), storage.NewOperationControl(time.Now().Add(5*time.Second), storage.NewCancellation()))
	if failCancelAfter == nil || failCancelAfter.Commit() != storage.CommitCommitted || failCancelAfter.Err().Kind() != storage.ExtErrCancelled {
		t.Fatalf("expected CommitCommitted + ExtErrCancelled, got %v", failCancelAfter)
	}
	if data, err := os.ReadFile(filepath.Join(fx, "cancel-after.bin")); err != nil || string(data) != "gamma" {
		t.Fatalf("cancel-after.bin not preserved: (%q, %v)", data, err)
	}
	prov.setSyncFault(syncFaultNone)
}

type coordinatedReader struct {
	entered   chan struct{}
	release   chan struct{}
	remaining []byte
	mu        sync.Mutex
	active    bool
	calls     int
}

func (r *coordinatedReader) Read(p []byte) (int, error) {
	r.mu.Lock()
	if r.active {
		r.mu.Unlock()
		return 0, errors.New("concurrent Read detected on caller stream")
	}
	r.active = true
	callIdx := r.calls
	r.calls++
	r.mu.Unlock()

	if callIdx == 0 {
		close(r.entered)
		<-r.release
	}

	r.mu.Lock()
	var n int
	var err error
	if len(r.remaining) == 0 {
		err = io.EOF
	} else {
		n = copy(p, r.remaining)
		r.remaining = r.remaining[n:]
	}
	r.active = false
	r.mu.Unlock()
	return n, err
}

func (r *coordinatedReader) isActive() bool {
	r.mu.Lock()
	defer r.mu.Unlock()
	return r.active
}

func TestPreparedPutInFlightReadOwnershipOnCancelAndDeadline(t *testing.T) {
	fx := t.TempDir()
	prov, err := New(fx)
	if err != nil {
		t.Fatal(err)
	}
	defer func() { _ = prov.Close() }()

	eight := uint64(8)

	// 1. Cancellation during an in-flight Read: Execute must wait for the
	// cooperative Read to return (never orphaning a background Read on caller's
	// stream), return CommitNotCommitted + ExtErrCancelled, leave caller stream
	// idle/reusable, and leave zero target or temp residue.
	cancelReader := &coordinatedReader{
		entered:   make(chan struct{}),
		release:   make(chan struct{}),
		remaining: []byte("abcdefgh"),
	}
	prepCancel, extErr := prov.AdmitPut("cancel-inflight.bin", storage.PutOptions{ContentLength: &eight}, storage.WriteModeSinglePart)
	if extErr != nil {
		t.Fatal(extErr)
	}
	cancelLatch := storage.NewCancellation()
	cancelDone := make(chan *storage.PutFailure, 1)
	go func() {
		_, fail := prepCancel.Execute(cancelReader, storage.NewOperationControl(time.Now().Add(5*time.Second), cancelLatch))
		cancelDone <- fail
	}()

	select {
	case <-cancelReader.entered:
	case <-time.After(2 * time.Second):
		t.Fatal("timed out waiting for Execute to enter Read")
	}
	cancelLatch.Cancel()
	select {
	case earlyFail := <-cancelDone:
		t.Fatalf("Execute returned before in-flight Read completed (violating stream ownership): %v", earlyFail)
	case <-time.After(25 * time.Millisecond):
	}
	close(cancelReader.release)

	var cancelFail *storage.PutFailure
	select {
	case cancelFail = <-cancelDone:
	case <-time.After(2 * time.Second):
		t.Fatal("timed out waiting for Execute after releasing Read")
	}
	if cancelReader.isActive() {
		t.Fatal("reader remained active after Execute returned")
	}
	if cancelFail == nil || cancelFail.Commit() != storage.CommitNotCommitted || cancelFail.Err().Kind() != storage.ExtErrCancelled {
		t.Fatalf("expected CommitNotCommitted + ExtErrCancelled, got %v", cancelFail)
	}
	rest, rErr := io.ReadAll(cancelReader)
	if rErr != nil || string(rest) != "" {
		t.Fatalf("caller reuse of reader after Execute failed: (%q, %v)", rest, rErr)
	}
	if _, err := os.Stat(filepath.Join(fx, "cancel-inflight.bin")); !os.IsNotExist(err) {
		t.Fatal("cancel-inflight.bin should not exist")
	}

	// 2. Deadline expiry during an in-flight Read: Execute waits for the
	// cooperative Read to return, classifies ExtErrDeadline + CommitNotCommitted,
	// restores exclusive stream ownership, and leaves zero residue.
	deadlineReader := &coordinatedReader{
		entered:   make(chan struct{}),
		release:   make(chan struct{}),
		remaining: []byte("12345678"),
	}
	prepDeadline, extErr := prov.AdmitPut("deadline-inflight.bin", storage.PutOptions{ContentLength: &eight}, storage.WriteModeSinglePart)
	if extErr != nil {
		t.Fatal(extErr)
	}
	deadlineAt := time.Now().Add(30 * time.Millisecond)
	deadlineDone := make(chan *storage.PutFailure, 1)
	go func() {
		_, fail := prepDeadline.Execute(deadlineReader, storage.NewOperationControl(deadlineAt, storage.NewCancellation()))
		deadlineDone <- fail
	}()

	select {
	case <-deadlineReader.entered:
	case <-time.After(2 * time.Second):
		t.Fatal("timed out waiting for deadline Execute to enter Read")
	}
	time.Sleep(time.Until(deadlineAt) + 15*time.Millisecond)
	select {
	case earlyFail := <-deadlineDone:
		t.Fatalf("Execute returned on deadline while Read was still blocked: %v", earlyFail)
	default:
	}
	close(deadlineReader.release)

	var deadlineFail *storage.PutFailure
	select {
	case deadlineFail = <-deadlineDone:
	case <-time.After(2 * time.Second):
		t.Fatal("timed out waiting for deadline Execute after releasing Read")
	}
	if deadlineReader.isActive() {
		t.Fatal("deadline reader remained active after Execute returned")
	}
	if deadlineFail == nil || deadlineFail.Commit() != storage.CommitNotCommitted || deadlineFail.Err().Kind() != storage.ExtErrDeadline {
		t.Fatalf("expected CommitNotCommitted + ExtErrDeadline, got %v", deadlineFail)
	}
	if _, err := os.Stat(filepath.Join(fx, "deadline-inflight.bin")); !os.IsNotExist(err) {
		t.Fatal("deadline-inflight.bin should not exist")
	}

	entries, err := os.ReadDir(fx)
	if err != nil {
		t.Fatal(err)
	}
	for _, ent := range entries {
		if strings.HasPrefix(ent.Name(), ".storageprims-tmp") {
			t.Fatalf("unexpected temp residue after in-flight aborts: %s", ent.Name())
		}
	}
}

func TestListingOrderReservedExclusionDelimiterBudgetAndRandomOracle(t *testing.T) {
	ctx := context.Background()
	fx := t.TempDir()
	for _, d := range []string{"a", "empty", ".storageprims-tmp-dir"} {
		if err := os.MkdirAll(filepath.Join(fx, d), 0o755); err != nil {
			t.Fatal(err)
		}
	}
	for name, body := range map[string]string{
		"a-b":                          "1",
		"a.txt":                        "22",
		"a/b":                          "333",
		"a/z":                          "4444",
		"a0":                           "55555",
		".storageprims-tmp-stale":      "crash-residue",
		".STORAGEPRIMS-TMP-UPPER":      "upper-residue",
		".\u017ftorageprims-tmp-longs": "unicode-residue",
		".storageprims-tmp-dir/inside": "hidden",
	} {
		if err := os.WriteFile(filepath.Join(fx, filepath.FromSlash(name)), []byte(body), 0o644); err != nil {
			t.Fatal(err)
		}
	}

	prov, err := New(fx)
	if err != nil {
		t.Fatal(err)
	}
	defer func() { _ = prov.Close() }()

	all, err := prov.List(ctx, storage.ListOptions{})
	if err != nil {
		t.Fatal(err)
	}
	var keys []string
	for _, o := range all.Objects {
		keys = append(keys, o.Path)
	}
	wantKeys := []string{"a-b", "a.txt", "a/b", "a/z", "a0"}
	if !slices.Equal(keys, wantKeys) || all.IsTruncated || all.ContinuationToken != nil {
		t.Fatalf("flat list = (%v, %t, %v), want %v", keys, all.IsTruncated, all.ContinuationToken, wantKeys)
	}

	// Page 1-by-1 across flat list.
	var paged []string
	var tok *string
	one := uint32(1)
	for {
		page, err := prov.List(ctx, storage.ListOptions{ContinuationToken: tok, MaxKeys: &one})
		if err != nil {
			t.Fatal(err)
		}
		if page.ContinuationToken != nil && strings.Contains(*page.ContinuationToken, fx) {
			t.Fatal("continuation token leaked root path")
		}
		for _, o := range page.Objects {
			paged = append(paged, o.Path)
		}
		if !page.IsTruncated {
			break
		}
		tok = page.ContinuationToken
	}
	if !slices.Equal(paged, wantKeys) {
		t.Fatalf("paged keys = %v, want %v", paged, wantKeys)
	}

	// Delimiter listing ("/") with max_keys = 2 paging.
	two := uint32(2)
	p1, err := prov.ListDelimited(ctx, storage.DelimiterListRequest{Delimiter: "/", MaxKeys: &two})
	if err != nil {
		t.Fatal(err)
	}
	if len(p1.Objects) != 2 || p1.Objects[0].Path != "a-b" || p1.Objects[1].Path != "a.txt" || len(p1.CommonPrefixes) != 0 || !p1.IsTruncated {
		t.Fatalf("delim page 1 = %+v", p1)
	}
	p2, err := prov.ListDelimited(ctx, storage.DelimiterListRequest{Delimiter: "/", ContinuationToken: p1.ContinuationToken, MaxKeys: &two})
	if err != nil {
		t.Fatal(err)
	}
	if len(p2.Objects) != 1 || p2.Objects[0].Path != "a0" || !slices.Equal(p2.CommonPrefixes, []string{"a/"}) || !p2.IsTruncated {
		t.Fatalf("delim page 2 = %+v", p2)
	}
	p3, err := prov.ListDelimited(ctx, storage.DelimiterListRequest{Delimiter: "/", ContinuationToken: p2.ContinuationToken, MaxKeys: &two})
	if err != nil {
		t.Fatal(err)
	}
	if len(p3.Objects) != 0 || !slices.Equal(p3.CommonPrefixes, []string{"empty/"}) || p3.IsTruncated {
		t.Fatalf("delim page 3 = %+v", p3)
	}

	// Token tamper / cross-root / max_keys > 1000 / non-slash delimiter rejections.
	if _, err := prov.ListDelimited(ctx, storage.DelimiterListRequest{Delimiter: "-"}); err == nil {
		t.Fatal("expected non-slash delimiter rejection")
	}
	overMax := uint32(1001)
	if _, err := prov.List(ctx, storage.ListOptions{MaxKeys: &overMax}); err == nil {
		t.Fatal("expected max_keys=1001 rejection")
	}
	otherFx := t.TempDir()
	otherProv, _ := New(otherFx)
	defer func() { _ = otherProv.Close() }()
	if _, err := otherProv.List(ctx, storage.ListOptions{ContinuationToken: p1.ContinuationToken, MaxKeys: &two}); err == nil {
		t.Fatal("expected cross-root token rejection")
	}

	// Deep 200-segment hierarchy.
	deepFx := t.TempDir()
	deepProv, _ := New(deepFx)
	defer func() { _ = deepProv.Close() }()
	deepSegs := make([]string, 199)
	for i := range deepSegs {
		deepSegs[i] = "d"
	}
	deepKey := strings.Join(deepSegs, "/") + "/leaf"
	if _, err := deepProv.Put(ctx, deepKey, bytes.NewReader([]byte("deep")), storage.PutOptions{}); err != nil {
		t.Fatalf("deep Put failed: %v", err)
	}
	deepList, err := deepProv.List(ctx, storage.ListOptions{})
	if err != nil || len(deepList.Objects) != 1 || deepList.Objects[0].Path != deepKey {
		t.Fatalf("deep List = (%+v, %v)", deepList, err)
	}

	// Exact entry budget boundary and K+1 slot cap.
	budgetFx := t.TempDir()
	_ = os.WriteFile(filepath.Join(budgetFx, "a"), []byte("1"), 0o644)
	_ = os.WriteFile(filepath.Join(budgetFx, "b"), []byte("2"), 0o644)
	bRoot, stErr := rooted.Open(budgetFx)
	if stErr != nil {
		t.Fatal(stErr)
	}
	defer func() { _ = bRoot.Close() }()
	bRes, stats, err := listFlat(ctx, bRoot, storage.ListOptions{MaxKeys: &two}, listLimits{maxEntries: 2, maxDuration: 10 * time.Second})
	if err != nil || bRes.IsTruncated || len(bRes.Objects) != 2 || stats.examined != 2 || stats.peakSlots > 3 {
		t.Fatalf("exact boundary got (%+v, %+v, %v)", bRes, stats, err)
	}
	_ = os.WriteFile(filepath.Join(budgetFx, "c"), []byte("3"), 0o644)
	_, _, overErr := listFlat(ctx, bRoot, storage.ListOptions{MaxKeys: &two}, listLimits{maxEntries: 2, maxDuration: 10 * time.Second})
	se, ok := storage.AsStorageError(overErr)
	if !ok || se.Kind() != storage.KindInspection || se.ConfiguredLimit() != 2 || se.Consumed() != 3 {
		t.Fatalf("expected Inspection(entries, 2, 3), got (%v, %v)", se, overErr)
	}

	// Case-mismatched list prefixes never fabricate keys on APFS/NTFS/ext4.
	caseFx := t.TempDir()
	_ = os.MkdirAll(filepath.Join(caseFx, "Reports"), 0o755)
	_ = os.WriteFile(filepath.Join(caseFx, "Reports", "q1.txt"), []byte("q1"), 0o644)
	caseProv, _ := New(caseFx)
	defer func() { _ = caseProv.Close() }()
	lowerPfx := "reports/"
	misFlat, err := caseProv.List(ctx, storage.ListOptions{Prefix: &lowerPfx})
	if err != nil || len(misFlat.Objects) != 0 {
		t.Fatalf("case-mismatched flat list = (%+v, %v)", misFlat, err)
	}
	misDelim, err := caseProv.ListDelimited(ctx, storage.DelimiterListRequest{Prefix: &lowerPfx, Delimiter: "/"})
	if err != nil || len(misDelim.Objects) != 0 || len(misDelim.CommonPrefixes) != 0 {
		t.Fatalf("case-mismatched delim list = (%+v, %v)", misDelim, err)
	}
	exactPfx := "Reports/"
	exactFlat, err := caseProv.List(ctx, storage.ListOptions{Prefix: &exactPfx})
	if err != nil || len(exactFlat.Objects) != 1 || exactFlat.Objects[0].Path != "Reports/q1.txt" {
		t.Fatalf("exact-case flat list = (%+v, %v)", exactFlat, err)
	}

	// Deterministic 40-tree random oracle parity (matching conformance.rs seed 0x3020_2026_1107_cafe).
	rng := uint64(0x3020_2026_1107_cafe)
	nextU64 := func() uint64 {
		rng ^= rng << 13
		rng ^= rng >> 7
		rng ^= rng << 17
		return rng
	}
	below := func(bound int) int {
		return int(nextU64() % uint64(bound))
	}
	var populate func(dir, rel string, depth int, expected *[]string)
	populate = func(dir, rel string, depth int, expected *[]string) {
		names := []string{"a", "a-b", "a.txt", "a0", "b", "z", "é"}
		for i := len(names) - 1; i >= 1; i-- {
			j := below(i + 1)
			names[i], names[j] = names[j], names[i]
		}
		count := below(len(names) + 1)
		for _, name := range names[:count] {
			childPath := filepath.Join(dir, name)
			childKey := name
			if rel != "" {
				childKey = rel + "/" + name
			}
			if depth > 0 && below(10) < 4 {
				if err := os.Mkdir(childPath, 0o755); err != nil {
					t.Fatal(err)
				}
				populate(childPath, childKey, depth-1, expected)
			} else {
				if err := os.WriteFile(childPath, []byte("x"), 0o644); err != nil {
					t.Fatal(err)
				}
				*expected = append(*expected, childKey)
			}
		}
	}

	for range 40 {
		treeDir := t.TempDir()
		var expectedAll []string
		populate(treeDir, "", 3, &expectedAll)
		slices.Sort(expectedAll)

		tRoot, stErr := rooted.Open(treeDir)
		if stErr != nil {
			t.Fatal(stErr)
		}
		for _, pfx := range []string{"", "a", "a/", "a/b", "missing", "z/"} {
			var expected []string
			for _, k := range expectedAll {
				if strings.HasPrefix(k, pfx) {
					expected = append(expected, k)
				}
			}
			for _, pageK := range []uint32{1, 2, 3, 1000} {
				var actual []string
				var curTok *string
				var optPfx *string
				if pfx != "" {
					p := pfx
					optPfx = &p
				}
				for {
					kVal := pageK
					res, st, err := listFlat(ctx, tRoot, storage.ListOptions{
						Prefix:            optPfx,
						ContinuationToken: curTok,
						MaxKeys:           &kVal,
					}, defaultListLimits())
					if err != nil {
						_ = tRoot.Close()
						t.Fatalf("random tree listFlat failed: %v", err)
					}
					if st.peakSlots > int(pageK)+1 {
						_ = tRoot.Close()
						t.Fatalf("peakSlots=%d exceeded K+1=%d", st.peakSlots, pageK+1)
					}
					for _, o := range res.Objects {
						actual = append(actual, o.Path)
					}
					if !res.IsTruncated {
						break
					}
					curTok = res.ContinuationToken
				}
				if !slices.Equal(actual, expected) {
					_ = tRoot.Close()
					t.Fatalf("random tree mismatch prefix=%q k=%d: got %v, want %v", pfx, pageK, actual, expected)
				}
			}
		}
		_ = tRoot.Close()
	}
}
