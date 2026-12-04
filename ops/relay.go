// SPDX-License-Identifier: MIT OR Apache-2.0

package ops

import (
	"errors"
	"fmt"
	"io"
	"math"
	"time"

	"github.com/3leaps/storageprims/storage"
)

// MaxRelayBufferBytes is the maximum caller buffer size accepted by NewTransferBudget.
const MaxRelayBufferBytes = 1_048_576

// MetadataPolicy specifies which metadata fields from a selected ReadResponse
// are preserved onto the destination write (DDR-0011).
type MetadataPolicy string

const (
	MetadataPolicyNone                       MetadataPolicy = "none"
	MetadataPolicyContentTypeOnly            MetadataPolicy = "content_type_only"
	MetadataPolicyContentTypeAndUserMetadata MetadataPolicy = "content_type_and_user_metadata"
)

// IsValid reports whether m is an explicit MetadataPolicy variant.
func (m MetadataPolicy) IsValid() bool {
	switch m {
	case MetadataPolicyNone, MetadataPolicyContentTypeOnly, MetadataPolicyContentTypeAndUserMetadata:
		return true
	default:
		return false
	}
}

func (m MetadataPolicy) String() string {
	switch m {
	case MetadataPolicyNone:
		return "None"
	case MetadataPolicyContentTypeOnly:
		return "ContentTypeOnly"
	case MetadataPolicyContentTypeAndUserMetadata:
		return "ContentTypeAndUserMetadata"
	default:
		return "Invalid"
	}
}

func (m MetadataPolicy) GoString() string {
	return "ops.MetadataPolicy(" + m.String() + ")"
}

// TransferBudget bounds payload length, caller stream buffer, and wall-clock
// timeout for a single RelayCopy invocation (DDR-0011).
type TransferBudget struct {
	maxPayloadBytes uint64
	bufferBytes     int
	timeout         time.Duration
	valid           bool
}

// NewTransferBudget validates and constructs an explicit TransferBudget.
// maxPayloadBytes must be in 0..=math.MaxUint64-1 (reserving 1 byte for excess
// lookahead accounting), bufferBytes in 1..=1_048_576, and timeout strictly positive.
func NewTransferBudget(maxPayloadBytes uint64, bufferBytes int, timeout time.Duration) (TransferBudget, error) {
	if maxPayloadBytes == math.MaxUint64 ||
		bufferBytes < 1 ||
		bufferBytes > MaxRelayBufferBytes ||
		timeout <= 0 ||
		timeout > time.Duration(math.MaxInt64/2) {
		op := storage.OpCopy
		return TransferBudget{}, storage.NewInvalidArgumentError(
			&op,
			"transfer_budget",
			"requires representable payload plus lookahead, buffer 1..=1048576, and finite positive timeout",
		)
	}
	return TransferBudget{
		maxPayloadBytes: maxPayloadBytes,
		bufferBytes:     bufferBytes,
		timeout:         timeout,
		valid:           true,
	}, nil
}

func (b TransferBudget) MaxPayloadBytes() uint64 { return b.maxPayloadBytes }
func (b TransferBudget) BufferBytes() int        { return b.bufferBytes }
func (b TransferBudget) Timeout() time.Duration  { return b.timeout }

func (b TransferBudget) isUsable() bool {
	return b.valid &&
		b.maxPayloadBytes < math.MaxUint64 &&
		b.bufferBytes >= 1 &&
		b.bufferBytes <= MaxRelayBufferBytes &&
		b.timeout > 0 &&
		b.timeout <= time.Duration(math.MaxInt64/2)
}

func (b TransferBudget) String() string {
	return fmt.Sprintf(
		"TransferBudget{max_payload_bytes:%d, buffer_bytes:%d, timeout:%s}",
		b.maxPayloadBytes,
		b.bufferBytes,
		b.timeout,
	)
}

func (b TransferBudget) GoString() string { return b.String() }

// RelayRequest specifies one bounded whole-object transfer from a selected
// source read to an admitted destination write (DDR-0011).
// Formatting omits source, destination, and precondition values.
type RelayRequest struct {
	source       storage.ReadRequest
	destination  string
	precondition storage.PutPrecondition
	metadata     MetadataPolicy
	budget       TransferBudget
	mode         storage.WriteMode
}

// NewRelayRequest constructs a RelayRequest defaulting WriteMode to WriteModeSinglePart.
func NewRelayRequest(
	source storage.ReadRequest,
	destination string,
	precondition storage.PutPrecondition,
	metadata MetadataPolicy,
	budget TransferBudget,
) RelayRequest {
	return RelayRequest{
		source:       source,
		destination:  destination,
		precondition: precondition,
		metadata:     metadata,
		budget:       budget,
		mode:         storage.WriteModeSinglePart,
	}
}

func (r RelayRequest) Source() storage.ReadRequest           { return r.source }
func (r RelayRequest) Destination() string                   { return r.destination }
func (r RelayRequest) Precondition() storage.PutPrecondition { return r.precondition }
func (r RelayRequest) Metadata() MetadataPolicy              { return r.metadata }
func (r RelayRequest) Budget() TransferBudget                { return r.budget }
func (r RelayRequest) WriteMode() storage.WriteMode          { return r.mode }

// WithWriteMode returns a copy of r with the requested WriteMode.
func (r RelayRequest) WithWriteMode(mode storage.WriteMode) RelayRequest {
	r.mode = mode
	return r
}

func (r RelayRequest) String() string {
	return fmt.Sprintf(
		"RelayRequest{metadata:%s, budget:%s, mode:%q}",
		r.metadata.String(),
		r.budget.String(),
		r.mode,
	)
}

func (r RelayRequest) GoString() string { return r.String() }

// TransferFailureKind classifies a RelayCopy failure stage or condition.
type TransferFailureKind string

const (
	FailureInvalidRequest                  TransferFailureKind = "invalid_request"
	FailureSourceExtensionUnavailable      TransferFailureKind = "source_extension_unavailable"
	FailureDestinationExtensionUnavailable TransferFailureKind = "destination_extension_unavailable"
	FailureAdmission                       TransferFailureKind = "admission"
	FailureSourceOpen                      TransferFailureKind = "source_open"
	FailureSourceBody                      TransferFailureKind = "source_body"
	FailureLengthMismatch                  TransferFailureKind = "length_mismatch"
	FailureDestination                     TransferFailureKind = "destination"
	FailureCancelled                       TransferFailureKind = "cancelled"
	FailureDeadline                        TransferFailureKind = "deadline"
)

func (k TransferFailureKind) String() string { return string(k) }

// TransferReceipt carries verified terminal evidence for a completed RelayCopy.
// Formatting omits source and destination paths, validators, and ETags.
type TransferReceipt struct {
	source      storage.SourceReceipt
	enforcement storage.ReadEnforcement
	destination storage.PutResult
	consumed    uint64
	delivered   uint64
	metadata    MetadataPolicy
	mode        storage.WriteMode
}

func (r *TransferReceipt) Source() storage.SourceReceipt {
	if r == nil {
		return storage.SourceReceipt{}
	}
	return cloneSourceReceipt(r.source)
}

func (r *TransferReceipt) Enforcement() storage.ReadEnforcement {
	if r == nil {
		return ""
	}
	return r.enforcement
}

func (r *TransferReceipt) Destination() storage.PutResult {
	if r == nil {
		return storage.PutResult{}
	}
	return clonePutResult(r.destination)
}

func (r *TransferReceipt) SourceBytesConsumed() uint64 {
	if r == nil {
		return 0
	}
	return r.consumed
}

func (r *TransferReceipt) DestinationBytesHandedOff() uint64 {
	if r == nil {
		return 0
	}
	return r.delivered
}

func (r *TransferReceipt) Metadata() MetadataPolicy {
	if r == nil {
		return ""
	}
	return r.metadata
}

func (r *TransferReceipt) WriteMode() storage.WriteMode {
	if r == nil {
		return ""
	}
	return r.mode
}

func (r *TransferReceipt) Strategy() storage.CopyStrategy {
	return storage.CopyStrategyRelay
}

func (r *TransferReceipt) String() string {
	if r == nil {
		return "<nil>"
	}
	return fmt.Sprintf(
		"TransferReceipt{enforcement:%q, consumed:%d, delivered:%d, metadata:%s, mode:%q}",
		r.enforcement,
		r.consumed,
		r.delivered,
		r.metadata.String(),
		r.mode,
	)
}

func (r *TransferReceipt) GoString() string { return r.String() }

// TransferFailure pairs typed failure stage/kind, 4-state CommitKnowledge,
// optional opened SourceReceipt, byte counters, and optional *storage.ExtensionError cause.
// Formatting never emits source/destination paths or cause detail strings.
type TransferFailure struct {
	kind      TransferFailureKind
	commit    storage.CommitKnowledge
	source    *storage.SourceReceipt
	consumed  uint64
	delivered uint64
	cause     *storage.ExtensionError
}

func newTransferFailure(
	kind TransferFailureKind,
	commit storage.CommitKnowledge,
	source *storage.SourceReceipt,
	consumed, delivered uint64,
	cause *storage.ExtensionError,
) *TransferFailure {
	var srcCopy *storage.SourceReceipt
	if source != nil {
		c := cloneSourceReceipt(*source)
		srcCopy = &c
	}
	return &TransferFailure{
		kind:      kind,
		commit:    commit,
		source:    srcCopy,
		consumed:  consumed,
		delivered: delivered,
		cause:     cause,
	}
}

func (f *TransferFailure) Kind() TransferFailureKind {
	if f == nil {
		return ""
	}
	return f.kind
}

func (f *TransferFailure) Commit() storage.CommitKnowledge {
	if f == nil {
		return storage.CommitUnknown
	}
	return f.commit
}

func (f *TransferFailure) Source() (storage.SourceReceipt, bool) {
	if f == nil || f.source == nil {
		return storage.SourceReceipt{}, false
	}
	return cloneSourceReceipt(*f.source), true
}

func (f *TransferFailure) SourceBytesConsumed() uint64 {
	if f == nil {
		return 0
	}
	return f.consumed
}

func (f *TransferFailure) DestinationBytesHandedOff() uint64 {
	if f == nil {
		return 0
	}
	return f.delivered
}

func (f *TransferFailure) Cause() *storage.ExtensionError {
	if f == nil {
		return nil
	}
	return f.cause
}

func (f *TransferFailure) Unwrap() error {
	if f == nil || f.cause == nil {
		return nil
	}
	return f.cause
}

func (f *TransferFailure) Error() string {
	if f == nil {
		return "<nil>"
	}
	return fmt.Sprintf("relay %s (%s)", f.kind, f.commit.String())
}

func (f *TransferFailure) String() string { return f.Error() }

func (f *TransferFailure) GoString() string {
	if f == nil {
		return "(*ops.TransferFailure)(nil)"
	}
	return fmt.Sprintf(
		"ops.TransferFailure{kind:%q, commit:%q, consumed:%d, delivered:%d}",
		f.kind,
		f.commit.String(),
		f.consumed,
		f.delivered,
	)
}

func stoppedControl(control storage.OperationControl) (TransferFailureKind, bool) {
	if control.Cancellation().IsCancelled() {
		return FailureCancelled, true
	}
	if control.Deadline().IsZero() || !time.Now().Before(control.Deadline()) {
		return FailureDeadline, true
	}
	return "", false
}

// RelayCopy executes a bounded one-object relay between source and destination
// using ReadResponseProvider and AdmittedPutProvider without downgrading to
// unguarded or unadmitted calls (DDR-0011).
func RelayCopy(
	source storage.Provider,
	destination storage.Provider,
	request RelayRequest,
	cancellation storage.Cancellation,
) (*TransferReceipt, *TransferFailure) {
	progress := &relayProgress{}

	if !request.budget.isUsable() {
		return nil, newTransferFailure(FailureInvalidRequest, storage.CommitNotStarted, nil, 0, 0, nil)
	}

	deadline := time.Now().Add(request.budget.timeout)
	control := storage.NewOperationControl(deadline, cancellation)

	if kind, ok := stoppedControl(control); ok {
		return nil, newTransferFailure(kind, storage.CommitNotStarted, nil, 0, 0, nil)
	}

	if request.destination == "" || source == nil || destination == nil {
		return nil, newTransferFailure(FailureInvalidRequest, storage.CommitNotStarted, nil, 0, 0, nil)
	}

	reader := source.ReadResponses()
	if reader == nil {
		return nil, newTransferFailure(FailureSourceExtensionUnavailable, storage.CommitNotStarted, nil, 0, 0, nil)
	}

	writer := destination.AdmittedPuts()
	if writer == nil {
		return nil, newTransferFailure(FailureDestinationExtensionUnavailable, storage.CommitNotStarted, nil, 0, 0, nil)
	}

	readSupport := reader.ReadSupport()
	putSupport := writer.PutSupport()

	readable := false
	switch request.source.Kind() {
	case storage.ReadRequestCurrent:
		key, ok := request.source.CurrentKey()
		readable = ok && key != "" && readSupport.Current()
	case storage.ReadRequestGuarded:
		sel, ok := request.source.Guarded()
		if ok {
			switch sel.Selector().Kind() {
			case storage.SelectorNativeVersion:
				readable = readSupport.NativeVersion()
			case storage.SelectorValidatorMatch:
				readable = readSupport.ValidatorMatch()
			}
		}
	}

	predicateSupported := false
	switch request.precondition.Mode() {
	case storage.PreconditionModeNone:
		predicateSupported = putSupport.Unconditional()
	case storage.PreconditionModeMustNotExist:
		predicateSupported = putSupport.CreateOnly()
	case storage.PreconditionModeMatch:
		predicateSupported = putSupport.ValidatorMatch()
	}

	policySupported := false
	switch request.metadata {
	case MetadataPolicyNone:
		policySupported = true
	case MetadataPolicyContentTypeOnly:
		policySupported = putSupport.ContentType()
	case MetadataPolicyContentTypeAndUserMetadata:
		policySupported = putSupport.ContentType() && putSupport.UserMetadata()
	}

	if !readable {
		return nil, newTransferFailure(
			FailureAdmission,
			storage.CommitNotStarted,
			nil,
			0,
			0,
			storage.NewExtensionError(storage.ExtErrUnsupportedReadSelection, nil),
		)
	}
	if putSupport.Mode() != request.mode {
		return nil, newTransferFailure(
			FailureAdmission,
			storage.CommitNotStarted,
			nil,
			0,
			0,
			storage.NewExtensionError(storage.ExtErrUnsupportedWriteMode, nil),
		)
	}
	if !predicateSupported {
		return nil, newTransferFailure(
			FailureAdmission,
			storage.CommitNotStarted,
			nil,
			0,
			0,
			storage.NewExtensionError(storage.ExtErrUnsupportedPredicate, nil),
		)
	}
	if !policySupported {
		return nil, newTransferFailure(
			FailureAdmission,
			storage.CommitNotStarted,
			nil,
			0,
			0,
			storage.NewExtensionError(storage.ExtErrUnsupportedMetadata, nil),
		)
	}

	if kind, ok := stoppedControl(control); ok {
		return nil, newTransferFailure(kind, storage.CommitNotStarted, nil, 0, 0, nil)
	}

	response, openErr := reader.ReadResponse(request.source, control)
	if openErr != nil {
		kind := FailureSourceOpen
		if sKind, ok := stoppedControl(control); ok {
			kind = sKind
		}
		return nil, newTransferFailure(kind, storage.CommitNotStarted, nil, 0, 0, openErr)
	}
	if response == nil || response.Reader() == nil {
		return nil, newTransferFailure(
			FailureSourceOpen,
			storage.CommitNotStarted,
			nil,
			0,
			0,
			storage.NewExtensionError(storage.ExtErrProvider, nil),
		)
	}

	body, receipt, enforcement, metadata := response.IntoParts()
	defer func() { _ = body.Close() }()

	if kind, ok := stoppedControl(control); ok {
		return nil, newTransferFailure(kind, storage.CommitNotStarted, &receipt, 0, 0, nil)
	}

	if receipt.TotalSize == nil {
		return nil, newTransferFailure(
			FailureAdmission,
			storage.CommitNotStarted,
			&receipt,
			0,
			0,
			storage.NewExtensionError(storage.ExtErrLengthRequired, nil),
		)
	}
	length := *receipt.TotalSize

	if length > request.budget.maxPayloadBytes || length > putSupport.MaxContentLength() {
		return nil, newTransferFailure(
			FailureAdmission,
			storage.CommitNotStarted,
			&receipt,
			0,
			0,
			storage.NewExtensionError(storage.ExtErrLengthLimit, nil),
		)
	}

	lenCopy := length
	options := storage.PutOptions{
		ContentLength: &lenCopy,
		Precondition:  request.precondition,
	}

	if request.metadata != MetadataPolicyNone {
		ct, ok := metadata.ContentType().Value()
		if !ok {
			return nil, newTransferFailure(
				FailureAdmission,
				storage.CommitNotStarted,
				&receipt,
				0,
				0,
				storage.NewExtensionError(storage.ExtErrUnsupportedMetadata, nil),
			)
		}
		options.ContentType = ct
	}

	if request.metadata == MetadataPolicyContentTypeAndUserMetadata {
		umd, ok := metadata.UserMetadata().Value()
		if !ok {
			return nil, newTransferFailure(
				FailureAdmission,
				storage.CommitNotStarted,
				&receipt,
				0,
				0,
				storage.NewExtensionError(storage.ExtErrUnsupportedMetadata, nil),
			)
		}
		options.Metadata = umd
	}

	if kind, ok := stoppedControl(control); ok {
		return nil, newTransferFailure(kind, storage.CommitNotStarted, &receipt, 0, 0, nil)
	}

	prepared, admitErr := writer.AdmitPut(request.destination, options, request.mode)
	if admitErr != nil {
		kind := FailureAdmission
		if sKind, ok := stoppedControl(control); ok {
			kind = sKind
		}
		return nil, newTransferFailure(kind, storage.CommitNotStarted, &receipt, 0, 0, admitErr)
	}
	if prepared == nil {
		return nil, newTransferFailure(
			FailureAdmission,
			storage.CommitNotStarted,
			&receipt,
			0,
			0,
			storage.NewExtensionError(storage.ExtErrProvider, nil),
		)
	}

	if kind, ok := stoppedControl(control); ok {
		return nil, newTransferFailure(kind, storage.CommitNotStarted, &receipt, 0, 0, nil)
	}

	validating := newValidatingReader(body, length, request.budget.bufferBytes, progress, control)

	if length == 0 {
		var probe [1]byte
		_, err := validating.Read(probe[:])
		if err != nil && !errors.Is(err, io.EOF) {
			consumed, delivered, _, fk := progress.snapshot()
			kind := FailureSourceBody
			if fk != nil {
				kind = *fk
			}
			if sKind, ok := stoppedControl(control); ok {
				kind = sKind
			}
			return nil, newTransferFailure(kind, storage.CommitNotStarted, &receipt, consumed, delivered, nil)
		}
	}

	if kind, ok := stoppedControl(control); ok {
		consumed, delivered, _, _ := progress.snapshot()
		return nil, newTransferFailure(kind, storage.CommitNotStarted, &receipt, consumed, delivered, nil)
	}

	putResult, putFailure := prepared.Execute(validating, control)
	consumed, delivered, validated, readerFailure := progress.snapshot()

	if putFailure == nil {
		if kind, ok := stoppedControl(control); ok {
			return nil, newTransferFailure(kind, storage.CommitCommitted, &receipt, consumed, delivered, nil)
		}
		if !validated || delivered != length || readerFailure != nil {
			kind := FailureLengthMismatch
			if readerFailure != nil {
				kind = *readerFailure
			}
			return nil, newTransferFailure(kind, storage.CommitCommitted, &receipt, consumed, delivered, nil)
		}
		return &TransferReceipt{
			source:      cloneSourceReceipt(receipt),
			enforcement: enforcement,
			destination: clonePutResult(putResult),
			consumed:    consumed,
			delivered:   delivered,
			metadata:    request.metadata,
			mode:        request.mode,
		}, nil
	}

	commit, cause := putFailure.IntoParts()
	kind := FailureDestination
	if readerFailure != nil {
		kind = *readerFailure
	}
	if sKind, ok := stoppedControl(control); ok {
		kind = sKind
	}
	return nil, newTransferFailure(kind, commit, &receipt, consumed, delivered, cause)
}

func cloneSourceReceipt(r storage.SourceReceipt) storage.SourceReceipt {
	out := storage.SourceReceipt{Path: r.Path}
	if r.NativeVersion != nil {
		v := *r.NativeVersion
		out.NativeVersion = &v
	}
	if r.Validator != nil {
		v := *r.Validator
		out.Validator = &v
	}
	if r.TotalSize != nil {
		v := *r.TotalSize
		out.TotalSize = &v
	}
	if r.RequestedWindow != nil {
		w := *r.RequestedWindow
		out.RequestedWindow = &w
	}
	if r.ReturnedWindow != nil {
		w := *r.ReturnedWindow
		out.ReturnedWindow = &w
	}
	return out
}

func clonePutResult(r storage.PutResult) storage.PutResult {
	out := storage.PutResult{Path: r.Path}
	if r.ETag != nil {
		v := *r.ETag
		out.ETag = &v
	}
	if r.Size != nil {
		v := *r.Size
		out.Size = &v
	}
	return out
}
