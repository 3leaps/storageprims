// SPDX-License-Identifier: MIT OR Apache-2.0

package storage

import (
	"errors"
	"fmt"
	"time"
)

// ProviderKind identifies a storage backend family.
type ProviderKind string

const (
	ProviderS3        ProviderKind = "s3"
	ProviderGCS       ProviderKind = "gcs"
	ProviderAzureBlob ProviderKind = "azure_blob"
	ProviderLocal     ProviderKind = "local"
)

func (p ProviderKind) String() string { return string(p) }

// IsValid reports whether p is a canonical ProviderKind variant.
func (p ProviderKind) IsValid() bool {
	switch p {
	case ProviderS3, ProviderGCS, ProviderAzureBlob, ProviderLocal:
		return true
	default:
		return false
	}
}

func (p *ProviderKind) UnmarshalJSON(data []byte) error {
	s, err := decodeNonNullString(data, "provider")
	if err != nil {
		return err
	}
	cand := ProviderKind(s)
	if !cand.IsValid() {
		return errors.New("storage: unknown provider kind")
	}
	*p = cand
	return nil
}

// StorageOperation identifies a canonical storage operation.
type StorageOperation string

const (
	OpList              StorageOperation = "list"
	OpHead              StorageOperation = "head"
	OpHeadLines         StorageOperation = "head_lines"
	OpTailLines         StorageOperation = "tail_lines"
	OpMidLines          StorageOperation = "mid_lines"
	OpCountLines        StorageOperation = "count_lines"
	OpProbe             StorageOperation = "probe"
	OpGet               StorageOperation = "get"
	OpGetRange          StorageOperation = "get_range"
	OpPreviewBytes      StorageOperation = "preview_bytes"
	OpObserveSource     StorageOperation = "observe_source"
	OpGuardedHead       StorageOperation = "guarded_head"
	OpGuardedGet        StorageOperation = "guarded_get"
	OpGuardedGetRange   StorageOperation = "guarded_get_range"
	OpPut               StorageOperation = "put"
	OpDelete            StorageOperation = "delete"
	OpCopy              StorageOperation = "copy"
	OpConfigureProvider StorageOperation = "configure_provider"
	OpParseURI          StorageOperation = "parse_uri"
)

func (o StorageOperation) String() string { return string(o) }

// ErrorCode is the stable wire/FFI error code classification.
// Inspection errors project to CodeOther on the stable code surface while
// retaining KindInspection on ErrorKind.
type ErrorCode string

const (
	CodeInvalidURI            ErrorCode = "invalid_uri"
	CodeInvalidArgument       ErrorCode = "invalid_argument"
	CodeNotFound              ErrorCode = "not_found"
	CodeContainerNotFound     ErrorCode = "container_not_found"
	CodeAccessDenied          ErrorCode = "access_denied"
	CodeInvalidCredentials    ErrorCode = "invalid_credentials" // #nosec G101 -- protocol enum identifier, not a credential
	CodeThrottled             ErrorCode = "throttled"
	CodeProviderUnavailable   ErrorCode = "provider_unavailable"
	CodeUnsupportedCapability ErrorCode = "unsupported_capability"
	CodeConflict              ErrorCode = "conflict"
	CodeIO                    ErrorCode = "io"
	CodeOther                 ErrorCode = "other"
)

// ErrorKind distinguishes all canonical StorageError variants, including
// bounded-inspection failures.
type ErrorKind string

const (
	KindInvalidURI            ErrorKind = "invalid_uri"
	KindInvalidArgument       ErrorKind = "invalid_argument"
	KindNotFound              ErrorKind = "not_found"
	KindContainerNotFound     ErrorKind = "container_not_found"
	KindAccessDenied          ErrorKind = "access_denied"
	KindInvalidCredentials    ErrorKind = "invalid_credentials" // #nosec G101 -- protocol enum identifier, not a credential
	KindThrottled             ErrorKind = "throttled"
	KindProviderUnavailable   ErrorKind = "provider_unavailable"
	KindUnsupportedCapability ErrorKind = "unsupported_capability"
	KindConflict              ErrorKind = "conflict"
	KindInspection            ErrorKind = "inspection"
	KindIO                    ErrorKind = "io"
	KindOther                 ErrorKind = "other"
)

// ConflictKind classifies a conditional-write conflict.
type ConflictKind string

const (
	ConflictAlreadyExists ConflictKind = "already_exists"
	ConflictTokenMismatch ConflictKind = "token_mismatch"
	ConflictOther         ConflictKind = "other"
)

// InspectionKind classifies bounded-inspection failures.
type InspectionKind string

const (
	InspectionLimitExceeded    InspectionKind = "limit_exceeded"
	InspectionEncodingRejected InspectionKind = "encoding_rejected"
)

// InspectionLimitDimension identifies the resource budget exhausted during
// bounded inspection or listing.
type InspectionLimitDimension string

const (
	LimitPayloadBytes     InspectionLimitDimension = "payload_bytes"
	LimitRequests         InspectionLimitDimension = "requests"
	LimitOutputBytes      InspectionLimitDimension = "output_bytes"
	LimitPendingLineBytes InspectionLimitDimension = "pending_line_bytes"
	LimitLineCount        InspectionLimitDimension = "line_count"
	LimitChunkSize        InspectionLimitDimension = "chunk_size"
	LimitProbeSize        InspectionLimitDimension = "probe_size"
	LimitDeadline         InspectionLimitDimension = "deadline"
	LimitEntries          InspectionLimitDimension = "entries"
)

func (d InspectionLimitDimension) IsValid() bool {
	switch d {
	case LimitPayloadBytes, LimitRequests, LimitOutputBytes, LimitPendingLineBytes,
		LimitLineCount, LimitChunkSize, LimitProbeSize, LimitDeadline, LimitEntries:
		return true
	default:
		return false
	}
}

func (d *InspectionLimitDimension) UnmarshalJSON(data []byte) error {
	s, err := decodeNonNullString(data, "dimension")
	if err != nil {
		return err
	}
	cand := InspectionLimitDimension(s)
	if !cand.IsValid() {
		return errors.New("storage: unknown inspection limit dimension")
	}
	*d = cand
	return nil
}

// StorageError is the canonical, path- and credential-redacted error returned
// by storageprims providers and operations.
//
// Providers must sanitize all detail strings and nested causes before
// constructing a StorageError; third-party SDK error values must never be
// attached as cause.
type StorageError struct {
	kind            ErrorKind
	provider        *ProviderKind
	operation       *StorageOperation
	uri             string
	argument        string
	reason          string
	path            string
	container       string
	target          *string
	detail          string
	retryAfter      *time.Duration
	capability      Capability
	conflictKind    ConflictKind
	inspectionKind  InspectionKind
	limitDimension  *InspectionLimitDimension
	configuredLimit uint64
	consumed        uint64
	cause           error
}

// Kind returns the exact variant kind of e.
func (e *StorageError) Kind() ErrorKind {
	if e == nil {
		return ""
	}
	return e.kind
}

// Code returns the stable wire/FFI ErrorCode for e.
func (e *StorageError) Code() ErrorCode {
	if e == nil {
		return ""
	}
	switch e.kind {
	case KindInvalidURI:
		return CodeInvalidURI
	case KindInvalidArgument:
		return CodeInvalidArgument
	case KindNotFound:
		return CodeNotFound
	case KindContainerNotFound:
		return CodeContainerNotFound
	case KindAccessDenied:
		return CodeAccessDenied
	case KindInvalidCredentials:
		return CodeInvalidCredentials
	case KindThrottled:
		return CodeThrottled
	case KindProviderUnavailable:
		return CodeProviderUnavailable
	case KindUnsupportedCapability:
		return CodeUnsupportedCapability
	case KindConflict:
		return CodeConflict
	case KindInspection:
		return CodeOther
	case KindIO:
		return CodeIO
	default:
		return CodeOther
	}
}

func (e *StorageError) Provider() (ProviderKind, bool) {
	if e == nil || e.provider == nil {
		return "", false
	}
	return *e.provider, true
}

func (e *StorageError) Operation() (StorageOperation, bool) {
	if e == nil || e.operation == nil {
		return "", false
	}
	return *e.operation, true
}

func (e *StorageError) URI() string                    { return e.uri }
func (e *StorageError) Argument() string               { return e.argument }
func (e *StorageError) Reason() string                 { return e.reason }
func (e *StorageError) Path() string                   { return e.path }
func (e *StorageError) Container() string              { return e.container }
func (e *StorageError) Detail() string                 { return e.detail }
func (e *StorageError) Capability() Capability         { return e.capability }
func (e *StorageError) ConflictKind() ConflictKind     { return e.conflictKind }
func (e *StorageError) InspectionKind() InspectionKind { return e.inspectionKind }
func (e *StorageError) ConfiguredLimit() uint64        { return e.configuredLimit }
func (e *StorageError) Consumed() uint64               { return e.consumed }

func (e *StorageError) Target() (string, bool) {
	if e == nil || e.target == nil {
		return "", false
	}
	return *e.target, true
}

func (e *StorageError) RetryAfter() (time.Duration, bool) {
	if e == nil || e.retryAfter == nil {
		return 0, false
	}
	return *e.retryAfter, true
}

func (e *StorageError) LimitDimension() (InspectionLimitDimension, bool) {
	if e == nil || e.limitDimension == nil {
		return "", false
	}
	return *e.limitDimension, true
}

// Unwrap returns the sanitized underlying cause, if any.
func (e *StorageError) Unwrap() error {
	if e == nil {
		return nil
	}
	return e.cause
}

func (e *StorageError) Error() string {
	if e == nil {
		return "<nil>"
	}
	switch e.kind {
	case KindInvalidURI:
		return fmt.Sprintf("invalid URI: %s - %s", e.uri, e.reason)
	case KindInvalidArgument:
		op := "none"
		if e.operation != nil {
			op = string(*e.operation)
		}
		return fmt.Sprintf("invalid argument for %s: %s - %s", op, e.argument, e.reason)
	case KindNotFound:
		return fmt.Sprintf("%s %s: object not found: %s", derefProvider(e.provider), derefOp(e.operation), e.path)
	case KindContainerNotFound:
		return fmt.Sprintf("%s %s: container not found: %s", derefProvider(e.provider), derefOp(e.operation), e.container)
	case KindAccessDenied:
		return fmt.Sprintf("%s %s: access denied: %s", derefProvider(e.provider), derefOp(e.operation), e.detail)
	case KindInvalidCredentials:
		return fmt.Sprintf("%s: invalid credentials - %s", derefProvider(e.provider), e.detail)
	case KindThrottled:
		if e.retryAfter != nil {
			return fmt.Sprintf("%s %s: throttled (retry after %s)", derefProvider(e.provider), derefOp(e.operation), *e.retryAfter)
		}
		return fmt.Sprintf("%s %s: throttled (retry after none)", derefProvider(e.provider), derefOp(e.operation))
	case KindProviderUnavailable:
		return fmt.Sprintf("%s %s: provider unavailable - %s", derefProvider(e.provider), derefOp(e.operation), e.detail)
	case KindUnsupportedCapability:
		return fmt.Sprintf("%s %s: unsupported capability: %s", derefProvider(e.provider), derefOp(e.operation), e.capability)
	case KindConflict:
		return fmt.Sprintf("%s %s: conflict: %s", derefProvider(e.provider), derefOp(e.operation), e.detail)
	case KindInspection:
		dim := "none"
		if e.limitDimension != nil {
			dim = string(*e.limitDimension)
		}
		return fmt.Sprintf("%s: bounded inspection %s (%s)", derefOp(e.operation), e.inspectionKind, dim)
	case KindIO:
		op := "none"
		if e.operation != nil {
			op = string(*e.operation)
		}
		if e.cause != nil {
			return fmt.Sprintf("I/O error during %s: %v", op, e.cause)
		}
		return fmt.Sprintf("I/O error during %s: %s", op, e.detail)
	default:
		return e.detail
	}
}

func (e *StorageError) GoString() string {
	if e == nil {
		return "(*storage.StorageError)(nil)"
	}
	return fmt.Sprintf("storage.StorageError{kind:%q, code:%q, msg:%q}", e.kind, e.Code(), e.Error())
}

func derefProvider(p *ProviderKind) ProviderKind {
	if p == nil {
		return ""
	}
	return *p
}

func derefOp(o *StorageOperation) StorageOperation {
	if o == nil {
		return ""
	}
	return *o
}

func ptrProvider(p ProviderKind) *ProviderKind {
	v := p
	return &v
}

func ptrOp(o StorageOperation) *StorageOperation {
	v := o
	return &v
}

func ptrString(s string) *string {
	v := s
	return &v
}

func NewInvalidURIError(uri, reason string) *StorageError {
	return &StorageError{
		kind:   KindInvalidURI,
		uri:    uri,
		reason: reason,
	}
}

func NewInvalidArgumentError(op *StorageOperation, argument, reason string) *StorageError {
	var opCopy *StorageOperation
	if op != nil {
		v := *op
		opCopy = &v
	}
	return &StorageError{
		kind:      KindInvalidArgument,
		operation: opCopy,
		argument:  argument,
		reason:    reason,
	}
}

func NewNotFoundError(provider ProviderKind, op StorageOperation, path string) *StorageError {
	return &StorageError{
		kind:      KindNotFound,
		provider:  ptrProvider(provider),
		operation: ptrOp(op),
		path:      path,
	}
}

func NewContainerNotFoundError(provider ProviderKind, op StorageOperation, container string) *StorageError {
	return &StorageError{
		kind:      KindContainerNotFound,
		provider:  ptrProvider(provider),
		operation: ptrOp(op),
		container: container,
	}
}

func NewAccessDeniedError(provider ProviderKind, op StorageOperation, target *string, detail string) *StorageError {
	var targetCopy *string
	if target != nil {
		targetCopy = ptrString(*target)
	}
	return &StorageError{
		kind:      KindAccessDenied,
		provider:  ptrProvider(provider),
		operation: ptrOp(op),
		target:    targetCopy,
		detail:    detail,
	}
}

func NewInvalidCredentialsError(provider ProviderKind, detail string) *StorageError {
	return &StorageError{
		kind:     KindInvalidCredentials,
		provider: ptrProvider(provider),
		detail:   detail,
	}
}

func NewThrottledError(provider ProviderKind, op StorageOperation, retryAfter *time.Duration) *StorageError {
	var raCopy *time.Duration
	if retryAfter != nil {
		v := *retryAfter
		raCopy = &v
	}
	return &StorageError{
		kind:       KindThrottled,
		provider:   ptrProvider(provider),
		operation:  ptrOp(op),
		retryAfter: raCopy,
	}
}

func NewProviderUnavailableError(provider ProviderKind, op StorageOperation, detail string) *StorageError {
	return &StorageError{
		kind:      KindProviderUnavailable,
		provider:  ptrProvider(provider),
		operation: ptrOp(op),
		detail:    detail,
	}
}

func NewUnsupportedCapabilityError(provider ProviderKind, op StorageOperation, cap Capability) *StorageError {
	return &StorageError{
		kind:       KindUnsupportedCapability,
		provider:   ptrProvider(provider),
		operation:  ptrOp(op),
		capability: cap,
	}
}

func NewConflictError(provider ProviderKind, op StorageOperation, target *string, kind ConflictKind, detail string) *StorageError {
	var targetCopy *string
	if target != nil {
		targetCopy = ptrString(*target)
	}
	return &StorageError{
		kind:         KindConflict,
		provider:     ptrProvider(provider),
		operation:    ptrOp(op),
		target:       targetCopy,
		conflictKind: kind,
		detail:       detail,
	}
}

func NewInspectionError(
	provider *ProviderKind,
	op StorageOperation,
	kind InspectionKind,
	dim *InspectionLimitDimension,
	configuredLimit, consumed uint64,
) *StorageError {
	var provCopy *ProviderKind
	if provider != nil {
		provCopy = ptrProvider(*provider)
	}
	var dimCopy *InspectionLimitDimension
	if dim != nil {
		v := *dim
		dimCopy = &v
	}
	return &StorageError{
		kind:            KindInspection,
		provider:        provCopy,
		operation:       ptrOp(op),
		inspectionKind:  kind,
		limitDimension:  dimCopy,
		configuredLimit: configuredLimit,
		consumed:        consumed,
	}
}

func NewIOError(op *StorageOperation, sanitizedCause error) *StorageError {
	var opCopy *StorageOperation
	if op != nil {
		v := *op
		opCopy = &v
	}
	detail := "I/O failure"
	if sanitizedCause != nil {
		detail = sanitizedCause.Error()
	}
	return &StorageError{
		kind:      KindIO,
		operation: opCopy,
		detail:    detail,
		cause:     sanitizedCause,
	}
}

func NewOtherError(provider *ProviderKind, op *StorageOperation, detail string, sanitizedCause error) *StorageError {
	var provCopy *ProviderKind
	if provider != nil {
		provCopy = ptrProvider(*provider)
	}
	var opCopy *StorageOperation
	if op != nil {
		v := *op
		opCopy = &v
	}
	return &StorageError{
		kind:      KindOther,
		provider:  provCopy,
		operation: opCopy,
		detail:    detail,
		cause:     sanitizedCause,
	}
}

// AsStorageError extracts a *StorageError from err via errors.As.
func AsStorageError(err error) (*StorageError, bool) {
	var se *StorageError
	if errors.As(err, &se) && se != nil {
		return se, true
	}
	return nil, false
}

// IsNotFound reports whether err resolves to a KindNotFound StorageError.
func IsNotFound(err error) bool {
	se, ok := AsStorageError(err)
	return ok && se.Kind() == KindNotFound
}

// IsConflict reports whether err resolves to a KindConflict StorageError and
// returns its ConflictKind.
func IsConflict(err error) (ConflictKind, bool) {
	se, ok := AsStorageError(err)
	if !ok || se.Kind() != KindConflict {
		return "", false
	}
	return se.ConflictKind(), true
}
