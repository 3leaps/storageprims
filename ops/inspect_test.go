// SPDX-License-Identifier: MIT OR Apache-2.0

package ops

import (
	"bytes"
	"context"
	"io"
	"math"
	"slices"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/3leaps/storageprims/storage"
)

type rangeMalice int

const (
	maliceNone rangeMalice = iota
	maliceWrongOffset
	maliceOversizedWindow
	maliceIgnoredRange
	maliceOverlongBody
)

type guardedMemProvider struct {
	mu          sync.Mutex
	guarded     bool
	objects     map[string][]byte
	etags       map[string]string
	replaceOnOp bool
	malice      rangeMalice
	rangeCalls  int
}

func newGuardedMemProvider() *guardedMemProvider {
	return &guardedMemProvider{
		guarded: true,
		objects: map[string][]byte{},
		etags:   map[string]string{},
	}
}

func (p *guardedMemProvider) put(key string, data []byte, etag string) {
	p.mu.Lock()
	defer p.mu.Unlock()
	p.objects[key] = append([]byte(nil), data...)
	p.etags[key] = etag
}

func (p *guardedMemProvider) ProviderKind() storage.ProviderKind { return storage.ProviderS3 }
func (p *guardedMemProvider) Capabilities() []storage.Capability {
	if !p.guarded {
		return nil
	}
	return []storage.Capability{storage.CapGuardedRead}
}
func (p *guardedMemProvider) ReadResponses() storage.ReadResponseProvider      { return nil }
func (p *guardedMemProvider) AdmittedPuts() storage.AdmittedPutProvider        { return nil }
func (p *guardedMemProvider) DelimiterLists() storage.DelimiterListingProvider { return nil }
func (p *guardedMemProvider) GuardedReads() storage.GuardedReadProvider {
	if !p.guarded {
		return nil
	}
	return p
}

func (p *guardedMemProvider) List(context.Context, storage.ListOptions) (storage.ListResult, error) {
	panic("unexpected List")
}
func (p *guardedMemProvider) Head(context.Context, string) (storage.ObjectMetadata, error) {
	panic("unexpected unguarded Head")
}
func (p *guardedMemProvider) Get(context.Context, string) (io.ReadCloser, error) {
	panic("unexpected unguarded Get")
}
func (p *guardedMemProvider) GetRange(context.Context, storage.GetRangeRequest) (io.ReadCloser, error) {
	panic("unexpected unguarded GetRange")
}
func (p *guardedMemProvider) Put(context.Context, string, io.Reader, storage.PutOptions) (storage.PutResult, error) {
	panic("unexpected Put")
}
func (p *guardedMemProvider) Delete(context.Context, string) error {
	panic("unexpected Delete")
}
func (p *guardedMemProvider) Copy(context.Context, storage.CopyRequest) (storage.CopyResult, error) {
	panic("unexpected Copy")
}
func (p *guardedMemProvider) Probe(context.Context) (storage.ProbeResult, error) {
	panic("unexpected Probe")
}

func (p *guardedMemProvider) GuardedReadTargetIdentity() string { return "mem|bucket" }
func (p *guardedMemProvider) BindGuardedRead(key string, sel storage.SourceSelector) (storage.GuardedReadSelection, error) {
	return storage.BindGuardedReadSelection(p.GuardedReadTargetIdentity(), key, sel)
}

func (p *guardedMemProvider) ObserveSource(_ context.Context, key string) (storage.SourceObservation, error) {
	p.mu.Lock()
	data, ok := p.objects[key]
	etag := p.etags[key]
	if p.replaceOnOp {
		p.etags[key] = `"replaced-etag"`
	}
	p.mu.Unlock()
	if !ok {
		return storage.SourceObservation{}, storage.NewNotFoundError(storage.ProviderS3, storage.OpObserveSource, key)
	}
	sz := uint64(len(data))
	return storage.SourceObservation{
		Receipt: storage.SourceReceipt{
			Path:      key,
			Validator: &etag,
			TotalSize: &sz,
		},
	}, nil
}

func (p *guardedMemProvider) GuardedHead(_ context.Context, sel storage.GuardedReadSelection) (storage.SourceReceipt, error) {
	p.mu.Lock()
	defer p.mu.Unlock()
	key := sel.Key()
	data, ok := p.objects[key]
	if !ok {
		return storage.SourceReceipt{}, storage.NewNotFoundError(storage.ProviderS3, storage.OpGuardedHead, key)
	}
	etag := p.etags[key]
	if sel.Selector().Token() != etag {
		return storage.SourceReceipt{}, storage.NewConflictError(storage.ProviderS3, storage.OpGuardedHead, &key, storage.ConflictTokenMismatch, "mismatch")
	}
	sz := uint64(len(data))
	return storage.SourceReceipt{
		Path:      key,
		Validator: &etag,
		TotalSize: &sz,
	}, nil
}

func (p *guardedMemProvider) GuardedGet(context.Context, storage.GuardedReadSelection) (*storage.GuardedReadResponse, error) {
	panic("unexpected GuardedGet")
}

func (p *guardedMemProvider) GuardedGetRange(_ context.Context, req storage.GuardedRangeRequest) (*storage.GuardedReadResponse, error) {
	p.mu.Lock()
	defer p.mu.Unlock()
	p.rangeCalls++
	key := req.Selection.Key()
	data, ok := p.objects[key]
	if !ok {
		return nil, storage.NewNotFoundError(storage.ProviderS3, storage.OpGuardedGetRange, key)
	}
	etag := p.etags[key]
	if req.Selection.Selector().Token() != etag {
		return nil, storage.NewConflictError(storage.ProviderS3, storage.OpGuardedGetRange, &key, storage.ConflictTokenMismatch, "mismatch")
	}
	total := uint64(len(data))
	if req.Offset >= total {
		op := storage.OpGuardedGetRange
		return nil, storage.NewInvalidArgumentError(&op, "offset", "out of range")
	}
	reqEnd := req.Offset + req.Length - 1
	retEnd := min(reqEnd, total-1)
	slice := append([]byte(nil), data[req.Offset:retEnd+1]...)

	reqWin := storage.ByteWindow{Start: req.Offset, End: reqEnd}
	retWin := storage.ByteWindow{Start: req.Offset, End: retEnd}

	switch p.malice {
	case maliceWrongOffset:
		retWin = storage.ByteWindow{Start: req.Offset + 1, End: retEnd + 1}
	case maliceOversizedWindow:
		retWin = storage.ByteWindow{Start: req.Offset, End: reqEnd + 1}
	case maliceIgnoredRange:
		retWin = storage.ByteWindow{Start: 0, End: total - 1}
		slice = append([]byte(nil), data...)
	case maliceOverlongBody:
		slice = append(slice, '!')
	}

	return &storage.GuardedReadResponse{
		Receipt: storage.SourceReceipt{
			Path:            key,
			Validator:       &etag,
			TotalSize:       &total,
			RequestedWindow: &reqWin,
			ReturnedWindow:  &retWin,
		},
		Reader: io.NopCloser(bytes.NewReader(slice)),
	}, nil
}

func TestPreviewBytesGuardsBudgetsAndMaliciousRangeResponses(t *testing.T) {
	ctx := context.Background()
	prov := newGuardedMemProvider()
	prov.put("doc.txt", []byte("abcdefghij"), `"etag-v1"`)

	// Selected prefix without full download claim
	prev, err := PreviewBytes(ctx, prov, "doc.txt", 4, DefaultInspectionBudget())
	if err != nil {
		t.Fatal(err)
	}
	if string(prev.Bytes) != "abcd" || prev.ConsumedPayloadBytes != 4 || prev.HelperRequests != 3 {
		t.Fatalf("unexpected preview: %+v", prev)
	}
	if prev.Receipt.ReturnedWindow == nil || prev.Receipt.ReturnedWindow.Start != 0 || prev.Receipt.ReturnedWindow.End != 3 {
		t.Fatalf("unexpected returned window: %+v", prev.Receipt)
	}

	// Empty object confirmed by GuardedHead without range call
	prov.put("empty.txt", nil, `"etag-empty"`)
	callsBefore := prov.rangeCalls
	emptyPrev, err := PreviewBytes(ctx, prov, "empty.txt", 4, DefaultInspectionBudget())
	if err != nil || len(emptyPrev.Bytes) != 0 || emptyPrev.ConsumedPayloadBytes != 0 || prov.rangeCalls != callsBefore {
		t.Fatalf("empty preview mismatch: %+v err=%v", emptyPrev, err)
	}

	// Replacement after observation fails before returning bytes
	provReplace := newGuardedMemProvider()
	provReplace.put("doc.txt", []byte("abcdefghij"), `"etag-v1"`)
	provReplace.replaceOnOp = true
	if _, err := PreviewBytes(ctx, provReplace, "doc.txt", 4, DefaultInspectionBudget()); err == nil {
		t.Fatal("expected replacement conflict")
	} else if ck, ok := storage.IsConflict(err); !ok || ck != storage.ConflictTokenMismatch {
		t.Fatalf("expected ConflictTokenMismatch, got %v", err)
	}

	// Unguarded provider rejected before I/O
	provNoGuard := newGuardedMemProvider()
	provNoGuard.guarded = false
	if _, err := PreviewBytes(ctx, provNoGuard, "doc.txt", 4, DefaultInspectionBudget()); err == nil {
		t.Fatal("expected UnsupportedCapability")
	} else if se, ok := storage.AsStorageError(err); !ok || se.Kind() != storage.KindUnsupportedCapability {
		t.Fatalf("expected KindUnsupportedCapability, got %v", err)
	}

	// Over-budget preview length rejected before I/O
	b := DefaultInspectionBudget()
	b.OutputBytes = 3
	if _, err := PreviewBytes(ctx, provNoGuard, "doc.txt", 4, b); err == nil {
		t.Fatal("expected OutputBytes limit before capability check")
	} else if se, ok := storage.AsStorageError(err); !ok || se.Kind() != storage.KindInspection {
		t.Fatalf("expected KindInspection, got %v", err)
	}

	// WallTime overflow rejected before I/O
	bOverflow := DefaultInspectionBudget()
	bOverflow.WallTime = time.Duration(math.MaxInt64)
	if _, err := PreviewBytes(ctx, provNoGuard, "doc.txt", 1, bOverflow); err == nil {
		t.Fatal("expected InvalidArgument on wall_time overflow")
	}

	// Malicious range receipts & overlong bodies rejected
	for _, m := range []rangeMalice{maliceWrongOffset, maliceOversizedWindow, maliceIgnoredRange, maliceOverlongBody} {
		mp := newGuardedMemProvider()
		mp.put("doc.txt", []byte("abcdefghij"), `"etag-v1"`)
		mp.malice = m
		if _, err := PreviewBytes(ctx, mp, "doc.txt", 4, DefaultInspectionBudget()); err == nil {
			t.Fatalf("malice=%v: expected error", m)
		} else if se, ok := storage.AsStorageError(err); !ok || se.Kind() != storage.KindIO {
			t.Fatalf("malice=%v: expected KindIO, got %v", m, err)
		}
	}
}

func TestHeadTailMidAndCountLinesSemantics(t *testing.T) {
	ctx := context.Background()
	prov := newGuardedMemProvider()
	prov.put("lines.txt", []byte("alpha\nbeta\r\ngamma\rdelta"), `"etag-lines"`)

	head, err := HeadLines(ctx, prov, "lines.txt", 2)
	if err != nil {
		t.Fatal(err)
	}
	if !slices.Equal(head.Lines, []string{"alpha", "beta"}) || head.LineEnding != LineEndingMixed || head.Strategy != ReadStrategyForwardStream {
		t.Fatalf("head mismatch: %+v", head)
	}

	tail, err := TailLines(ctx, prov, "lines.txt", 2)
	if err != nil {
		t.Fatal(err)
	}
	if !slices.Equal(tail.Lines, []string{"gamma", "delta"}) || tail.LineEnding != LineEndingCR || tail.Strategy != ReadStrategyRangeBackward {
		t.Fatalf("tail mismatch: %+v", tail)
	}

	mid, err := MidLines(ctx, prov, "lines.txt", 2)
	if err != nil {
		t.Fatal(err)
	}
	if len(mid.Lines) != 2 || mid.Strategy != ReadStrategyRangeMidpoint {
		t.Fatalf("mid mismatch: %+v", mid)
	}

	cnt, err := CountLines(ctx, prov, "lines.txt")
	if err != nil || cnt != 4 {
		t.Fatalf("count mismatch: got %d err=%v", cnt, err)
	}

	// Empty object
	prov.put("empty.txt", nil, `"e0"`)
	if c0, err := CountLines(ctx, prov, "empty.txt"); err != nil || c0 != 0 {
		t.Fatalf("empty count: %d %v", c0, err)
	}

	// Single unterminated line
	prov.put("single.txt", []byte("only-one-line"), `"e1"`)
	if c1, err := CountLines(ctx, prov, "single.txt"); err != nil || c1 != 1 {
		t.Fatalf("single count: %d %v", c1, err)
	}
	if h1, err := HeadLines(ctx, prov, "single.txt", 5); err != nil || !slices.Equal(h1.Lines, []string{"only-one-line"}) || h1.LineEnding != LineEndingUnknown {
		t.Fatalf("single head: %+v %v", h1, err)
	}

	// Terminal CR at proven EOF
	prov.put("termcr.txt", []byte("one\rtwo\r"), `"ecr"`)
	if hcr, err := HeadLines(ctx, prov, "termcr.txt", 5); err != nil || !slices.Equal(hcr.Lines, []string{"one", "two"}) || hcr.LineEnding != LineEndingCR {
		t.Fatalf("terminal CR head: %+v %v", hcr, err)
	}
	if tcr, err := TailLines(ctx, prov, "termcr.txt", 2); err != nil || !slices.Equal(tcr.Lines, []string{"one", "two"}) {
		t.Fatalf("terminal CR tail: %+v %v", tcr, err)
	}

	// Binary content (NUL and UTF-16 BOM) rejected as EncodingRejected
	prov.put("bin.dat", []byte("hello\x00world\n"), `"ebin"`)
	if _, err := HeadLines(ctx, prov, "bin.dat", 1); err == nil {
		t.Fatal("expected binary rejection")
	} else if se, ok := storage.AsStorageError(err); !ok || se.Kind() != storage.KindInspection || se.InspectionKind() != storage.InspectionEncodingRejected {
		t.Fatalf("expected EncodingRejected, got %v", err)
	}

	// Compressed suffix rejected unless ForceStream
	prov.put("archive.gz", []byte("line1\nline2\n"), `"egz"`)
	if _, err := TailLines(ctx, prov, "archive.gz", 1); err == nil {
		t.Fatal("expected compressed rejection")
	} else if se, ok := storage.AsStorageError(err); !ok || se.InspectionKind() != storage.InspectionEncodingRejected {
		t.Fatalf("expected EncodingRejected, got %v", err)
	}
	if forced, err := TailLinesWithOptions(ctx, prov, "archive.gz", 1, LineOptions{ChunkSize: 1024, ProbeSize: 1024, ForceStream: true}); err != nil || !slices.Equal(forced.Lines, []string{"line2"}) || forced.Strategy != ReadStrategyForwardStream {
		t.Fatalf("ForceStream tail failed: %+v %v", forced, err)
	}

	// UTF-8 multi-byte character split at probe boundary AND suffix start carry
	// "🦀" is 4 bytes (F0 9F A6 80). Put it across byte index 4 so ProbeSize=5 splits it cleanly!
	utf8Text := "abcd🦀\nefgh🦀\nijkl🦀\n"
	prov.put("utf8.txt", []byte(utf8Text), `"eutf8"`)
	hUtf8, err := HeadLinesWithOptions(ctx, prov, "utf8.txt", 2, LineOptions{ChunkSize: 64, ProbeSize: 5})
	if err != nil || !slices.Equal(hUtf8.Lines, []string{"abcd🦀", "efgh🦀"}) {
		t.Fatalf("split UTF-8 probe failed: %+v %v", hUtf8, err)
	}

	// Giant unterminated line exceeds PendingLineBytes (1 MiB) -> LimitExceeded(LimitPendingLineBytes)
	giant := bytes.Repeat([]byte("a"), int(1024*1024+64))
	prov.put("giant.txt", giant, `"egiant"`)
	if _, err := HeadLines(ctx, prov, "giant.txt", 2); err == nil {
		t.Fatal("expected PendingLineBytes limit exceeded")
	} else if se, ok := storage.AsStorageError(err); !ok || se.Kind() != storage.KindInspection {
		t.Fatalf("expected KindInspection, got %v", err)
	} else if dim, ok := se.LimitDimension(); !ok || dim != storage.LimitPendingLineBytes {
		t.Fatalf("expected LimitPendingLineBytes, got %v", dim)
	}

	// CountLines preflight reports LimitPendingLineBytes (consumed == 0) before body read on >1MiB object
	callsBeforeGiant := prov.rangeCalls
	if _, err := CountLines(ctx, prov, "giant.txt"); err == nil {
		t.Fatal("expected CountLines preflight limit")
	} else if se, ok := storage.AsStorageError(err); !ok || se.Consumed() != 0 {
		t.Fatalf("expected Consumed()==0 on preflight, got %v", se)
	}
	if prov.rangeCalls != callsBeforeGiant {
		t.Fatalf("expected zero range calls on CountLines preflight rejection")
	}

	// CRLF split across probe edge (ProbeSize lands right on '\r' of "\r\n")
	prov.put("crlf.txt", []byte("1234\r\n5678\r\n"), `"ecrlf"`)
	hcrlf, err := HeadLinesWithOptions(ctx, prov, "crlf.txt", 2, LineOptions{ChunkSize: 64, ProbeSize: 5})
	if err != nil || !slices.Equal(hcrlf.Lines, []string{"1234", "5678"}) || hcrlf.LineEnding != LineEndingCRLF {
		t.Fatalf("CRLF split across probe edge failed: %+v %v", hcrlf, err)
	}
	if strings.Contains(hcrlf.Lines[0], "\r") {
		t.Fatalf("unexpected trailing CR in line: %q", hcrlf.Lines[0])
	}
}

type scriptedGuardedProvider struct {
	*guardedMemProvider
	stallGuardedHead bool
	readerFactory    func(cctx context.Context, data []byte) io.ReadCloser
}

func (s *scriptedGuardedProvider) GuardedReads() storage.GuardedReadProvider { return s }

func (s *scriptedGuardedProvider) GuardedHead(cctx context.Context, sel storage.GuardedReadSelection) (storage.SourceReceipt, error) {
	rcpt, err := s.guardedMemProvider.GuardedHead(cctx, sel)
	if err != nil {
		return rcpt, err
	}
	if s.stallGuardedHead {
		<-cctx.Done()
	}
	return rcpt, nil
}

func (s *scriptedGuardedProvider) GuardedGetRange(cctx context.Context, req storage.GuardedRangeRequest) (*storage.GuardedReadResponse, error) {
	resp, err := s.guardedMemProvider.GuardedGetRange(cctx, req)
	if err != nil || s.readerFactory == nil {
		return resp, err
	}
	raw, _ := io.ReadAll(resp.Reader)
	_ = resp.Reader.Close()
	resp.Reader = s.readerFactory(cctx, raw)
	return resp, nil
}

type stepReader struct {
	steps []func([]byte) (int, error)
	idx   int
}

func (r *stepReader) Read(p []byte) (int, error) {
	if r.idx >= len(r.steps) {
		return 0, io.EOF
	}
	fn := r.steps[r.idx]
	r.idx++
	return fn(p)
}

func TestInspectionWallDeadlineOnLateEmptyHeadAndLateEOFAndZeroProgressReads(t *testing.T) {
	ctx := context.Background()

	assertDeadlineExceeded := func(t *testing.T, label string, err error) {
		t.Helper()
		if err == nil {
			t.Fatalf("%s: expected LimitDeadline error, got nil", label)
		}
		se, ok := storage.AsStorageError(err)
		if !ok || se.Kind() != storage.KindInspection || se.InspectionKind() != storage.InspectionLimitExceeded {
			t.Fatalf("%s: expected InspectionLimitExceeded, got %v", label, err)
		}
		if dim, hasDim := se.LimitDimension(); !hasDim || dim != storage.LimitDeadline {
			t.Fatalf("%s: expected LimitDeadline, got %v (%v)", label, dim, hasDim)
		}
	}

	// 1. Late empty GuardedHead (waits for cctx.Done() then returns valid 0-byte receipt) must fail with LimitDeadline.
	{
		base := newGuardedMemProvider()
		base.put("empty.txt", []byte{}, `"e0"`)
		sp := &scriptedGuardedProvider{guardedMemProvider: base, stallGuardedHead: true}

		shortBudget := DefaultInspectionBudget()
		shortBudget.WallTime = 40 * time.Millisecond

		_, err1 := PreviewBytes(ctx, sp, "empty.txt", 1, shortBudget)
		assertDeadlineExceeded(t, "PreviewBytes late empty GuardedHead", err1)

		sel, err := sp.BindGuardedRead("empty.txt", storage.ValidatorMatchSelector(`"e0"`))
		if err != nil {
			t.Fatal(err)
		}
		_, err2 := PreviewBytesSelected(ctx, sp, storage.ProviderS3, sel, 1, shortBudget)
		assertDeadlineExceeded(t, "PreviewBytesSelected late empty GuardedHead", err2)

		ldg, err := newInspectionLedger(storage.ProviderS3, storage.OpHeadLines, shortBudget)
		if err != nil {
			t.Fatal(err)
		}
		_, err3 := selectedSize(ctx, sp, sel, ldg)
		assertDeadlineExceeded(t, "selectedSize late empty GuardedHead", err3)
	}

	// 2. Late final EOF probe (delivers payload before deadline, then waits for cctx.Done() before returning io.EOF) must fail with LimitDeadline.
	{
		base := newGuardedMemProvider()
		base.put("one.txt", []byte("x"), `"e1"`)
		sp := &scriptedGuardedProvider{
			guardedMemProvider: base,
			readerFactory: func(cctx context.Context, data []byte) io.ReadCloser {
				return io.NopCloser(&stepReader{
					steps: []func([]byte) (int, error){
						func(p []byte) (int, error) {
							return copy(p, data), nil
						},
						func([]byte) (int, error) {
							<-cctx.Done()
							return 0, io.EOF
						},
					},
				})
			},
		}
		shortBudget := DefaultInspectionBudget()
		shortBudget.WallTime = 40 * time.Millisecond

		_, errEOF := PreviewBytes(ctx, sp, "one.txt", 1, shortBudget)
		assertDeadlineExceeded(t, "PreviewBytes late EOF probe", errEOF)
	}

	// 3. Temporary (0, nil) zero-progress Read returns must be tolerated when valid bytes follow.
	{
		base := newGuardedMemProvider()
		base.put("one.txt", []byte("z"), `"ez"`)
		sp := &scriptedGuardedProvider{
			guardedMemProvider: base,
			readerFactory: func(_ context.Context, data []byte) io.ReadCloser {
				return io.NopCloser(&stepReader{
					steps: []func([]byte) (int, error){
						func([]byte) (int, error) { return 0, nil },
						func([]byte) (int, error) { return 0, nil },
						func(p []byte) (int, error) { return copy(p, data), nil },
						func([]byte) (int, error) { return 0, nil },
						func([]byte) (int, error) { return 0, io.EOF },
					},
				})
			},
		}
		prev, err := PreviewBytes(ctx, sp, "one.txt", 1, DefaultInspectionBudget())
		if err != nil {
			t.Fatalf("PreviewBytes after temporary (0, nil) reads failed: %v", err)
		}
		if string(prev.Bytes) != "z" || prev.ConsumedPayloadBytes != 1 {
			t.Fatalf("unexpected preview after (0, nil) reads: %+v", prev)
		}
	}

	// 4. Infinite (0, nil) reader terminates cleanly at WallTime with LimitDeadline.
	{
		base := newGuardedMemProvider()
		base.put("stall.txt", []byte("z"), `"estall"`)
		sp := &scriptedGuardedProvider{
			guardedMemProvider: base,
			readerFactory: func(cctx context.Context, _ []byte) io.ReadCloser {
				return io.NopCloser(&infiniteZeroProgressReader{ctx: cctx})
			},
		}
		shortBudget := DefaultInspectionBudget()
		shortBudget.WallTime = 40 * time.Millisecond
		_, errStall := PreviewBytes(ctx, sp, "stall.txt", 1, shortBudget)
		assertDeadlineExceeded(t, "PreviewBytes infinite (0, nil) reader", errStall)
	}
}

type infiniteZeroProgressReader struct {
	ctx context.Context
}

func (r *infiniteZeroProgressReader) Read([]byte) (int, error) {
	select {
	case <-r.ctx.Done():
		return 0, nil
	case <-time.After(5 * time.Millisecond):
		return 0, nil
	}
}
