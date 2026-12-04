// SPDX-License-Identifier: MIT OR Apache-2.0

package ops

import (
	"context"
	"errors"
	"fmt"
	"io"
	"math"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"github.com/3leaps/storageprims/storage"
)

type writeModeBehavior int

const (
	writeExact writeModeBehavior = iota
	writeEarly
	writeLost
	writeCommittedError
	writeConflict
	writePending
	writeCancelThenAck
	writeLateAck
	writePartialError
	writeIgnoreBodyError
)

type fakeCounts struct {
	open      atomic.Int64
	admit     atomic.Int64
	execute   atomic.Int64
	polls     atomic.Int64
	dropped   atomic.Int64
	maxWindow atomic.Int64
}

type fakeBody struct {
	data           []byte
	pos            int
	faultAt        *int
	blockDuration  time.Duration
	pendingForever bool
	readStartedCh  chan struct{}
	cancelWait     <-chan struct{}
	counts         *fakeCounts
	closed         atomic.Bool
}

func (b *fakeBody) Read(p []byte) (int, error) {
	b.counts.polls.Add(1)
	for {
		cur := b.counts.maxWindow.Load()
		if int64(len(p)) <= cur || b.counts.maxWindow.CompareAndSwap(cur, int64(len(p))) {
			break
		}
	}
	if b.readStartedCh != nil {
		select {
		case <-b.readStartedCh:
		default:
			close(b.readStartedCh)
		}
	}
	if b.pendingForever {
		if b.cancelWait != nil {
			<-b.cancelWait
		}
		return 0, errors.New("fake source aborted on cancel")
	}
	if b.blockDuration > 0 {
		time.Sleep(b.blockDuration)
	}
	if b.faultAt != nil && b.pos >= *b.faultAt {
		return 0, errors.New("private-source-root:/secret/fault")
	}
	if b.pos >= len(b.data) {
		return 0, io.EOF
	}
	avail := len(b.data) - b.pos
	n := len(p)
	if avail < n {
		n = avail
	}
	if b.faultAt != nil && b.pos+n > *b.faultAt && *b.faultAt > b.pos {
		n = *b.faultAt - b.pos
	}
	copy(p[:n], b.data[b.pos:b.pos+n])
	b.pos += n
	return n, nil
}

func (b *fakeBody) Close() error {
	if b.closed.CompareAndSwap(false, true) {
		b.counts.dropped.Add(1)
	}
	return nil
}

type fakeProvider struct {
	mu                sync.Mutex
	targetID          string
	readHook          bool
	writeHook         bool
	readSupport       storage.ReadSupport
	putSupport        storage.PutSupport
	payload           []byte
	declaredTotal     *uint64
	receiptVersion    *string
	receiptValidator  *string
	contentType       storage.Evidence[*string]
	userMetadata      storage.Evidence[map[string]string]
	openError         *storage.ExtensionError
	admitError        *storage.ExtensionError
	openDelay         time.Duration
	admitDelay        time.Duration
	cancelOnOpen      *storage.Cancellation
	cancelOnAdmit     *storage.Cancellation
	faultAt           *int
	sourceBlock       time.Duration
	pendingSourceRead bool
	readStartedCh     chan struct{}
	writeBehavior     writeModeBehavior
	writeStartedCh    chan struct{}
	admittedOptions   *storage.PutOptions
	admittedKey       string
	counts            fakeCounts
}

func newFakeSource(payload []byte) *fakeProvider {
	sz := uint64(len(payload))
	ct := "text/plain"
	val := `"src-etag-1"`
	ver := "v1"
	return &fakeProvider{
		targetID:         "fake|source",
		readHook:         true,
		writeHook:        true,
		readSupport:      storage.NewReadSupport(true, true, true),
		putSupport:       storage.NewPutSupport(storage.WriteModeSinglePart, true, true, true, true, true, 1024*1024),
		payload:          append([]byte(nil), payload...),
		declaredTotal:    &sz,
		receiptVersion:   &ver,
		receiptValidator: &val,
		contentType:      storage.Available(&ct),
		userMetadata:     storage.Available(map[string]string{"k": "v"}),
	}
}

func newFakeDest() *fakeProvider {
	return &fakeProvider{
		targetID:      "fake|dest",
		readHook:      true,
		writeHook:     true,
		readSupport:   storage.NewReadSupport(true, true, true),
		putSupport:    storage.NewPutSupport(storage.WriteModeSinglePart, true, true, true, true, true, 1024*1024),
		writeBehavior: writeExact,
	}
}

func (f *fakeProvider) ProviderKind() storage.ProviderKind { return storage.ProviderLocal }
func (f *fakeProvider) Capabilities() []storage.Capability {
	return []storage.Capability{storage.CapConditionalPut, storage.CapGuardedRead}
}

func (f *fakeProvider) ReadResponses() storage.ReadResponseProvider {
	if !f.readHook {
		return nil
	}
	return f
}

func (f *fakeProvider) AdmittedPuts() storage.AdmittedPutProvider {
	if !f.writeHook {
		return nil
	}
	return f
}

func (f *fakeProvider) GuardedReads() storage.GuardedReadProvider        { return f }
func (f *fakeProvider) DelimiterLists() storage.DelimiterListingProvider { return nil }

// Legacy methods panic to prove RelayCopy never downgrades to unguarded/unadmitted calls.
func (f *fakeProvider) List(context.Context, storage.ListOptions) (storage.ListResult, error) {
	panic("unexpected List call")
}
func (f *fakeProvider) Head(context.Context, string) (storage.ObjectMetadata, error) {
	panic("unexpected Head call")
}
func (f *fakeProvider) Get(context.Context, string) (io.ReadCloser, error) {
	panic("unexpected Get call")
}
func (f *fakeProvider) GetRange(context.Context, storage.GetRangeRequest) (io.ReadCloser, error) {
	panic("unexpected GetRange call")
}
func (f *fakeProvider) Put(context.Context, string, io.Reader, storage.PutOptions) (storage.PutResult, error) {
	panic("unexpected Put call")
}
func (f *fakeProvider) Delete(context.Context, string) error {
	panic("unexpected Delete call")
}
func (f *fakeProvider) Copy(context.Context, storage.CopyRequest) (storage.CopyResult, error) {
	panic("unexpected Copy call")
}
func (f *fakeProvider) Probe(context.Context) (storage.ProbeResult, error) {
	panic("unexpected Probe call")
}

func (f *fakeProvider) GuardedReadTargetIdentity() string { return f.targetID }
func (f *fakeProvider) BindGuardedRead(key string, selector storage.SourceSelector) (storage.GuardedReadSelection, error) {
	return storage.BindGuardedReadSelection(f.targetID, key, selector)
}
func (f *fakeProvider) ObserveSource(context.Context, string) (storage.SourceObservation, error) {
	panic("unexpected ObserveSource call")
}
func (f *fakeProvider) GuardedHead(context.Context, storage.GuardedReadSelection) (storage.SourceReceipt, error) {
	panic("unexpected GuardedHead call")
}
func (f *fakeProvider) GuardedGet(context.Context, storage.GuardedReadSelection) (*storage.GuardedReadResponse, error) {
	panic("unexpected GuardedGet call")
}
func (f *fakeProvider) GuardedGetRange(context.Context, storage.GuardedRangeRequest) (*storage.GuardedReadResponse, error) {
	panic("unexpected GuardedGetRange call")
}

func (f *fakeProvider) ReadSupport() storage.ReadSupport { return f.readSupport }

func (f *fakeProvider) ReadResponse(req storage.ReadRequest, control storage.OperationControl) (*storage.ReadResponse, *storage.ExtensionError) {
	f.counts.open.Add(1)
	if f.openDelay > 0 {
		time.Sleep(f.openDelay)
	}
	if f.cancelOnOpen != nil {
		f.cancelOnOpen.Cancel()
	}
	if f.openError != nil {
		return nil, f.openError
	}

	var key string
	enforcement := storage.ReadEnforcementUnguarded
	switch req.Kind() {
	case storage.ReadRequestCurrent:
		k, _ := req.CurrentKey()
		key = k
	case storage.ReadRequestGuarded:
		sel, _ := req.Guarded()
		if err := sel.ValidateFor(f.targetID, "src.bin", storage.OpGuardedGet); err != nil {
			var se *storage.StorageError
			errors.As(err, &se)
			return nil, storage.NewExtensionError(storage.ExtErrInvalidRequest, se)
		}
		key = sel.Key()
		if sel.Selector().Kind() == storage.SelectorNativeVersion {
			enforcement = storage.ReadEnforcementNativeVersion
		} else {
			enforcement = storage.ReadEnforcementValidatorMatch
		}
	default:
		return nil, storage.NewExtensionError(storage.ExtErrUnsupportedReadSelection, nil)
	}

	body := &fakeBody{
		data:           append([]byte(nil), f.payload...),
		faultAt:        f.faultAt,
		blockDuration:  f.sourceBlock,
		pendingForever: f.pendingSourceRead,
		readStartedCh:  f.readStartedCh,
		cancelWait:     control.Cancellation().Done(),
		counts:         &f.counts,
	}
	receipt := storage.SourceReceipt{
		Path:          key,
		NativeVersion: f.receiptVersion,
		Validator:     f.receiptValidator,
		TotalSize:     f.declaredTotal,
	}
	meta := storage.NewReadMetadata(f.contentType, f.userMetadata)
	return storage.NewReadResponse(body, receipt, enforcement, meta), nil
}

func (f *fakeProvider) PutSupport() storage.PutSupport { return f.putSupport }

func (f *fakeProvider) AdmitPut(key string, options storage.PutOptions, mode storage.WriteMode) (storage.PreparedPut, *storage.ExtensionError) {
	f.counts.admit.Add(1)
	if f.admitDelay > 0 {
		time.Sleep(f.admitDelay)
	}
	if f.cancelOnAdmit != nil {
		f.cancelOnAdmit.Cancel()
	}
	if f.admitError != nil {
		return nil, f.admitError
	}
	f.mu.Lock()
	optsCopy := options
	f.admittedOptions = &optsCopy
	f.admittedKey = key
	f.mu.Unlock()
	return &fakePreparedPut{
		provider: f,
		key:      key,
		options:  options,
	}, nil
}

type fakePreparedPut struct {
	provider *fakeProvider
	key      string
	options  storage.PutOptions
}

func (p *fakePreparedPut) Execute(body io.Reader, control storage.OperationControl) (storage.PutResult, *storage.PutFailure) {
	p.provider.counts.execute.Add(1)
	if p.provider.writeStartedCh != nil {
		select {
		case <-p.provider.writeStartedCh:
		default:
			close(p.provider.writeStartedCh)
		}
	}

	declared := uint64(0)
	if p.options.ContentLength != nil {
		declared = *p.options.ContentLength
	}
	etag := `"dst-etag-1"`

	switch p.provider.writeBehavior {
	case writeEarly:
		return storage.PutResult{Path: p.key, ETag: &etag, Size: &declared}, nil

	case writePending:
		timer := time.NewTimer(time.Until(control.Deadline()))
		defer timer.Stop()
		select {
		case <-control.Cancellation().Done():
			return storage.PutResult{}, storage.NewPutFailure(
				storage.CommitUnknown,
				storage.NewExtensionError(storage.ExtErrCancelled, nil),
			)
		case <-timer.C:
			return storage.PutResult{}, storage.NewPutFailure(
				storage.CommitUnknown,
				storage.NewExtensionError(storage.ExtErrDeadline, nil),
			)
		}

	case writePartialError:
		var one [1]byte
		_, _ = body.Read(one[:])
		t := p.key
		se := storage.NewAccessDeniedError(storage.ProviderLocal, storage.OpPut, &t, "denied")
		return storage.PutResult{}, storage.NewPutFailure(
			storage.CommitNotCommitted,
			storage.NewExtensionError(storage.ExtErrProvider, se),
		)

	case writeIgnoreBodyError:
		buf := make([]byte, 64)
		for {
			_, err := body.Read(buf)
			if err != nil {
				break
			}
		}
		return storage.PutResult{Path: p.key, ETag: &etag, Size: &declared}, nil

	case writeLost:
		op := storage.OpPut
		leaf := errors.New("sanitized transport reset")
		se := storage.NewIOError(&op, leaf)
		return storage.PutResult{}, storage.NewPutFailure(
			storage.CommitUnknown,
			storage.NewExtensionError(storage.ExtErrProvider, se),
		)

	case writeCommittedError:
		// Read exact declared bytes first, then fail after commit.
		rem := int(declared)
		buf := make([]byte, 16)
		for rem > 0 {
			step := min(rem, len(buf))
			n, err := body.Read(buf[:step])
			rem -= n
			if err != nil && (!errors.Is(err, io.EOF) || rem > 0) {
				op := storage.OpPut
				se := storage.NewIOError(&op, errors.New("body read failed"))
				return storage.PutResult{}, storage.NewPutFailure(
					storage.CommitUnknown,
					storage.NewExtensionError(storage.ExtErrProvider, se),
				)
			}
		}
		op := storage.OpPut
		se := storage.NewIOError(&op, errors.New("post-commit fsync failed"))
		return storage.PutResult{}, storage.NewPutFailure(
			storage.CommitCommitted,
			storage.NewExtensionError(storage.ExtErrProvider, se),
		)

	case writeConflict:
		t := p.key
		se := storage.NewConflictError(storage.ProviderLocal, storage.OpPut, &t, storage.ConflictAlreadyExists, "exists")
		return storage.PutResult{}, storage.NewPutFailure(
			storage.CommitNotCommitted,
			storage.NewExtensionError(storage.ExtErrProvider, se),
		)

	default:
		// Exact-N writer: deliberately does NOT poll again once declared bytes are read!
		rem := int(declared)
		buf := make([]byte, 16)
		for rem > 0 {
			step := min(rem, len(buf))
			n, err := body.Read(buf[:step])
			rem -= n
			if err != nil && (!errors.Is(err, io.EOF) || rem > 0) {
				op := storage.OpPut
				se := storage.NewIOError(&op, errors.New("writer observed body read error"))
				return storage.PutResult{}, storage.NewPutFailure(
					storage.CommitUnknown,
					storage.NewExtensionError(storage.ExtErrProvider, se),
				)
			}
		}
		if p.provider.writeBehavior == writeCancelThenAck {
			control.Cancellation().Cancel()
		}
		if p.provider.writeBehavior == writeLateAck {
			time.Sleep(80 * time.Millisecond)
		}
		return storage.PutResult{Path: p.key, ETag: &etag, Size: &declared}, nil
	}
}

func mustBudget(t *testing.T, maxPayload uint64, buf int, timeout time.Duration) TransferBudget {
	t.Helper()
	b, err := NewTransferBudget(maxPayload, buf, timeout)
	if err != nil {
		t.Fatalf("NewTransferBudget failed: %v", err)
	}
	return b
}

func TestTransferBudgetBoundaries(t *testing.T) {
	if _, err := NewTransferBudget(0, 1, time.Nanosecond); err != nil {
		t.Fatalf("expected (0, 1, 1ns) valid: %v", err)
	}
	if _, err := NewTransferBudget(math.MaxUint64-1, MaxRelayBufferBytes, time.Second); err != nil {
		t.Fatalf("expected max valid budget: %v", err)
	}

	invalid := []struct {
		maxPayload uint64
		buf        int
		timeout    time.Duration
	}{
		{math.MaxUint64, 1, time.Second},
		{1, 0, time.Second},
		{1, -1, time.Second},
		{1, MaxRelayBufferBytes + 1, time.Second},
		{1, 1, 0},
		{1, 1, -time.Second},
		{1, 1, time.Duration(math.MaxInt64)},
	}
	for i, tc := range invalid {
		if _, err := NewTransferBudget(tc.maxPayload, tc.buf, tc.timeout); err == nil {
			t.Fatalf("case %d: expected error for invalid budget %+v", i, tc)
		} else if se, ok := storage.AsStorageError(err); !ok || se.Kind() != storage.KindInvalidArgument {
			t.Fatalf("case %d: expected InvalidArgument StorageError, got %T %v", i, err, err)
		}
	}
}

func TestHelperPayloadStorageNeverGrowsWhileWithholdingOrPartiallyDelivering(t *testing.T) {
	payload := make([]byte, 100)
	for i := range payload {
		payload[i] = byte(i)
	}
	for _, bufSize := range []int{1, 2, 7, 32, MaxRelayBufferBytes} {
		progress := &relayProgress{}
		ctrl := storage.NewOperationControl(time.Now().Add(5*time.Second), storage.NewCancellation())
		vr := newValidatingReader(
			strings.NewReader(string(payload)),
			uint64(len(payload)),
			bufSize,
			progress,
			ctrl,
		)
		origPtr := &vr.buffer[0]
		origCap := cap(vr.buffer)
		origLen := len(vr.buffer)

		var collected []byte
		var one [1]byte
		for {
			n, err := vr.Read(one[:])
			if n > 0 {
				collected = append(collected, one[:n]...)
			}
			if &vr.buffer[0] != origPtr || cap(vr.buffer) != origCap || len(vr.buffer) != origLen {
				t.Fatalf("bufSize=%d: backing buffer reallocated or grew", bufSize)
			}
			if errors.Is(err, io.EOF) {
				break
			}
			if err != nil {
				t.Fatalf("bufSize=%d: unexpected read error: %v", bufSize, err)
			}
		}
		if string(collected) != string(payload) {
			t.Fatalf("bufSize=%d: payload mismatch", bufSize)
		}
		consumed, delivered, validated, fk := progress.snapshot()
		if !validated || fk != nil || consumed != 100 || delivered != 100 {
			t.Fatalf("bufSize=%d: got consumed=%d delivered=%d validated=%v fk=%v", bufSize, consumed, delivered, validated, fk)
		}
	}
}

func TestExactAndEmptySourcesProveEOFForExactNNoExtraPollWriters(t *testing.T) {
	for length := 0; length < 10; length++ {
		data := make([]byte, length)
		for i := range data {
			data[i] = byte('a' + i)
		}
		for buf := 1; buf <= 5; buf++ {
			src := newFakeSource(data)
			dst := newFakeDest()
			req := NewRelayRequest(
				storage.ReadCurrent("src.bin"),
				"dst.bin",
				storage.PreconditionNone(),
				MetadataPolicyNone,
				mustBudget(t, 64, buf, 5*time.Second),
			)
			receipt, fail := RelayCopy(src, dst, req, storage.NewCancellation())
			if fail != nil {
				t.Fatalf("len=%d buf=%d: unexpected failure: %v", length, buf, fail)
			}
			if receipt.SourceBytesConsumed() != uint64(length) || receipt.DestinationBytesHandedOff() != uint64(length) {
				t.Fatalf("len=%d buf=%d: counters=(%d,%d)", length, buf, receipt.SourceBytesConsumed(), receipt.DestinationBytesHandedOff())
			}
			if receipt.Strategy() != storage.CopyStrategyRelay {
				t.Fatalf("expected CopyStrategyRelay, got %q", receipt.Strategy())
			}
			if src.counts.open.Load() != 1 || dst.counts.execute.Load() != 1 || src.counts.polls.Load() < 1 {
				t.Fatalf("len=%d buf=%d: open=%d execute=%d polls=%d", length, buf, src.counts.open.Load(), dst.counts.execute.Load(), src.counts.polls.Load())
			}
		}
	}
}

func TestShortExcessAndSourceFaultNeverReleaseUnvalidatedFinalFragment(t *testing.T) {
	// 1. Short ("abc", declared=4, buf=2)
	{
		src := newFakeSource([]byte("abc"))
		dec := uint64(4)
		src.declaredTotal = &dec
		dst := newFakeDest()
		req := NewRelayRequest(storage.ReadCurrent("src.bin"), "dst.bin", storage.PreconditionNone(), MetadataPolicyNone, mustBudget(t, 64, 2, 5*time.Second))
		_, fail := RelayCopy(src, dst, req, storage.NewCancellation())
		if fail == nil || fail.Kind() != FailureLengthMismatch || fail.Commit() != storage.CommitUnknown {
			t.Fatalf("short: got %#v", fail)
		}
		if fail.SourceBytesConsumed() != 3 || fail.DestinationBytesHandedOff() != 3 {
			t.Fatalf("short counters: (%d,%d)", fail.SourceBytesConsumed(), fail.DestinationBytesHandedOff())
		}
	}
	// 2. Excess ("abcde", declared=4, buf=2) -> final "cd" + excess 'e' withheld!
	{
		src := newFakeSource([]byte("abcde"))
		dec := uint64(4)
		src.declaredTotal = &dec
		dst := newFakeDest()
		req := NewRelayRequest(storage.ReadCurrent("src.bin"), "dst.bin", storage.PreconditionNone(), MetadataPolicyNone, mustBudget(t, 64, 2, 5*time.Second))
		_, fail := RelayCopy(src, dst, req, storage.NewCancellation())
		if fail == nil || fail.Kind() != FailureLengthMismatch || fail.Commit() != storage.CommitUnknown {
			t.Fatalf("excess: got %#v", fail)
		}
		if fail.SourceBytesConsumed() != 5 || fail.DestinationBytesHandedOff() != 2 {
			t.Fatalf("excess counters: (%d,%d), want (5,2)", fail.SourceBytesConsumed(), fail.DestinationBytesHandedOff())
		}
	}
	// 3. Source fault ("abcd", declared=4, faultAt=3, buf=2)
	{
		src := newFakeSource([]byte("abcd"))
		faultAt := 3
		src.faultAt = &faultAt
		dst := newFakeDest()
		req := NewRelayRequest(storage.ReadCurrent("src.bin"), "dst.bin", storage.PreconditionNone(), MetadataPolicyNone, mustBudget(t, 64, 2, 5*time.Second))
		_, fail := RelayCopy(src, dst, req, storage.NewCancellation())
		if fail == nil || fail.Kind() != FailureSourceBody || fail.Commit() != storage.CommitUnknown {
			t.Fatalf("fault: got %#v", fail)
		}
		if fail.SourceBytesConsumed() != 3 || fail.DestinationBytesHandedOff() != 3 {
			t.Fatalf("fault counters: (%d,%d)", fail.SourceBytesConsumed(), fail.DestinationBytesHandedOff())
		}
		if strings.Contains(fail.Error(), "private-source-root") || strings.Contains(fmt.Sprintf("%#v", fail), "private-source-root") {
			t.Fatalf("raw source error leaked in failure formatting")
		}
	}
	// 4. Zero-length excess ("x", declared=0) -> NotStarted, execute == 0!
	{
		src := newFakeSource([]byte("x"))
		dec := uint64(0)
		src.declaredTotal = &dec
		dst := newFakeDest()
		req := NewRelayRequest(storage.ReadCurrent("src.bin"), "dst.bin", storage.PreconditionNone(), MetadataPolicyNone, mustBudget(t, 64, 2, 5*time.Second))
		_, fail := RelayCopy(src, dst, req, storage.NewCancellation())
		if fail == nil || fail.Kind() != FailureLengthMismatch || fail.Commit() != storage.CommitNotStarted {
			t.Fatalf("zero excess: got %#v", fail)
		}
		if fail.SourceBytesConsumed() != 1 || fail.DestinationBytesHandedOff() != 0 || dst.counts.execute.Load() != 0 {
			t.Fatalf("zero excess: consumed=%d delivered=%d execute=%d", fail.SourceBytesConsumed(), fail.DestinationBytesHandedOff(), dst.counts.execute.Load())
		}
	}
}

func TestEarlyAcknowledgementAndIgnoreBodyErrorAreCommittedFailures(t *testing.T) {
	// Early ack without reading body
	{
		src := newFakeSource([]byte("abcd"))
		dst := newFakeDest()
		dst.writeBehavior = writeEarly
		req := NewRelayRequest(storage.ReadCurrent("src.bin"), "dst.bin", storage.PreconditionNone(), MetadataPolicyNone, mustBudget(t, 64, 2, 5*time.Second))
		_, fail := RelayCopy(src, dst, req, storage.NewCancellation())
		if fail == nil || fail.Kind() != FailureLengthMismatch || fail.Commit() != storage.CommitCommitted || fail.SourceBytesConsumed() != 0 {
			t.Fatalf("early ack: got %#v", fail)
		}
	}
	// Writer ignores source overlong body error and returns Ok
	{
		src := newFakeSource([]byte("abcde"))
		dec := uint64(4)
		src.declaredTotal = &dec
		dst := newFakeDest()
		dst.writeBehavior = writeIgnoreBodyError
		req := NewRelayRequest(storage.ReadCurrent("src.bin"), "dst.bin", storage.PreconditionNone(), MetadataPolicyNone, mustBudget(t, 64, 2, 5*time.Second))
		_, fail := RelayCopy(src, dst, req, storage.NewCancellation())
		if fail == nil || fail.Kind() != FailureLengthMismatch || fail.Commit() != storage.CommitCommitted {
			t.Fatalf("ignore body error: got %#v", fail)
		}
		if fail.SourceBytesConsumed() != 5 || fail.DestinationBytesHandedOff() != 2 {
			t.Fatalf("ignore body error counters: (%d,%d)", fail.SourceBytesConsumed(), fail.DestinationBytesHandedOff())
		}
	}
}

func TestTerminalMappingPreservesOriginalCommitAndNestedChain(t *testing.T) {
	cases := []struct {
		mode       writeModeBehavior
		wantCommit storage.CommitKnowledge
		wantKind   storage.ErrorKind
	}{
		{writeLost, storage.CommitUnknown, storage.KindIO},
		{writeCommittedError, storage.CommitCommitted, storage.KindIO},
		{writeConflict, storage.CommitNotCommitted, storage.KindConflict},
	}
	for _, tc := range cases {
		src := newFakeSource([]byte("abcd"))
		dst := newFakeDest()
		dst.writeBehavior = tc.mode
		req := NewRelayRequest(storage.ReadCurrent("src.bin"), "secret-dst.bin", storage.PreconditionMustNotExist(), MetadataPolicyNone, mustBudget(t, 64, 4, 5*time.Second))
		_, fail := RelayCopy(src, dst, req, storage.NewCancellation())
		if fail == nil || fail.Kind() != FailureDestination || fail.Commit() != tc.wantCommit {
			t.Fatalf("mode=%v: got %#v", tc.mode, fail)
		}
		se, ok := storage.AsStorageError(fail)
		if !ok || se.Kind() != tc.wantKind {
			t.Fatalf("mode=%v: expected StorageError kind %q, got %v (%v)", tc.mode, tc.wantKind, se, ok)
		}
		if tc.wantKind == storage.KindConflict && se.ConflictKind() != storage.ConflictAlreadyExists {
			t.Fatalf("expected ConflictAlreadyExists, got %q", se.ConflictKind())
		}
		if strings.Contains(fail.Error(), "secret-dst.bin") || strings.Contains(fmt.Sprintf("%#v", fail), "secret-dst.bin") {
			t.Fatalf("destination key leaked in TransferFailure formatting")
		}
	}
}

func TestPreflightHooksMetadataLengthAndControlRefusals(t *testing.T) {
	// Zero-value budget rejected as InvalidRequest
	{
		src := newFakeSource([]byte("a"))
		dst := newFakeDest()
		req := NewRelayRequest(storage.ReadCurrent("src.bin"), "dst.bin", storage.PreconditionNone(), MetadataPolicyNone, TransferBudget{})
		_, fail := RelayCopy(src, dst, req, storage.NewCancellation())
		if fail == nil || fail.Kind() != FailureInvalidRequest || fail.Commit() != storage.CommitNotStarted {
			t.Fatalf("zero budget: got %#v", fail)
		}
	}
	// Empty destination key rejected before hook discovery
	{
		src := newFakeSource([]byte("a"))
		src.readHook = false
		dst := newFakeDest()
		req := NewRelayRequest(storage.ReadCurrent("src.bin"), "", storage.PreconditionNone(), MetadataPolicyNone, mustBudget(t, 64, 4, 5*time.Second))
		_, fail := RelayCopy(src, dst, req, storage.NewCancellation())
		if fail == nil || fail.Kind() != FailureInvalidRequest || fail.Commit() != storage.CommitNotStarted {
			t.Fatalf("empty dst: got %#v", fail)
		}
	}
	// Missing hooks never downgrade
	{
		src := newFakeSource([]byte("a"))
		src.readHook = false
		dst := newFakeDest()
		req := NewRelayRequest(storage.ReadCurrent("src.bin"), "dst.bin", storage.PreconditionNone(), MetadataPolicyNone, mustBudget(t, 64, 4, 5*time.Second))
		_, fail := RelayCopy(src, dst, req, storage.NewCancellation())
		if fail == nil || fail.Kind() != FailureSourceExtensionUnavailable || fail.Commit() != storage.CommitNotStarted {
			t.Fatalf("missing read hook: got %#v", fail)
		}

		src2 := newFakeSource([]byte("a"))
		dst2 := newFakeDest()
		dst2.writeHook = false
		_, fail2 := RelayCopy(src2, dst2, req, storage.NewCancellation())
		if fail2 == nil || fail2.Kind() != FailureDestinationExtensionUnavailable || fail2.Commit() != storage.CommitNotStarted {
			t.Fatalf("missing write hook: got %#v", fail2)
		}
	}
	// Unsupported predicate, pre-cancelled, and unsupported metadata refuse before open
	{
		src := newFakeSource([]byte("a"))
		dst := newFakeDest()
		dst.putSupport = storage.NewPutSupport(storage.WriteModeSinglePart, true, true, false, false, false, 1024)

		reqMatch := NewRelayRequest(storage.ReadCurrent("src.bin"), "dst.bin", storage.PreconditionMatch(`"e1"`), MetadataPolicyNone, mustBudget(t, 64, 4, 5*time.Second))
		_, fail := RelayCopy(src, dst, reqMatch, storage.NewCancellation())
		if fail == nil || fail.Kind() != FailureAdmission || fail.Cause().Kind() != storage.ExtErrUnsupportedPredicate || src.counts.open.Load() != 0 {
			t.Fatalf("unsupported predicate: got %#v open=%d", fail, src.counts.open.Load())
		}

		reqMeta := NewRelayRequest(storage.ReadCurrent("src.bin"), "dst.bin", storage.PreconditionNone(), MetadataPolicyContentTypeOnly, mustBudget(t, 64, 4, 5*time.Second))
		_, failMeta := RelayCopy(src, dst, reqMeta, storage.NewCancellation())
		if failMeta == nil || failMeta.Kind() != FailureAdmission || failMeta.Cause().Kind() != storage.ExtErrUnsupportedMetadata || src.counts.open.Load() != 0 {
			t.Fatalf("unsupported metadata: got %#v open=%d", failMeta, src.counts.open.Load())
		}

		cancel := storage.NewCancellation()
		cancel.Cancel()
		reqOK := NewRelayRequest(storage.ReadCurrent("src.bin"), "dst.bin", storage.PreconditionNone(), MetadataPolicyNone, mustBudget(t, 64, 4, 5*time.Second))
		_, failCancel := RelayCopy(src, dst, reqOK, cancel)
		if failCancel == nil || failCancel.Kind() != FailureCancelled || failCancel.Commit() != storage.CommitNotStarted || src.counts.open.Load() != 0 {
			t.Fatalf("precancel: got %#v", failCancel)
		}
	}
	// Unknown length, oversize length (caller and destination), and Unavailable metadata refuse before body poll or execute
	{
		src := newFakeSource([]byte("abcd"))
		src.declaredTotal = nil
		dst := newFakeDest()
		req := NewRelayRequest(storage.ReadCurrent("src.bin"), "dst.bin", storage.PreconditionNone(), MetadataPolicyNone, mustBudget(t, 64, 4, 5*time.Second))
		_, fail := RelayCopy(src, dst, req, storage.NewCancellation())
		if fail == nil || fail.Kind() != FailureAdmission || fail.Cause().Kind() != storage.ExtErrLengthRequired || src.counts.polls.Load() != 0 || dst.counts.execute.Load() != 0 {
			t.Fatalf("unknown length: got %#v", fail)
		}
		if _, hasSrc := fail.Source(); !hasSrc {
			t.Fatalf("expected source receipt preserved after open")
		}

		src2 := newFakeSource([]byte("abcd"))
		reqSmall := NewRelayRequest(storage.ReadCurrent("src.bin"), "dst.bin", storage.PreconditionNone(), MetadataPolicyNone, mustBudget(t, 3, 4, 5*time.Second))
		_, fail2 := RelayCopy(src2, dst, reqSmall, storage.NewCancellation())
		if fail2 == nil || fail2.Kind() != FailureAdmission || fail2.Cause().Kind() != storage.ExtErrLengthLimit || dst.counts.admit.Load() != 0 || src2.counts.polls.Load() != 0 {
			t.Fatalf("caller limit: got %#v admit=%d", fail2, dst.counts.admit.Load())
		}

		src3 := newFakeSource([]byte("abcd"))
		src3.userMetadata = storage.Unavailable[map[string]string]()
		reqUM := NewRelayRequest(storage.ReadCurrent("src.bin"), "dst.bin", storage.PreconditionNone(), MetadataPolicyContentTypeAndUserMetadata, mustBudget(t, 64, 4, 5*time.Second))
		_, fail3 := RelayCopy(src3, dst, reqUM, storage.NewCancellation())
		if fail3 == nil || fail3.Kind() != FailureAdmission || fail3.Cause().Kind() != storage.ExtErrUnsupportedMetadata || dst.counts.admit.Load() != 0 {
			t.Fatalf("unavailable metadata: got %#v", fail3)
		}
	}
}

func TestMetadataPoliciesGuardedBindingsAndOpenAdmitErrors(t *testing.T) {
	// Metadata policies map exact PutOptions
	for _, pol := range []MetadataPolicy{MetadataPolicyNone, MetadataPolicyContentTypeOnly, MetadataPolicyContentTypeAndUserMetadata} {
		src := newFakeSource([]byte("hello"))
		dst := newFakeDest()
		req := NewRelayRequest(storage.ReadCurrent("src.bin"), "dst.bin", storage.PreconditionMustNotExist(), pol, mustBudget(t, 64, 4, 5*time.Second))
		receipt, fail := RelayCopy(src, dst, req, storage.NewCancellation())
		if fail != nil {
			t.Fatalf("policy=%s: unexpected fail %v", pol, fail)
		}
		if receipt.Metadata() != pol {
			t.Fatalf("expected metadata policy %s, got %s", pol, receipt.Metadata())
		}
		opts := dst.admittedOptions
		switch pol {
		case MetadataPolicyNone:
			if opts.ContentType != nil || len(opts.Metadata) != 0 {
				t.Fatalf("None copied metadata: %+v", opts)
			}
		case MetadataPolicyContentTypeOnly:
			if opts.ContentType == nil || *opts.ContentType != "text/plain" || len(opts.Metadata) != 0 {
				t.Fatalf("ContentTypeOnly mismatch: %+v", opts)
			}
		case MetadataPolicyContentTypeAndUserMetadata:
			if opts.ContentType == nil || *opts.ContentType != "text/plain" || opts.Metadata["k"] != "v" {
				t.Fatalf("ContentTypeAndUserMetadata mismatch: %+v", opts)
			}
		}
	}

	// Guarded selections (NativeVersion & ValidatorMatch) + wrong binding
	{
		src := newFakeSource([]byte("guarded"))
		dst := newFakeDest()
		selVer, err := src.BindGuardedRead("src.bin", storage.NativeVersionSelector("v1"))
		if err != nil {
			t.Fatal(err)
		}
		reqVer := NewRelayRequest(storage.ReadGuarded(selVer), "dst.bin", storage.PreconditionMatch(`"dst-old"`), MetadataPolicyNone, mustBudget(t, 64, 4, 5*time.Second))
		recVer, fail := RelayCopy(src, dst, reqVer, storage.NewCancellation())
		if fail != nil || recVer.Enforcement() != storage.ReadEnforcementNativeVersion {
			t.Fatalf("native version guarded relay: rec=%v fail=%v", recVer, fail)
		}

		selWrong, err := src.BindGuardedRead("other.bin", storage.ValidatorMatchSelector(`"src-etag-1"`))
		if err != nil {
			t.Fatal(err)
		}
		srcWrong := newFakeSource([]byte("guarded"))
		dstWrong := newFakeDest()
		reqWrong := NewRelayRequest(storage.ReadGuarded(selWrong), "dst.bin", storage.PreconditionNone(), MetadataPolicyNone, mustBudget(t, 64, 4, 5*time.Second))
		_, failWrong := RelayCopy(srcWrong, dstWrong, reqWrong, storage.NewCancellation())
		if failWrong == nil || failWrong.Kind() != FailureSourceOpen || failWrong.Commit() != storage.CommitNotStarted || dstWrong.counts.execute.Load() != 0 {
			t.Fatalf("wrong binding: got %#v", failWrong)
		}
	}

	// Source open error & admit error preserve cause without body poll
	{
		src := newFakeSource([]byte("abcd"))
		tKey := "src.bin"
		src.openError = storage.NewExtensionError(storage.ExtErrProvider, storage.NewAccessDeniedError(storage.ProviderLocal, storage.OpGet, &tKey, "denied"))
		dst := newFakeDest()
		req := NewRelayRequest(storage.ReadCurrent("src.bin"), "dst.bin", storage.PreconditionNone(), MetadataPolicyNone, mustBudget(t, 64, 4, 5*time.Second))
		_, fail := RelayCopy(src, dst, req, storage.NewCancellation())
		if fail == nil || fail.Kind() != FailureSourceOpen || fail.Commit() != storage.CommitNotStarted || src.counts.polls.Load() != 0 {
			t.Fatalf("open error: got %#v", fail)
		}
		if se, ok := storage.AsStorageError(fail); !ok || se.Kind() != storage.KindAccessDenied {
			t.Fatalf("expected AccessDenied cause, got %v", se)
		}

		src2 := newFakeSource([]byte("abcd"))
		dst2 := newFakeDest()
		op := storage.OpPut
		dst2.admitError = storage.NewExtensionError(storage.ExtErrInvalidRequest, storage.NewInvalidArgumentError(&op, "key", "invalid"))
		_, fail2 := RelayCopy(src2, dst2, req, storage.NewCancellation())
		if fail2 == nil || fail2.Kind() != FailureAdmission || fail2.Commit() != storage.CommitNotStarted || src2.counts.polls.Load() != 0 || dst2.counts.execute.Load() != 0 {
			t.Fatalf("admit error: got %#v", fail2)
		}
	}
}

func TestCancellationDeadlineAndPartialDrainInvariants(t *testing.T) {
	// 1. Deadline after dispatch -> Deadline, Unknown, execute == 1
	{
		src := newFakeSource([]byte("abcd"))
		dst := newFakeDest()
		dst.writeBehavior = writePending
		req := NewRelayRequest(storage.ReadCurrent("src.bin"), "dst.bin", storage.PreconditionNone(), MetadataPolicyNone, mustBudget(t, 64, 4, 25*time.Millisecond))
		_, fail := RelayCopy(src, dst, req, storage.NewCancellation())
		if fail == nil || fail.Kind() != FailureDeadline || fail.Commit() != storage.CommitUnknown || dst.counts.execute.Load() != 1 {
			t.Fatalf("deadline after dispatch: got %#v", fail)
		}
	}
	// 2. Cancellation after dispatch -> Cancelled, Unknown, body closed once
	{
		src := newFakeSource([]byte("abcd"))
		dst := newFakeDest()
		dst.writeBehavior = writePending
		started := make(chan struct{})
		dst.writeStartedCh = started
		cancel := storage.NewCancellation()
		go func() {
			<-started
			cancel.Cancel()
		}()
		req := NewRelayRequest(storage.ReadCurrent("src.bin"), "dst.bin", storage.PreconditionNone(), MetadataPolicyNone, mustBudget(t, 64, 4, 5*time.Second))
		_, fail := RelayCopy(src, dst, req, cancel)
		if fail == nil || fail.Kind() != FailureCancelled || fail.Commit() != storage.CommitUnknown || src.counts.dropped.Load() != 1 {
			t.Fatalf("cancel after dispatch: got %#v dropped=%d", fail, src.counts.dropped.Load())
		}
	}
	// 3. Cancellation inside writer before Ok -> Cancelled, Committed
	{
		src := newFakeSource([]byte("abcd"))
		dst := newFakeDest()
		dst.writeBehavior = writeCancelThenAck
		req := NewRelayRequest(storage.ReadCurrent("src.bin"), "dst.bin", storage.PreconditionNone(), MetadataPolicyNone, mustBudget(t, 64, 4, 5*time.Second))
		_, fail := RelayCopy(src, dst, req, storage.NewCancellation())
		if fail == nil || fail.Kind() != FailureCancelled || fail.Commit() != storage.CommitCommitted || fail.DestinationBytesHandedOff() != 4 {
			t.Fatalf("cancel then ack: got %#v", fail)
		}
	}
	// 4. Cancellation after timely completion does not overturn receipt
	{
		src := newFakeSource([]byte("abcd"))
		dst := newFakeDest()
		cancel := storage.NewCancellation()
		req := NewRelayRequest(storage.ReadCurrent("src.bin"), "dst.bin", storage.PreconditionNone(), MetadataPolicyNone, mustBudget(t, 64, 4, 5*time.Second))
		rec, fail := RelayCopy(src, dst, req, cancel)
		cancel.Cancel()
		if fail != nil || rec == nil || rec.DestinationBytesHandedOff() != 4 {
			t.Fatalf("cancel after ok: rec=%v fail=%v", rec, fail)
		}
	}
	// 5. Blocking source poll charges consumed but withholds bytes after deadline
	{
		src := newFakeSource([]byte("a"))
		src.sourceBlock = 70 * time.Millisecond
		dst := newFakeDest()
		req := NewRelayRequest(storage.ReadCurrent("src.bin"), "dst.bin", storage.PreconditionNone(), MetadataPolicyNone, mustBudget(t, 64, 4, 20*time.Millisecond))
		_, fail := RelayCopy(src, dst, req, storage.NewCancellation())
		if fail == nil || fail.Kind() != FailureDeadline || fail.Commit() != storage.CommitUnknown || fail.SourceBytesConsumed() != 1 || fail.DestinationBytesHandedOff() != 0 {
			t.Fatalf("late source poll: got %#v", fail)
		}
	}
	// 6. Cross-goroutine cancellation during source poll withholds returned bytes
	{
		src := newFakeSource([]byte("a"))
		src.sourceBlock = 50 * time.Millisecond
		readStarted := make(chan struct{})
		src.readStartedCh = readStarted
		dst := newFakeDest()
		cancel := storage.NewCancellation()
		go func() {
			<-readStarted
			cancel.Cancel()
		}()
		req := NewRelayRequest(storage.ReadCurrent("src.bin"), "dst.bin", storage.PreconditionNone(), MetadataPolicyNone, mustBudget(t, 64, 4, 5*time.Second))
		_, fail := RelayCopy(src, dst, req, cancel)
		if fail == nil || fail.Kind() != FailureCancelled || fail.Commit() != storage.CommitUnknown || fail.SourceBytesConsumed() != 1 || fail.DestinationBytesHandedOff() != 0 {
			t.Fatalf("cancel during source poll: got %#v", fail)
		}
	}
	// 7. Late destination Ok preserves Committed as Deadline failure
	{
		src := newFakeSource([]byte("a"))
		dst := newFakeDest()
		dst.writeBehavior = writeLateAck
		req := NewRelayRequest(storage.ReadCurrent("src.bin"), "dst.bin", storage.PreconditionNone(), MetadataPolicyNone, mustBudget(t, 64, 4, 20*time.Millisecond))
		_, fail := RelayCopy(src, dst, req, storage.NewCancellation())
		if fail == nil || fail.Kind() != FailureDeadline || fail.Commit() != storage.CommitCommitted || fail.DestinationBytesHandedOff() != 1 {
			t.Fatalf("late ack: got %#v", fail)
		}
	}
	// 8. Late open or admission never polls body or executes destination
	{
		src := newFakeSource([]byte("a"))
		src.openDelay = 60 * time.Millisecond
		dst := newFakeDest()
		req := NewRelayRequest(storage.ReadCurrent("src.bin"), "dst.bin", storage.PreconditionNone(), MetadataPolicyNone, mustBudget(t, 64, 4, 15*time.Millisecond))
		_, fail := RelayCopy(src, dst, req, storage.NewCancellation())
		if fail == nil || fail.Kind() != FailureDeadline || fail.Commit() != storage.CommitNotStarted || src.counts.polls.Load() != 0 || dst.counts.execute.Load() != 0 {
			t.Fatalf("late open: got %#v", fail)
		}

		src2 := newFakeSource([]byte("a"))
		dst2 := newFakeDest()
		dst2.admitDelay = 60 * time.Millisecond
		_, fail2 := RelayCopy(src2, dst2, req, storage.NewCancellation())
		if fail2 == nil || fail2.Kind() != FailureDeadline || fail2.Commit() != storage.CommitNotStarted || src2.counts.polls.Load() != 0 || dst2.counts.execute.Load() != 0 {
			t.Fatalf("late admit: got %#v", fail2)
		}
	}
	// 9. Partial destination failure does not drain source or conflate counters
	{
		src := newFakeSource([]byte("abcdef"))
		dst := newFakeDest()
		dst.writeBehavior = writePartialError
		req := NewRelayRequest(storage.ReadCurrent("src.bin"), "dst.bin", storage.PreconditionNone(), MetadataPolicyNone, mustBudget(t, 64, 2, 5*time.Second))
		_, fail := RelayCopy(src, dst, req, storage.NewCancellation())
		if fail == nil || fail.Kind() != FailureDestination || fail.Commit() != storage.CommitNotCommitted {
			t.Fatalf("partial dest fail: got %#v", fail)
		}
		if fail.SourceBytesConsumed() != 2 || fail.DestinationBytesHandedOff() != 1 || src.counts.polls.Load() != 1 {
			t.Fatalf("partial counters: consumed=%d delivered=%d polls=%d", fail.SourceBytesConsumed(), fail.DestinationBytesHandedOff(), src.counts.polls.Load())
		}
	}
	// 10. Empty source I/O error is NotStarted and never executes destination
	{
		src := newFakeSource(nil)
		zero := 0
		src.faultAt = &zero
		dst := newFakeDest()
		req := NewRelayRequest(storage.ReadCurrent("src.bin"), "dst.bin", storage.PreconditionNone(), MetadataPolicyNone, mustBudget(t, 64, 4, 5*time.Second))
		_, fail := RelayCopy(src, dst, req, storage.NewCancellation())
		if fail == nil || fail.Kind() != FailureSourceBody || fail.Commit() != storage.CommitNotStarted || dst.counts.execute.Load() != 0 {
			t.Fatalf("empty source err: got %#v execute=%d", fail, dst.counts.execute.Load())
		}
	}
	// 11. Source read windows bounded by caller buffer
	{
		payload := make([]byte, 100)
		for _, buf := range []int{1, 2, 7, 32} {
			src := newFakeSource(payload)
			dst := newFakeDest()
			req := NewRelayRequest(storage.ReadCurrent("src.bin"), "dst.bin", storage.PreconditionNone(), MetadataPolicyNone, mustBudget(t, 256, buf, 5*time.Second))
			if _, fail := RelayCopy(src, dst, req, storage.NewCancellation()); fail != nil {
				t.Fatalf("buf=%d: %v", buf, fail)
			}
			if src.counts.maxWindow.Load() != int64(buf) {
				t.Fatalf("buf=%d: maxWindow=%d", buf, src.counts.maxWindow.Load())
			}
		}
	}
	// 12. Cancellation during open, admit, and nonterminal source read
	{
		cancelOpen := storage.NewCancellation()
		src := newFakeSource([]byte("abcd"))
		src.cancelOnOpen = &cancelOpen
		dst := newFakeDest()
		req := NewRelayRequest(storage.ReadCurrent("src.bin"), "dst.bin", storage.PreconditionNone(), MetadataPolicyNone, mustBudget(t, 64, 4, 5*time.Second))
		_, fail := RelayCopy(src, dst, req, cancelOpen)
		if fail == nil || fail.Kind() != FailureCancelled || fail.Commit() != storage.CommitNotStarted || dst.counts.admit.Load() != 0 {
			t.Fatalf("cancel open: got %#v admit=%d", fail, dst.counts.admit.Load())
		}

		cancelAdmit := storage.NewCancellation()
		src2 := newFakeSource([]byte("abcd"))
		dst2 := newFakeDest()
		dst2.cancelOnAdmit = &cancelAdmit
		_, fail2 := RelayCopy(src2, dst2, req, cancelAdmit)
		if fail2 == nil || fail2.Kind() != FailureCancelled || fail2.Commit() != storage.CommitNotStarted || dst2.counts.execute.Load() != 0 {
			t.Fatalf("cancel admit: got %#v execute=%d", fail2, dst2.counts.execute.Load())
		}

		cancelPending := storage.NewCancellation()
		src3 := newFakeSource([]byte("abcd"))
		src3.pendingSourceRead = true
		readStarted := make(chan struct{})
		src3.readStartedCh = readStarted
		dst3 := newFakeDest()
		go func() {
			<-readStarted
			cancelPending.Cancel()
		}()
		_, fail3 := RelayCopy(src3, dst3, req, cancelPending)
		if fail3 == nil || fail3.Kind() != FailureCancelled || fail3.Commit() != storage.CommitUnknown || src3.counts.dropped.Load() != 1 {
			t.Fatalf("cancel pending source read: got %#v dropped=%d", fail3, src3.counts.dropped.Load())
		}
	}
}

func TestRelayFormattingRedactsPathsAndTokens(t *testing.T) {
	req := NewRelayRequest(
		storage.ReadCurrent("secret-source-key.txt"),
		"secret-dest-key.txt",
		storage.PreconditionMatch(`"secret-match-token"`),
		MetadataPolicyContentTypeOnly,
		mustBudget(t, 128, 16, 5*time.Second),
	)
	for _, s := range []string{req.String(), fmt.Sprintf("%#v", req)} {
		for _, marker := range []string{"secret-source-key", "secret-dest-key", "secret-match-token"} {
			if strings.Contains(s, marker) {
				t.Fatalf("RelayRequest formatting leaked %q: %s", marker, s)
			}
		}
	}

	src := newFakeSource([]byte("ok"))
	dst := newFakeDest()
	rec, fail := RelayCopy(
		src,
		dst,
		NewRelayRequest(
			storage.ReadCurrent("secret-source-key.txt"),
			"secret-dest-key.txt",
			storage.PreconditionNone(),
			MetadataPolicyNone,
			mustBudget(t, 128, 16, 5*time.Second),
		),
		storage.NewCancellation(),
	)
	if fail != nil {
		t.Fatal(fail)
	}
	for _, s := range []string{rec.String(), fmt.Sprintf("%#v", rec)} {
		for _, marker := range []string{"secret-source-key", "secret-dest-key", "dst-etag-1", "src-etag-1"} {
			if strings.Contains(s, marker) {
				t.Fatalf("TransferReceipt formatting leaked %q: %s", marker, s)
			}
		}
	}
}
