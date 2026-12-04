// SPDX-License-Identifier: MIT OR Apache-2.0

package ops

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"math"
	"strings"
	"time"
	"unicode/utf8"

	"github.com/3leaps/storageprims/storage"
)

// Hard caps for bounded inspection operations (DDR-0009).
const (
	MaxBudgetBytes      uint64 = 64 * 1024 * 1024
	MaxOutputBytes      uint64 = 8 * 1024 * 1024
	MaxPendingLineBytes uint64 = 8 * 1024 * 1024
	MaxHelperRequests   uint32 = 64
	MaxLineCount        int    = 10_000
	MaxChunkSize        uint64 = 1024 * 1024
	MaxProbeSize        uint64 = 1024 * 1024
)

// ReadStrategy identifies the strategy used by a bounded line operation.
type ReadStrategy string

const (
	ReadStrategyRangeBackward ReadStrategy = "range_backward"
	ReadStrategyRangeMidpoint ReadStrategy = "range_midpoint"
	ReadStrategyForwardStream ReadStrategy = "forward_stream"
)

// LineEnding classifies observed line terminators in a LineResult.
type LineEnding string

const (
	LineEndingLF      LineEnding = "lf"
	LineEndingCRLF    LineEnding = "cr_lf"
	LineEndingCR      LineEnding = "cr"
	LineEndingMixed   LineEnding = "mixed"
	LineEndingUnknown LineEnding = "unknown"
)

// LineResult holds bounded line-inspection output and byte-offset provenance.
type LineResult struct {
	Lines           []string     `json:"lines"`
	ByteOffsetStart uint64       `json:"byte_offset_start"`
	ByteOffsetEnd   uint64       `json:"byte_offset_end"`
	TotalSize       uint64       `json:"total_size"`
	Strategy        ReadStrategy `json:"strategy"`
	LineEnding      LineEnding   `json:"line_ending"`
}

// LineOptions configures chunking, binary-probe window, and forward-stream override.
type LineOptions struct {
	ChunkSize   uint64 `json:"chunk_size"`
	ProbeSize   int    `json:"probe_size"`
	ForceStream bool   `json:"force_stream"`
}

// DefaultLineOptions returns the canonical LineOptions defaults (DDR-0009).
func DefaultLineOptions() LineOptions {
	return LineOptions{
		ChunkSize:   256 * 1024,
		ProbeSize:   32 * 1024,
		ForceStream: false,
	}
}

// InspectionBudget defines finite resource limits for bounded inspection operations (DDR-0009).
type InspectionBudget struct {
	PayloadBytes     uint64        `json:"payload_bytes"`
	HelperRequests   uint32        `json:"helper_requests"`
	OutputBytes      uint64        `json:"output_bytes"`
	PendingLineBytes uint64        `json:"pending_line_bytes"`
	LineCount        int           `json:"line_count"`
	ChunkSize        uint64        `json:"chunk_size"`
	ProbeSize        uint64        `json:"probe_size"`
	WallTime         time.Duration `json:"-"`
}

// DefaultInspectionBudget returns the canonical InspectionBudget defaults (DDR-0009).
func DefaultInspectionBudget() InspectionBudget {
	return InspectionBudget{
		PayloadBytes:     8 * 1024 * 1024,
		HelperRequests:   16,
		OutputBytes:      1024 * 1024,
		PendingLineBytes: 1024 * 1024,
		LineCount:        256,
		ChunkSize:        256 * 1024,
		ProbeSize:        32 * 1024,
		WallTime:         30 * time.Second,
	}
}

type inspectionBudgetWire struct {
	PayloadBytes     uint64 `json:"payload_bytes"`
	HelperRequests   uint32 `json:"helper_requests"`
	OutputBytes      uint64 `json:"output_bytes"`
	PendingLineBytes uint64 `json:"pending_line_bytes"`
	LineCount        int    `json:"line_count"`
	ChunkSize        uint64 `json:"chunk_size"`
	ProbeSize        uint64 `json:"probe_size"`
	WallTimeMs       uint64 `json:"wall_time"`
}

func (b InspectionBudget) MarshalJSON() ([]byte, error) {
	var ms uint64
	if m := b.WallTime.Milliseconds(); m > 0 {
		ms = uint64(m) // #nosec G115 -- m > 0 verified above
	}
	return json.Marshal(inspectionBudgetWire{
		PayloadBytes:     b.PayloadBytes,
		HelperRequests:   b.HelperRequests,
		OutputBytes:      b.OutputBytes,
		PendingLineBytes: b.PendingLineBytes,
		LineCount:        b.LineCount,
		ChunkSize:        b.ChunkSize,
		ProbeSize:        b.ProbeSize,
		WallTimeMs:       ms,
	})
}

func (b *InspectionBudget) UnmarshalJSON(data []byte) error {
	var w inspectionBudgetWire
	if err := json.Unmarshal(data, &w); err != nil {
		return err
	}
	if w.WallTimeMs > uint64(math.MaxInt64/int64(time.Millisecond)) {
		return errors.New("ops: wall_time milliseconds overflow time.Duration")
	}
	*b = InspectionBudget{
		PayloadBytes:     w.PayloadBytes,
		HelperRequests:   w.HelperRequests,
		OutputBytes:      w.OutputBytes,
		PendingLineBytes: w.PendingLineBytes,
		LineCount:        w.LineCount,
		ChunkSize:        w.ChunkSize,
		ProbeSize:        w.ProbeSize,
		WallTime:         time.Duration(w.WallTimeMs) * time.Millisecond, // #nosec G115 -- guarded above
	}
	return nil
}

// BytePreview holds the result of a selected first-N byte preview.
type BytePreview struct {
	Bytes                []byte
	Receipt              storage.SourceReceipt
	ConsumedPayloadBytes uint64
	HelperRequests       uint32
}

func (p BytePreview) String() string {
	return fmt.Sprintf(
		"BytePreview{bytes_len:%d, consumed_payload_bytes:%d, helper_requests:%d}",
		len(p.Bytes),
		p.ConsumedPayloadBytes,
		p.HelperRequests,
	)
}

func (p BytePreview) GoString() string { return p.String() }

type inspectionLedger struct {
	provider       storage.ProviderKind
	operation      storage.StorageOperation
	budget         InspectionBudget
	deadline       time.Time
	helperRequests uint32
	payloadBytes   uint64
	outputBytes    uint64
}

func newInspectionLedger(
	provider storage.ProviderKind,
	operation storage.StorageOperation,
	budget InspectionBudget,
) (*inspectionLedger, error) {
	if err := validateInspectionBudget(operation, budget); err != nil {
		return nil, err
	}
	now := time.Now()
	// Reject durations so large that wall-clock addition would saturate/overflow.
	if budget.WallTime > time.Duration(math.MaxInt64/2) {
		return nil, storage.NewInvalidArgumentError(
			&operation,
			"wall_time",
			"duration cannot be represented by the monotonic clock",
		)
	}
	return &inspectionLedger{
		provider:  provider,
		operation: operation,
		budget:    budget,
		deadline:  now.Add(budget.WallTime),
	}, nil
}

func (l *inspectionLedger) wallTimeMillis() uint64 {
	m := l.budget.WallTime.Milliseconds()
	if m <= 0 {
		return 0
	}
	return uint64(m) // #nosec G115 -- m > 0 verified above
}

func (l *inspectionLedger) limitErr(dim storage.InspectionLimitDimension, configured, consumed uint64) *storage.StorageError {
	p := l.provider
	return storage.NewInspectionError(
		&p,
		l.operation,
		storage.InspectionLimitExceeded,
		&dim,
		configured,
		consumed,
	)
}

func (l *inspectionLedger) deadlineLimitErr() *storage.StorageError {
	ms := l.wallTimeMillis()
	return l.limitErr(storage.LimitDeadline, ms, ms)
}

func (l *inspectionLedger) checkDeadline() error {
	if !time.Now().Before(l.deadline) {
		return l.deadlineLimitErr()
	}
	return nil
}

func (l *inspectionLedger) checkPostCall(parent context.Context) error {
	if err := l.checkDeadline(); err != nil {
		return err
	}
	if parent != nil {
		if pErr := parent.Err(); pErr != nil {
			op := l.operation
			return storage.NewIOError(&op, errors.New("inspection cancelled by caller context"))
		}
	}
	return nil
}

func (l *inspectionLedger) callCtx(parent context.Context) (context.Context, context.CancelFunc, error) {
	if parent == nil {
		parent = context.Background()
	}
	if err := l.checkDeadline(); err != nil {
		return nil, nil, err
	}
	ctx, cancel := context.WithDeadline(parent, l.deadline)
	return ctx, cancel, nil
}

func (l *inspectionLedger) mapCallErr(parent context.Context, err error) error {
	if err == nil {
		return nil
	}
	parentErr := error(nil)
	if parent != nil {
		parentErr = parent.Err()
	}
	if parentErr == nil && (!time.Now().Before(l.deadline) || errors.Is(err, context.DeadlineExceeded)) {
		return l.deadlineLimitErr()
	}
	return err
}

func (l *inspectionLedger) request() error {
	if err := l.checkDeadline(); err != nil {
		return err
	}
	if l.helperRequests == math.MaxUint32 {
		return l.limitErr(storage.LimitRequests, uint64(l.budget.HelperRequests), math.MaxUint64)
	}
	next := l.helperRequests + 1
	if next > l.budget.HelperRequests {
		return l.limitErr(storage.LimitRequests, uint64(l.budget.HelperRequests), uint64(next))
	}
	l.helperRequests = next
	return nil
}

func (l *inspectionLedger) admitPayload(n uint64) error {
	if err := l.checkDeadline(); err != nil {
		return err
	}
	if n > math.MaxUint64-l.payloadBytes {
		return l.limitErr(storage.LimitPayloadBytes, l.budget.PayloadBytes, math.MaxUint64)
	}
	next := l.payloadBytes + n
	if next > l.budget.PayloadBytes {
		return l.limitErr(storage.LimitPayloadBytes, l.budget.PayloadBytes, next)
	}
	l.payloadBytes = next
	return nil
}

func (l *inspectionLedger) releasePayload(n uint64) {
	if n >= l.payloadBytes {
		l.payloadBytes = 0
		return
	}
	l.payloadBytes -= n
}

func (l *inspectionLedger) admitOutput(n uint64) error {
	if err := l.checkDeadline(); err != nil {
		return err
	}
	if n > math.MaxUint64-l.outputBytes {
		return l.limitErr(storage.LimitOutputBytes, l.budget.OutputBytes, math.MaxUint64)
	}
	next := l.outputBytes + n
	if next > l.budget.OutputBytes {
		return l.limitErr(storage.LimitOutputBytes, l.budget.OutputBytes, next)
	}
	l.outputBytes = next
	return nil
}

func validateInspectionBudget(op storage.StorageOperation, b InspectionBudget) error {
	invalid := func(arg, reason string) error {
		return storage.NewInvalidArgumentError(&op, arg, reason)
	}
	if b.PayloadBytes == 0 || b.PayloadBytes > MaxBudgetBytes {
		return invalid("payload_bytes", "must be within the finite inspection cap")
	}
	if b.HelperRequests == 0 || b.HelperRequests > MaxHelperRequests {
		return invalid("helper_requests", "must be within the finite inspection cap")
	}
	if b.OutputBytes == 0 || b.OutputBytes > MaxOutputBytes {
		return invalid("output_bytes", "must be within the finite inspection cap")
	}
	if b.PendingLineBytes == 0 || b.PendingLineBytes > MaxPendingLineBytes {
		return invalid("pending_line_bytes", "must be within the finite inspection cap")
	}
	if b.LineCount <= 0 || b.LineCount > MaxLineCount {
		return invalid("line_count", "must be within the finite inspection cap")
	}
	if b.ChunkSize == 0 || b.ChunkSize > MaxChunkSize {
		return invalid("chunk_size", "must be within the finite inspection cap")
	}
	if b.ProbeSize == 0 || b.ProbeSize > MaxProbeSize {
		return invalid("probe_size", "must be within the finite inspection cap")
	}
	if b.WallTime <= 0 {
		return invalid("wall_time", "must be a positive finite duration")
	}
	return nil
}

// PreviewBytes reads a selected first-N byte prefix through the source-guarded range contract (DDR-0009).
func PreviewBytes(
	ctx context.Context,
	provider storage.Provider,
	key string,
	length uint64,
	budget InspectionBudget,
) (BytePreview, error) {
	op := storage.OpPreviewBytes
	if length == 0 {
		return BytePreview{}, storage.NewInvalidArgumentError(&op, "length", "preview length must be greater than zero")
	}
	if provider == nil {
		return BytePreview{}, storage.NewInvalidArgumentError(&op, "provider", "provider must not be nil")
	}
	ledger, err := newInspectionLedger(provider.ProviderKind(), op, budget)
	if err != nil {
		return BytePreview{}, err
	}
	if err := validatePreviewRequest(length, ledger); err != nil {
		return BytePreview{}, err
	}
	guarded, err := storage.RequireGuardedReads(provider, op)
	if err != nil {
		return BytePreview{}, err
	}
	selection, _, err := observeAndBind(ctx, guarded, key, ledger)
	if err != nil {
		return BytePreview{}, err
	}
	if err := ledger.request(); err != nil {
		return BytePreview{}, err
	}
	cctx, cancel, err := ledger.callCtx(ctx)
	if err != nil {
		return BytePreview{}, err
	}
	selectedReceipt, err := guarded.GuardedHead(cctx, selection)
	cancel()
	if err != nil {
		return BytePreview{}, ledger.mapCallErr(ctx, err)
	}
	if err := ledger.checkPostCall(ctx); err != nil {
		return BytePreview{}, err
	}
	if selectedReceipt.TotalSize != nil && *selectedReceipt.TotalSize == 0 {
		return BytePreview{
			Bytes:                []byte{},
			Receipt:              selectedReceipt,
			ConsumedPayloadBytes: 0,
			HelperRequests:       ledger.helperRequests,
		}, nil
	}
	return previewBytesSelectedWithLedger(ctx, guarded, selection, length, ledger)
}

// PreviewBytesSelected reads a prefix from an already-bound guarded selection without re-observing it.
func PreviewBytesSelected(
	ctx context.Context,
	provider storage.GuardedReadProvider,
	providerKind storage.ProviderKind,
	selection storage.GuardedReadSelection,
	length uint64,
	budget InspectionBudget,
) (BytePreview, error) {
	op := storage.OpPreviewBytes
	if length == 0 {
		return BytePreview{}, storage.NewInvalidArgumentError(&op, "length", "preview length must be greater than zero")
	}
	if provider == nil {
		return BytePreview{}, storage.NewInvalidArgumentError(&op, "provider", "provider must not be nil")
	}
	ledger, err := newInspectionLedger(providerKind, op, budget)
	if err != nil {
		return BytePreview{}, err
	}
	if err := validatePreviewRequest(length, ledger); err != nil {
		return BytePreview{}, err
	}
	if err := ledger.request(); err != nil {
		return BytePreview{}, err
	}
	cctx, cancel, err := ledger.callCtx(ctx)
	if err != nil {
		return BytePreview{}, err
	}
	receipt, err := provider.GuardedHead(cctx, selection)
	cancel()
	if err != nil {
		return BytePreview{}, ledger.mapCallErr(ctx, err)
	}
	if err := ledger.checkPostCall(ctx); err != nil {
		return BytePreview{}, err
	}
	if receipt.TotalSize != nil && *receipt.TotalSize == 0 {
		return BytePreview{
			Bytes:                []byte{},
			Receipt:              receipt,
			ConsumedPayloadBytes: 0,
			HelperRequests:       ledger.helperRequests,
		}, nil
	}
	return previewBytesSelectedWithLedger(ctx, provider, selection, length, ledger)
}

func previewBytesSelectedWithLedger(
	ctx context.Context,
	provider storage.GuardedReadProvider,
	selection storage.GuardedReadSelection,
	length uint64,
	ledger *inspectionLedger,
) (BytePreview, error) {
	data, receipt, err := guardedRangeBytes(ctx, provider, selection, 0, length, ledger)
	if err != nil {
		return BytePreview{}, err
	}
	if err := ledger.admitOutput(uint64(len(data))); err != nil {
		return BytePreview{}, err
	}
	if err := ledger.checkPostCall(ctx); err != nil {
		return BytePreview{}, err
	}
	var consumed uint64
	if receipt.ReturnedWindow != nil {
		if n, ok := receipt.ReturnedWindow.CheckedLen(); ok {
			consumed = n
		}
	}
	return BytePreview{
		Bytes:                data,
		Receipt:              receipt,
		ConsumedPayloadBytes: consumed,
		HelperRequests:       ledger.helperRequests,
	}, nil
}

func validatePreviewRequest(length uint64, ledger *inspectionLedger) error {
	if length > ledger.budget.PayloadBytes {
		return ledger.limitErr(storage.LimitPayloadBytes, ledger.budget.PayloadBytes, length)
	}
	if length > ledger.budget.OutputBytes {
		return ledger.limitErr(storage.LimitOutputBytes, ledger.budget.OutputBytes, length)
	}
	return nil
}

func observeAndBind(
	ctx context.Context,
	provider storage.GuardedReadProvider,
	key string,
	ledger *inspectionLedger,
) (storage.GuardedReadSelection, storage.SourceReceipt, error) {
	if err := ledger.request(); err != nil {
		return storage.GuardedReadSelection{}, storage.SourceReceipt{}, err
	}
	cctx, cancel, err := ledger.callCtx(ctx)
	if err != nil {
		return storage.GuardedReadSelection{}, storage.SourceReceipt{}, err
	}
	obs, err := provider.ObserveSource(cctx, key)
	cancel()
	if err != nil {
		return storage.GuardedReadSelection{}, storage.SourceReceipt{}, ledger.mapCallErr(ctx, err)
	}
	if err := ledger.checkPostCall(ctx); err != nil {
		return storage.GuardedReadSelection{}, storage.SourceReceipt{}, err
	}
	var selector storage.SourceSelector
	switch {
	case obs.Receipt.NativeVersion != nil:
		selector = storage.NativeVersionSelector(*obs.Receipt.NativeVersion)
	case obs.Receipt.Validator != nil:
		selector = storage.ValidatorMatchSelector(*obs.Receipt.Validator)
	default:
		return storage.GuardedReadSelection{}, storage.SourceReceipt{}, storage.NewUnsupportedCapabilityError(
			ledger.provider,
			ledger.operation,
			storage.CapGuardedRead,
		)
	}
	sel, err := provider.BindGuardedRead(key, selector)
	if err != nil {
		return storage.GuardedReadSelection{}, storage.SourceReceipt{}, err
	}
	return sel, obs.Receipt, nil
}

func guardedRangeBytes(
	ctx context.Context,
	provider storage.GuardedReadProvider,
	selection storage.GuardedReadSelection,
	offset, length uint64,
	ledger *inspectionLedger,
) ([]byte, storage.SourceReceipt, error) {
	if length == 0 {
		return []byte{}, storage.SourceReceipt{Path: selection.Key()}, nil
	}
	if length == math.MaxUint64 {
		op := ledger.operation
		return nil, storage.SourceReceipt{}, storage.NewInvalidArgumentError(
			&op,
			"length",
			"range length cannot reserve an EOF proof byte",
		)
	}
	reserved := length + 1
	if err := ledger.admitPayload(reserved); err != nil {
		return nil, storage.SourceReceipt{}, err
	}
	if err := ledger.request(); err != nil {
		return nil, storage.SourceReceipt{}, err
	}
	cctx, cancel, err := ledger.callCtx(ctx)
	if err != nil {
		return nil, storage.SourceReceipt{}, err
	}
	defer cancel()

	resp, err := provider.GuardedGetRange(cctx, storage.GuardedRangeRequest{
		Selection: selection,
		Offset:    offset,
		Length:    length,
	})
	if err != nil {
		return nil, storage.SourceReceipt{}, ledger.mapCallErr(ctx, err)
	}
	if err := ledger.checkPostCall(ctx); err != nil {
		if resp != nil && resp.Reader != nil {
			_ = resp.Reader.Close()
		}
		return nil, storage.SourceReceipt{}, err
	}
	if resp == nil || resp.Reader == nil {
		return nil, storage.SourceReceipt{}, invalidGuardedRangeResponse(ledger.operation, "guarded range response is missing reader")
	}
	defer func() { _ = resp.Reader.Close() }()

	returnedLen, err := validateGuardedRangeReceipt(resp.Receipt, offset, length, ledger.operation)
	if err != nil {
		return nil, storage.SourceReceipt{}, err
	}
	if returnedLen > uint64(math.MaxInt) {
		return nil, storage.SourceReceipt{}, ledger.limitErr(storage.LimitPayloadBytes, ledger.budget.PayloadBytes, returnedLen)
	}
	capacity := int(returnedLen)

	scratchSize := min(ledger.budget.ChunkSize, returnedLen)
	if scratchSize == 0 || scratchSize > uint64(MaxChunkSize) {
		scratchSize = 1
	}
	scratch := make([]byte, int(scratchSize)) // #nosec G115 -- bounded by MaxChunkSize (1 MiB)
	out := make([]byte, 0, capacity)

	for len(out) < capacity {
		if err := ledger.checkPostCall(ctx); err != nil {
			return nil, storage.SourceReceipt{}, err
		}
		allowed := min(capacity-len(out), len(scratch))
		n, rerr := resp.Reader.Read(scratch[:allowed])
		if n < 0 {
			op := ledger.operation
			return nil, storage.SourceReceipt{}, storage.NewIOError(&op, errors.New("guarded range body read failed"))
		}
		if n > 0 {
			out = append(out, scratch[:n]...)
		}
		if rerr != nil {
			if errors.Is(rerr, io.EOF) {
				if err := ledger.checkPostCall(ctx); err != nil {
					return nil, storage.SourceReceipt{}, err
				}
				if len(out) < capacity {
					op := ledger.operation
					return nil, storage.SourceReceipt{}, storage.NewIOError(
						&op,
						fmt.Errorf("%w: guarded range body ended before its validated window", io.ErrUnexpectedEOF),
					)
				}
				break
			}
			mapped := ledger.mapCallErr(ctx, rerr)
			var se *storage.StorageError
			if errors.As(mapped, &se) {
				return nil, storage.SourceReceipt{}, se
			}
			op := ledger.operation
			return nil, storage.SourceReceipt{}, storage.NewIOError(&op, errors.New("guarded range body read failed"))
		}
		if err := ledger.checkPostCall(ctx); err != nil {
			return nil, storage.SourceReceipt{}, err
		}
		if n == 0 {
			continue
		}
	}

	var eofProbe [1]byte
	for {
		if err := ledger.checkPostCall(ctx); err != nil {
			return nil, storage.SourceReceipt{}, err
		}
		extra, perr := resp.Reader.Read(eofProbe[:])
		if extra < 0 {
			op := ledger.operation
			return nil, storage.SourceReceipt{}, storage.NewIOError(&op, errors.New("guarded range EOF check failed"))
		}
		if extra > 0 {
			return nil, storage.SourceReceipt{}, invalidGuardedRangeResponse(
				ledger.operation,
				"guarded range body exceeds its returned window",
			)
		}
		if errors.Is(perr, io.EOF) {
			if err := ledger.checkPostCall(ctx); err != nil {
				return nil, storage.SourceReceipt{}, err
			}
			break
		}
		if perr != nil {
			mapped := ledger.mapCallErr(ctx, perr)
			var se *storage.StorageError
			if errors.As(mapped, &se) {
				return nil, storage.SourceReceipt{}, se
			}
			op := ledger.operation
			return nil, storage.SourceReceipt{}, storage.NewIOError(&op, errors.New("guarded range EOF check failed"))
		}
		if err := ledger.checkPostCall(ctx); err != nil {
			return nil, storage.SourceReceipt{}, err
		}
	}

	if reserved > returnedLen {
		ledger.releasePayload(reserved - returnedLen)
	}
	if err := ledger.checkPostCall(ctx); err != nil {
		return nil, storage.SourceReceipt{}, err
	}
	return out, resp.Receipt, nil
}

func invalidGuardedRangeResponse(op storage.StorageOperation, detail string) *storage.StorageError {
	return storage.NewIOError(&op, errors.New(detail))
}

func validateGuardedRangeReceipt(
	receipt storage.SourceReceipt,
	offset, length uint64,
	op storage.StorageOperation,
) (uint64, error) {
	if length-1 > math.MaxUint64-offset {
		return 0, invalidGuardedRangeResponse(op, "guarded range request overflows")
	}
	requestedEnd := offset + (length - 1)
	if receipt.RequestedWindow == nil {
		return 0, invalidGuardedRangeResponse(op, "guarded range is missing its requested window")
	}
	if receipt.RequestedWindow.Start != offset || receipt.RequestedWindow.End != requestedEnd {
		return 0, invalidGuardedRangeResponse(op, "guarded range receipt does not match its request")
	}
	if receipt.ReturnedWindow == nil {
		return 0, invalidGuardedRangeResponse(op, "guarded range is missing its returned window")
	}
	expectedEnd := requestedEnd
	if receipt.TotalSize != nil {
		total := *receipt.TotalSize
		if total == 0 {
			return 0, invalidGuardedRangeResponse(op, "non-empty range has an empty total")
		}
		if offset >= total {
			return 0, invalidGuardedRangeResponse(op, "range starts at or beyond total size")
		}
		if total-1 < expectedEnd {
			expectedEnd = total - 1
		}
	}
	if receipt.ReturnedWindow.Start != offset || receipt.ReturnedWindow.End != expectedEnd {
		return 0, invalidGuardedRangeResponse(op, "guarded range returned window does not prove the requested bytes")
	}
	returnedLen, ok := receipt.ReturnedWindow.CheckedLen()
	if !ok {
		return 0, invalidGuardedRangeResponse(op, "guarded range returned window overflows")
	}
	return returnedLen, nil
}

type parsedLine struct {
	text   string
	start  uint64
	end    uint64
	ending *LineEnding
}

func lineBudget(op storage.StorageOperation, n int, options LineOptions) (InspectionBudget, error) {
	budget := DefaultInspectionBudget()
	budget.LineCount = n
	budget.ChunkSize = options.ChunkSize
	if options.ProbeSize <= 0 {
		budget.ProbeSize = 0
	} else {
		budget.ProbeSize = uint64(options.ProbeSize) // #nosec G115 -- options.ProbeSize > 0 verified above
	}
	if err := validateInspectionBudget(op, budget); err != nil {
		return InspectionBudget{}, err
	}
	return budget, nil
}

func selectedSize(
	ctx context.Context,
	provider storage.GuardedReadProvider,
	selection storage.GuardedReadSelection,
	ledger *inspectionLedger,
) (uint64, error) {
	if err := ledger.request(); err != nil {
		return 0, err
	}
	cctx, cancel, err := ledger.callCtx(ctx)
	if err != nil {
		return 0, err
	}
	receipt, err := provider.GuardedHead(cctx, selection)
	cancel()
	if err != nil {
		return 0, ledger.mapCallErr(ctx, err)
	}
	if err := ledger.checkPostCall(ctx); err != nil {
		return 0, err
	}
	if receipt.TotalSize == nil {
		op := ledger.operation
		return 0, storage.NewIOError(&op, errors.New("guarded source response is missing total size"))
	}
	return *receipt.TotalSize, nil
}

func lineProbe(
	ctx context.Context,
	provider storage.GuardedReadProvider,
	selection storage.GuardedReadSelection,
	size uint64,
	ledger *inspectionLedger,
) ([]byte, storage.SourceReceipt, error) {
	length := min(size, ledger.budget.ProbeSize)
	probe, receipt, err := guardedRangeBytes(ctx, provider, selection, 0, length, ledger)
	if err != nil {
		return nil, storage.SourceReceipt{}, err
	}
	if err := rejectBinaryPrefix(probe, ledger.provider, ledger.operation); err != nil {
		return nil, storage.SourceReceipt{}, err
	}
	return probe, receipt, nil
}

func encodingRejectedErr(provider storage.ProviderKind, op storage.StorageOperation) *storage.StorageError {
	p := provider
	return storage.NewInspectionError(&p, op, storage.InspectionEncodingRejected, nil, 0, 0)
}

func rejectBinaryPrefix(data []byte, provider storage.ProviderKind, op storage.StorageOperation) error {
	if startsWithUTF16BOM(data) || bytes.IndexByte(data, 0) >= 0 {
		return encodingRejectedErr(provider, op)
	}
	trimmed := stripUTF8BOM(data)
	for len(trimmed) > 0 {
		r, size := utf8.DecodeRune(trimmed)
		if r == utf8.RuneError && size == 1 {
			if isIncompleteTrailingUTF8(trimmed) {
				return nil
			}
			return encodingRejectedErr(provider, op)
		}
		trimmed = trimmed[size:]
	}
	return nil
}

func isIncompleteTrailingUTF8(tail []byte) bool {
	switch len(tail) {
	case 1:
		b0 := tail[0]
		return b0 >= 0xC2 && b0 <= 0xF4
	case 2:
		b0, b1 := tail[0], tail[1]
		switch {
		case b0 == 0xE0:
			return b1 >= 0xA0 && b1 <= 0xBF
		case b0 == 0xED:
			return b1 >= 0x80 && b1 <= 0x9F
		case (b0 >= 0xE1 && b0 <= 0xEC) || (b0 >= 0xEE && b0 <= 0xEF):
			return b1 >= 0x80 && b1 <= 0xBF
		case b0 == 0xF0:
			return b1 >= 0x90 && b1 <= 0xBF
		case b0 >= 0xF1 && b0 <= 0xF3:
			return b1 >= 0x80 && b1 <= 0xBF
		case b0 == 0xF4:
			return b1 >= 0x80 && b1 <= 0x8F
		default:
			return false
		}
	case 3:
		b0, b1, b2 := tail[0], tail[1], tail[2]
		if b0 < 0xF0 || b0 > 0xF4 || b2 < 0x80 || b2 > 0xBF {
			return false
		}
		return isIncompleteTrailingUTF8([]byte{b0, b1})
	default:
		return false
	}
}

func startsWithUTF16BOM(b []byte) bool {
	return bytes.HasPrefix(b, []byte{0xFF, 0xFE}) || bytes.HasPrefix(b, []byte{0xFE, 0xFF})
}

func stripUTF8BOM(b []byte) []byte {
	return bytes.TrimPrefix(b, []byte{0xEF, 0xBB, 0xBF})
}

func isCompressedKey(key string) bool {
	lower := strings.ToLower(key)
	for _, ext := range []string{".gz", ".zst", ".bz2", ".xz", ".lz4", ".br"} {
		if strings.HasSuffix(lower, ext) {
			return true
		}
	}
	return false
}

func receiptReachedEOF(receipt storage.SourceReceipt) bool {
	if receipt.TotalSize == nil || receipt.ReturnedWindow == nil {
		return false
	}
	end := receipt.ReturnedWindow.End
	if end == math.MaxUint64 {
		return false
	}
	return *receipt.TotalSize == end+1
}

// HeadLines returns the first n UTF-8 lines of key using DefaultLineOptions.
func HeadLines(ctx context.Context, provider storage.Provider, key string, n int) (LineResult, error) {
	return HeadLinesWithOptions(ctx, provider, key, n, DefaultLineOptions())
}

// HeadLinesWithOptions returns the first n UTF-8 lines of key under explicit LineOptions.
func HeadLinesWithOptions(
	ctx context.Context,
	provider storage.Provider,
	key string,
	n int,
	options LineOptions,
) (LineResult, error) {
	op := storage.OpHeadLines
	if provider == nil {
		return LineResult{}, storage.NewInvalidArgumentError(&op, "provider", "provider must not be nil")
	}
	budget, err := lineBudget(op, n, options)
	if err != nil {
		return LineResult{}, err
	}
	ledger, err := newInspectionLedger(provider.ProviderKind(), op, budget)
	if err != nil {
		return LineResult{}, err
	}
	guarded, err := storage.RequireGuardedReads(provider, op)
	if err != nil {
		return LineResult{}, err
	}
	selection, _, err := observeAndBind(ctx, guarded, key, ledger)
	if err != nil {
		return LineResult{}, err
	}
	size, err := selectedSize(ctx, guarded, selection, ledger)
	if err != nil {
		return LineResult{}, err
	}
	if size == 0 {
		return emptyLineResult(ReadStrategyForwardStream, 0), nil
	}
	probe, probeReceipt, err := lineProbe(ctx, guarded, selection, size, ledger)
	if err != nil {
		return LineResult{}, err
	}
	probeEOF := receiptReachedEOF(probeReceipt)
	probeLines, err := parseLinesUpTo(probe, 0, probeEOF, n, provider.ProviderKind(), op)
	if err != nil {
		return LineResult{}, err
	}
	if len(probeLines) == n || probeEOF {
		if err := applyLineOutputBudget(ledger, probeLines); err != nil {
			return LineResult{}, err
		}
		if err := ledger.checkPostCall(ctx); err != nil {
			return LineResult{}, err
		}
		return buildLineResult(probeLines, size, ReadStrategyForwardStream), nil
	}
	length := min(size, ledger.budget.PendingLineBytes, ledger.budget.PayloadBytes)
	data, receipt, err := guardedRangeBytes(ctx, guarded, selection, 0, length, ledger)
	if err != nil {
		return LineResult{}, err
	}
	if err := rejectBinaryPrefix(data, provider.ProviderKind(), op); err != nil {
		return LineResult{}, err
	}
	eof := receiptReachedEOF(receipt)
	selected, err := parseLinesUpTo(data, 0, eof, n, provider.ProviderKind(), op)
	if err != nil {
		return LineResult{}, err
	}
	if len(selected) < n && !eof {
		return LineResult{}, ledger.limitErr(storage.LimitPendingLineBytes, ledger.budget.PendingLineBytes, length)
	}
	if err := applyLineOutputBudget(ledger, selected); err != nil {
		return LineResult{}, err
	}
	if err := ledger.checkPostCall(ctx); err != nil {
		return LineResult{}, err
	}
	return buildLineResult(selected, size, ReadStrategyForwardStream), nil
}

// TailLines returns the final n UTF-8 lines of key using DefaultLineOptions.
func TailLines(ctx context.Context, provider storage.Provider, key string, n int) (LineResult, error) {
	return TailLinesWithOptions(ctx, provider, key, n, DefaultLineOptions())
}

// TailLinesWithOptions returns the final n UTF-8 lines of key under explicit LineOptions.
func TailLinesWithOptions(
	ctx context.Context,
	provider storage.Provider,
	key string,
	n int,
	options LineOptions,
) (LineResult, error) {
	op := storage.OpTailLines
	if provider == nil {
		return LineResult{}, storage.NewInvalidArgumentError(&op, "provider", "provider must not be nil")
	}
	if isCompressedKey(key) && !options.ForceStream {
		return LineResult{}, encodingRejectedErr(provider.ProviderKind(), op)
	}
	budget, err := lineBudget(op, n, options)
	if err != nil {
		return LineResult{}, err
	}
	ledger, err := newInspectionLedger(provider.ProviderKind(), op, budget)
	if err != nil {
		return LineResult{}, err
	}
	guarded, err := storage.RequireGuardedReads(provider, op)
	if err != nil {
		return LineResult{}, err
	}
	selection, _, err := observeAndBind(ctx, guarded, key, ledger)
	if err != nil {
		return LineResult{}, err
	}
	size, err := selectedSize(ctx, guarded, selection, ledger)
	if err != nil {
		return LineResult{}, err
	}
	if size == 0 {
		return emptyLineResult(ReadStrategyRangeBackward, 0), nil
	}
	if _, _, err := lineProbe(ctx, guarded, selection, size, ledger); err != nil {
		return LineResult{}, err
	}
	length := min(size, ledger.budget.PendingLineBytes, ledger.budget.PayloadBytes)
	start := uint64(0)
	if !options.ForceStream {
		start = size - length
	}
	var prevByte *byte
	if start > 0 {
		prev, _, err := guardedRangeBytes(ctx, guarded, selection, start-1, 1, ledger)
		if err != nil {
			return LineResult{}, err
		}
		if len(prev) > 0 {
			b := prev[0]
			prevByte = &b
		}
	}
	data, receipt, err := guardedRangeBytes(ctx, guarded, selection, start, length, ledger)
	if err != nil {
		return LineResult{}, err
	}
	aligned := 0
	if start > 0 {
		var firstByte *byte
		if len(data) > 0 {
			b := data[0]
			firstByte = &b
		}
		if pos, ok := firstFullLineStart(data, sliceStartsOnLineBoundary(prevByte, firstByte)); ok {
			aligned = pos
		} else {
			aligned = len(data)
		}
	}
	if err := rejectBinaryPrefix(data[aligned:], provider.ProviderKind(), op); err != nil {
		return LineResult{}, err
	}
	eof := receiptReachedEOF(receipt)
	if options.ForceStream && !eof {
		return LineResult{}, ledger.limitErr(storage.LimitPendingLineBytes, ledger.budget.PendingLineBytes, length)
	}
	selected, err := parseTailLinesBounded(data[aligned:], start+uint64(aligned), eof, n, provider.ProviderKind(), op) // #nosec G115 -- aligned >= 0
	if err != nil {
		return LineResult{}, err
	}
	if len(selected) < n && start != 0 {
		return LineResult{}, ledger.limitErr(storage.LimitPendingLineBytes, ledger.budget.PendingLineBytes, length)
	}
	if err := applyLineOutputBudget(ledger, selected); err != nil {
		return LineResult{}, err
	}
	if err := ledger.checkPostCall(ctx); err != nil {
		return LineResult{}, err
	}
	strategy := ReadStrategyRangeBackward
	if options.ForceStream {
		strategy = ReadStrategyForwardStream
	}
	return buildLineResult(selected, size, strategy), nil
}

// MidLines returns n UTF-8 lines starting from the aligned midpoint of key using DefaultLineOptions.
func MidLines(ctx context.Context, provider storage.Provider, key string, n int) (LineResult, error) {
	return MidLinesWithOptions(ctx, provider, key, n, DefaultLineOptions())
}

// MidLinesWithOptions returns n UTF-8 lines starting from the aligned midpoint of key under explicit LineOptions.
func MidLinesWithOptions(
	ctx context.Context,
	provider storage.Provider,
	key string,
	n int,
	options LineOptions,
) (LineResult, error) {
	op := storage.OpMidLines
	if provider == nil {
		return LineResult{}, storage.NewInvalidArgumentError(&op, "provider", "provider must not be nil")
	}
	if isCompressedKey(key) && !options.ForceStream {
		return LineResult{}, encodingRejectedErr(provider.ProviderKind(), op)
	}
	budget, err := lineBudget(op, n, options)
	if err != nil {
		return LineResult{}, err
	}
	ledger, err := newInspectionLedger(provider.ProviderKind(), op, budget)
	if err != nil {
		return LineResult{}, err
	}
	guarded, err := storage.RequireGuardedReads(provider, op)
	if err != nil {
		return LineResult{}, err
	}
	selection, _, err := observeAndBind(ctx, guarded, key, ledger)
	if err != nil {
		return LineResult{}, err
	}
	size, err := selectedSize(ctx, guarded, selection, ledger)
	if err != nil {
		return LineResult{}, err
	}
	if size == 0 {
		return emptyLineResult(ReadStrategyRangeMidpoint, 0), nil
	}
	if _, _, err := lineProbe(ctx, guarded, selection, size, ledger); err != nil {
		return LineResult{}, err
	}
	length := min(size, ledger.budget.PendingLineBytes, ledger.budget.PayloadBytes)
	midpoint := size / 2
	start := uint64(0)
	if !options.ForceStream && midpoint > length/2 {
		start = midpoint - (length / 2)
	}
	requested := length
	if !options.ForceStream {
		requested = min(length, size-start)
	}
	data, receipt, err := guardedRangeBytes(ctx, guarded, selection, start, requested, ledger)
	if err != nil {
		return LineResult{}, err
	}
	eof := receiptReachedEOF(receipt)
	if options.ForceStream && !eof {
		return LineResult{}, ledger.limitErr(storage.LimitPendingLineBytes, ledger.budget.PendingLineBytes, requested)
	}
	midInSlice := midpoint - start
	if options.ForceStream {
		midInSlice = midpoint
	}
	aligned := len(data)
	if pos, ok := midpointAlignment(data, midInSlice); ok {
		aligned = pos
	} else if eof && start == 0 {
		aligned = 0
	}
	if err := rejectBinaryPrefix(data[aligned:], provider.ProviderKind(), op); err != nil {
		return LineResult{}, err
	}
	selected, err := parseLinesUpTo(data[aligned:], start+uint64(aligned), eof, n, provider.ProviderKind(), op) // #nosec G115 -- aligned >= 0
	if err != nil {
		return LineResult{}, err
	}
	if len(selected) < n && !eof {
		return LineResult{}, ledger.limitErr(storage.LimitPendingLineBytes, ledger.budget.PendingLineBytes, requested)
	}
	if err := applyLineOutputBudget(ledger, selected); err != nil {
		return LineResult{}, err
	}
	if err := ledger.checkPostCall(ctx); err != nil {
		return LineResult{}, err
	}
	strategy := ReadStrategyRangeMidpoint
	if options.ForceStream {
		strategy = ReadStrategyForwardStream
	}
	return buildLineResult(selected, size, strategy), nil
}

// CountLines counts logical UTF-8 lines in key within DefaultInspectionBudget.
func CountLines(ctx context.Context, provider storage.Provider, key string) (uint64, error) {
	op := storage.OpCountLines
	if provider == nil {
		return 0, storage.NewInvalidArgumentError(&op, "provider", "provider must not be nil")
	}
	budget := DefaultInspectionBudget()
	ledger, err := newInspectionLedger(provider.ProviderKind(), op, budget)
	if err != nil {
		return 0, err
	}
	guarded, err := storage.RequireGuardedReads(provider, op)
	if err != nil {
		return 0, err
	}
	selection, _, err := observeAndBind(ctx, guarded, key, ledger)
	if err != nil {
		return 0, err
	}
	size, err := selectedSize(ctx, guarded, selection, ledger)
	if err != nil {
		return 0, err
	}
	if size == 0 {
		return 0, nil
	}
	if size > ledger.budget.PayloadBytes {
		return 0, ledger.limitErr(storage.LimitPayloadBytes, ledger.budget.PayloadBytes, ledger.payloadBytes)
	}
	if size > ledger.budget.PendingLineBytes {
		return 0, ledger.limitErr(storage.LimitPendingLineBytes, ledger.budget.PendingLineBytes, ledger.payloadBytes)
	}
	if _, _, err := lineProbe(ctx, guarded, selection, size, ledger); err != nil {
		return 0, err
	}
	data, receipt, err := guardedRangeBytes(ctx, guarded, selection, 0, size, ledger)
	if err != nil {
		return 0, err
	}
	if receipt.TotalSize == nil || *receipt.TotalSize != size || !receiptReachedEOF(receipt) {
		return 0, ledger.limitErr(storage.LimitPayloadBytes, ledger.budget.PayloadBytes, size)
	}
	if err := rejectBinaryPrefix(data, provider.ProviderKind(), op); err != nil {
		return 0, err
	}
	cnt, err := countLinesBounded(data, provider.ProviderKind(), op)
	if err != nil {
		return 0, err
	}
	if err := ledger.checkPostCall(ctx); err != nil {
		return 0, err
	}
	return cnt, nil
}

func applyLineOutputBudget(ledger *inspectionLedger, lines []parsedLine) error {
	var total uint64
	for _, line := range lines {
		n := uint64(len(line.text))
		if n > math.MaxUint64-total {
			return ledger.limitErr(storage.LimitOutputBytes, ledger.budget.OutputBytes, math.MaxUint64)
		}
		total += n
	}
	return ledger.admitOutput(total)
}

func emptyLineResult(strategy ReadStrategy, totalSize uint64) LineResult {
	return LineResult{
		Lines:           []string{},
		ByteOffsetStart: 0,
		ByteOffsetEnd:   0,
		TotalSize:       totalSize,
		Strategy:        strategy,
		LineEnding:      LineEndingUnknown,
	}
}

func buildLineResult(lines []parsedLine, totalSize uint64, strategy ReadStrategy) LineResult {
	if len(lines) == 0 {
		return emptyLineResult(strategy, totalSize)
	}
	start := lines[0].start
	end := lines[len(lines)-1].end
	seen := map[LineEnding]struct{}{}
	out := make([]string, len(lines))
	for i, line := range lines {
		out[i] = line.text
		if line.ending != nil {
			seen[*line.ending] = struct{}{}
		}
	}
	ending := aggregateLineEndings(seen)
	return LineResult{
		Lines:           out,
		ByteOffsetStart: start,
		ByteOffsetEnd:   end,
		TotalSize:       totalSize,
		Strategy:        strategy,
		LineEnding:      ending,
	}
}

func aggregateLineEndings(seen map[LineEnding]struct{}) LineEnding {
	if len(seen) == 0 {
		return LineEndingUnknown
	}
	if len(seen) == 1 {
		for k := range seen {
			return k
		}
	}
	return LineEndingMixed
}

func firstFullLineStart(data []byte, boundaryBeforeStart bool) (int, bool) {
	if boundaryBeforeStart {
		return 0, true
	}
	return nextLineBoundary(data, 0)
}

func sliceStartsOnLineBoundary(prevByte, firstByte *byte) bool {
	if prevByte == nil || *prevByte == '\n' {
		return true
	}
	if *prevByte == '\r' && (firstByte == nil || *firstByte != '\n') {
		return true
	}
	return false
}

func midpointAlignment(data []byte, midInSlice uint64) (int, bool) {
	if midInSlice >= uint64(len(data)) {
		return 0, false
	}
	mid := int(midInSlice) // #nosec G115 -- guarded by len(data) above
	switch data[mid] {
	case '\n':
		return mid + 1, true
	case '\r':
		if mid+1 < len(data) && data[mid+1] == '\n' {
			return mid + 2, true
		}
		return mid + 1, true
	default:
		return nextLineBoundary(data, mid)
	}
}

func nextLineBoundary(data []byte, start int) (int, bool) {
	for idx := start; idx < len(data); idx++ {
		switch data[idx] {
		case '\n':
			return idx + 1, true
		case '\r':
			if idx+1 < len(data) && data[idx+1] == '\n' {
				return idx + 2, true
			}
			return idx + 1, true
		}
	}
	return 0, false
}

func parseLinesUpTo(
	data []byte,
	baseOffset uint64,
	includeTrailing bool,
	maximum int,
	provider storage.ProviderKind,
	op storage.StorageOperation,
) ([]parsedLine, error) {
	capHint := min(maximum, 64)
	lines := make([]parsedLine, 0, capHint)
	cursor := 0
	for cursor < len(data) && len(lines) < maximum {
		line, consumed, ok, err := extractFirstCompleteLine(data[cursor:], baseOffset+uint64(cursor), provider, op, false) // #nosec G115 -- cursor >= 0
		if err != nil {
			return nil, err
		}
		if !ok {
			break
		}
		cursor += consumed
		lines = append(lines, line)
	}
	if includeTrailing && len(lines) < maximum && cursor < len(data) {
		line, consumed, ok, err := extractFirstCompleteLine(data[cursor:], baseOffset+uint64(cursor), provider, op, true) // #nosec G115 -- cursor >= 0
		if err != nil {
			return nil, err
		}
		if ok {
			cursor += consumed
			lines = append(lines, line)
		}
	}
	if includeTrailing && len(lines) < maximum && cursor < len(data) {
		tail := data[cursor:]
		if !utf8.Valid(tail) {
			return nil, encodingRejectedErr(provider, op)
		}
		lines = append(lines, parsedLine{
			text:   string(tail),
			start:  baseOffset + uint64(cursor),    // #nosec G115 -- cursor >= 0
			end:    baseOffset + uint64(len(data)), // #nosec G115 -- len >= 0
			ending: nil,
		})
	}
	return lines, nil
}

func parseTailLinesBounded(
	data []byte,
	baseOffset uint64,
	includeTrailing bool,
	maximum int,
	provider storage.ProviderKind,
	op storage.StorageOperation,
) ([]parsedLine, error) {
	ring := make([]parsedLine, maximum)
	head := 0
	size := 0
	push := func(line parsedLine) {
		if size < maximum {
			ring[(head+size)%maximum] = line
			size++
		} else {
			ring[head] = line
			head = (head + 1) % maximum
		}
	}

	cursor := 0
	for cursor < len(data) {
		line, consumed, ok, err := extractFirstCompleteLine(data[cursor:], baseOffset+uint64(cursor), provider, op, false) // #nosec G115 -- cursor >= 0
		if err != nil {
			return nil, err
		}
		if !ok {
			break
		}
		cursor += consumed
		push(line)
	}
	if includeTrailing && cursor < len(data) {
		line, consumed, ok, err := extractFirstCompleteLine(data[cursor:], baseOffset+uint64(cursor), provider, op, true) // #nosec G115 -- cursor >= 0
		if err != nil {
			return nil, err
		}
		if ok {
			cursor += consumed
			push(line)
		}
	}
	if includeTrailing && cursor < len(data) {
		tail := data[cursor:]
		if !utf8.Valid(tail) {
			return nil, encodingRejectedErr(provider, op)
		}
		push(parsedLine{
			text:   string(tail),
			start:  baseOffset + uint64(cursor),    // #nosec G115 -- cursor >= 0
			end:    baseOffset + uint64(len(data)), // #nosec G115 -- len >= 0
			ending: nil,
		})
	}

	out := make([]parsedLine, size)
	for i := range size {
		out[i] = ring[(head+i)%maximum]
	}
	return out, nil
}

func countLinesBounded(data []byte, provider storage.ProviderKind, op storage.StorageOperation) (uint64, error) {
	cursor := 0
	var count uint64
	for cursor < len(data) {
		consumed, ok, err := completeLineConsumed(data[cursor:], false, provider, op)
		if err != nil {
			return 0, err
		}
		if !ok {
			break
		}
		cursor += consumed
		count++
	}
	if cursor < len(data) {
		if !utf8.Valid(data[cursor:]) {
			return 0, encodingRejectedErr(provider, op)
		}
		count++
	}
	return count, nil
}

func completeLineConsumed(
	data []byte,
	eof bool,
	provider storage.ProviderKind,
	op storage.StorageOperation,
) (int, bool, error) {
	for idx, b := range data {
		var consumed int
		switch {
		case b == '\n':
			consumed = idx + 1
		case b == '\r' && idx+1 < len(data) && data[idx+1] == '\n':
			consumed = idx + 2
		case b == '\r' && (idx+1 < len(data) || eof):
			consumed = idx + 1
		case b == '\r':
			return 0, false, nil
		default:
			continue
		}
		if !utf8.Valid(data[:idx]) {
			return 0, false, encodingRejectedErr(provider, op)
		}
		return consumed, true, nil
	}
	return 0, false, nil
}

func extractFirstCompleteLine(
	data []byte,
	baseOffset uint64,
	provider storage.ProviderKind,
	op storage.StorageOperation,
	eof bool,
) (parsedLine, int, bool, error) {
	for idx := 0; idx < len(data); idx++ {
		switch data[idx] {
		case '\n':
			if !utf8.Valid(data[:idx]) {
				return parsedLine{}, 0, false, encodingRejectedErr(provider, op)
			}
			endKind := LineEndingLF
			return parsedLine{
				text:   string(data[:idx]),
				start:  baseOffset,
				end:    baseOffset + uint64(idx) + 1, // #nosec G115 -- idx >= 0
				ending: &endKind,
			}, idx + 1, true, nil
		case '\r':
			if idx+1 == len(data) && !eof {
				return parsedLine{}, 0, false, nil
			}
			endKind := LineEndingCR
			consumed := 1
			if idx+1 < len(data) && data[idx+1] == '\n' {
				endKind = LineEndingCRLF
				consumed = 2
			}
			if !utf8.Valid(data[:idx]) {
				return parsedLine{}, 0, false, encodingRejectedErr(provider, op)
			}
			return parsedLine{
				text:   string(data[:idx]),
				start:  baseOffset,
				end:    baseOffset + uint64(idx) + uint64(consumed), // #nosec G115 -- non-negative
				ending: &endKind,
			}, idx + consumed, true, nil
		}
	}
	return parsedLine{}, 0, false, nil
}
