// SPDX-License-Identifier: MIT OR Apache-2.0

package storage

import (
	"fmt"
	"io"
	"maps"
)

// ReadRequestKind identifies the kind of ReadRequest.
type ReadRequestKind uint8

const (
	ReadRequestInvalid ReadRequestKind = iota
	ReadRequestCurrent
	ReadRequestGuarded
)

// ReadRequest selects either the current whole object or a bound GuardedReadSelection.
// Formatting redacts key and selector values.
type ReadRequest struct {
	kind      ReadRequestKind
	key       string
	selection GuardedReadSelection
}

func ReadCurrent(key string) ReadRequest {
	return ReadRequest{kind: ReadRequestCurrent, key: key}
}

func ReadGuarded(selection GuardedReadSelection) ReadRequest {
	return ReadRequest{kind: ReadRequestGuarded, selection: selection}
}

func (r ReadRequest) Kind() ReadRequestKind      { return r.kind }
func (r ReadRequest) CurrentKey() (string, bool) { return r.key, r.kind == ReadRequestCurrent }
func (r ReadRequest) Guarded() (GuardedReadSelection, bool) {
	return r.selection, r.kind == ReadRequestGuarded
}

func (r ReadRequest) String() string {
	switch r.kind {
	case ReadRequestCurrent:
		return "ReadRequest::Current([redacted])"
	case ReadRequestGuarded:
		return "ReadRequest::Guarded([redacted])"
	default:
		return "ReadRequest::Invalid"
	}
}

func (r ReadRequest) GoString() string { return r.String() }

// ReadEnforcement reports what source-identity enforcement backed a ReadResponse.
type ReadEnforcement string

const (
	ReadEnforcementUnguarded      ReadEnforcement = "unguarded"
	ReadEnforcementNativeVersion  ReadEnforcement = "native_version"
	ReadEnforcementValidatorMatch ReadEnforcement = "validator_match"
)

// ReadSupport declaratively describes a provider's ReadResponseProvider support.
type ReadSupport struct {
	current        bool
	nativeVersion  bool
	validatorMatch bool
}

func NewReadSupport(current, nativeVersion, validatorMatch bool) ReadSupport {
	return ReadSupport{
		current:        current,
		nativeVersion:  nativeVersion,
		validatorMatch: validatorMatch,
	}
}

func (s ReadSupport) Current() bool        { return s.current }
func (s ReadSupport) NativeVersion() bool  { return s.nativeVersion }
func (s ReadSupport) ValidatorMatch() bool { return s.validatorMatch }

// Evidence distinguishes observed absence (Available with nil/empty value) from
// a read path that could not supply evidence (Unavailable).
// Formatting redacts Available values.
type Evidence[T any] struct {
	available bool
	value     T
}

func Unavailable[T any]() Evidence[T] {
	return Evidence[T]{available: false}
}

func Available[T any](value T) Evidence[T] {
	return Evidence[T]{available: true, value: value}
}

func (e Evidence[T]) IsAvailable() bool { return e.available }

func (e Evidence[T]) Value() (T, bool) {
	return e.value, e.available
}

func (e Evidence[T]) String() string {
	if !e.available {
		return "Unavailable"
	}
	return "Available([redacted])"
}

func (e Evidence[T]) GoString() string { return e.String() }

// ReadMetadata carries same-response content-type and user-metadata evidence.
type ReadMetadata struct {
	contentType  Evidence[*string]
	userMetadata Evidence[map[string]string]
}

func NewReadMetadata(contentType Evidence[*string], userMetadata Evidence[map[string]string]) ReadMetadata {
	var ctCopy Evidence[*string]
	if v, ok := contentType.Value(); ok {
		if v != nil {
			s := *v
			ctCopy = Available(&s)
		} else {
			ctCopy = Available[*string](nil)
		}
	} else {
		ctCopy = Unavailable[*string]()
	}

	var mdCopy Evidence[map[string]string]
	if m, ok := userMetadata.Value(); ok {
		if m == nil {
			mdCopy = Available(map[string]string{})
		} else {
			mdCopy = Available(maps.Clone(m))
		}
	} else {
		mdCopy = Unavailable[map[string]string]()
	}
	return ReadMetadata{
		contentType:  ctCopy,
		userMetadata: mdCopy,
	}
}

func (m ReadMetadata) ContentType() Evidence[*string] {
	if v, ok := m.contentType.Value(); ok {
		if v != nil {
			s := *v
			return Available(&s)
		}
		return Available[*string](nil)
	}
	return Unavailable[*string]()
}

func (m ReadMetadata) UserMetadata() Evidence[map[string]string] {
	if mp, ok := m.userMetadata.Value(); ok {
		if mp == nil {
			return Available(map[string]string{})
		}
		return Available(maps.Clone(mp))
	}
	return Unavailable[map[string]string]()
}

func (m ReadMetadata) String() string {
	return fmt.Sprintf("ReadMetadata{content_type:%s, user_metadata:%s}", m.contentType.String(), m.userMetadata.String())
}

func (m ReadMetadata) GoString() string { return m.String() }

// ReadResponse carries an owned byte stream, same-response SourceReceipt,
// ReadEnforcement, and ReadMetadata (never synthesized from a separate HEAD).
type ReadResponse struct {
	reader      io.ReadCloser
	receipt     SourceReceipt
	enforcement ReadEnforcement
	metadata    ReadMetadata
}

func NewReadResponse(
	reader io.ReadCloser,
	receipt SourceReceipt,
	enforcement ReadEnforcement,
	metadata ReadMetadata,
) *ReadResponse {
	return &ReadResponse{
		reader:      reader,
		receipt:     receipt,
		enforcement: enforcement,
		metadata:    metadata,
	}
}

func (r *ReadResponse) Reader() io.ReadCloser        { return r.reader }
func (r *ReadResponse) Receipt() SourceReceipt       { return r.receipt }
func (r *ReadResponse) Enforcement() ReadEnforcement { return r.enforcement }
func (r *ReadResponse) Metadata() ReadMetadata       { return r.metadata }

func (r *ReadResponse) IntoParts() (io.ReadCloser, SourceReceipt, ReadEnforcement, ReadMetadata) {
	return r.reader, r.receipt, r.enforcement, r.metadata
}

func (r *ReadResponse) String() string {
	if r == nil {
		return "<nil>"
	}
	return fmt.Sprintf("ReadResponse{enforcement:%q}", r.enforcement)
}

func (r *ReadResponse) GoString() string { return r.String() }

// ExtensionErrorKind classifies failures on ReadResponseProvider and AdmittedPutProvider.
type ExtensionErrorKind string

const (
	ExtErrUnsupportedReadSelection ExtensionErrorKind = "unsupported_read_selection"
	ExtErrUnsupportedWriteMode     ExtensionErrorKind = "unsupported_write_mode"
	ExtErrUnsupportedPredicate     ExtensionErrorKind = "unsupported_predicate"
	ExtErrUnsupportedMetadata      ExtensionErrorKind = "unsupported_metadata"
	ExtErrLengthRequired           ExtensionErrorKind = "length_required"
	ExtErrLengthLimit              ExtensionErrorKind = "length_limit"
	ExtErrInvalidRequest           ExtensionErrorKind = "invalid_request"
	ExtErrCancelled                ExtensionErrorKind = "cancelled"
	ExtErrDeadline                 ExtensionErrorKind = "deadline"
	ExtErrProvider                 ExtensionErrorKind = "provider"
)

// ExtensionError wraps an ExtensionErrorKind and an optional sanitized *StorageError.
// Its formatting never emits cause detail text or request values.
type ExtensionError struct {
	kind  ExtensionErrorKind
	cause *StorageError
}

func NewExtensionError(kind ExtensionErrorKind, cause *StorageError) *ExtensionError {
	return &ExtensionError{kind: kind, cause: cause}
}

func (e *ExtensionError) Kind() ExtensionErrorKind {
	if e == nil {
		return ""
	}
	return e.kind
}

func (e *ExtensionError) Cause() *StorageError {
	if e == nil {
		return nil
	}
	return e.cause
}

func (e *ExtensionError) Unwrap() error {
	if e == nil || e.cause == nil {
		return nil
	}
	return e.cause
}

func (e *ExtensionError) Error() string {
	if e == nil {
		return "<nil>"
	}
	return fmt.Sprintf("storage extension: %s", e.kind)
}

func (e *ExtensionError) GoString() string {
	if e == nil {
		return "(*storage.ExtensionError)(nil)"
	}
	return fmt.Sprintf("storage.ExtensionError{kind:%q}", e.kind)
}

// WriteMode identifies the write protocol for AdmittedPutProvider.
type WriteMode string

const (
	WriteModeSinglePart WriteMode = "single_part"
)

// PutSupport declaratively describes a provider's AdmittedPutProvider support.
type PutSupport struct {
	mode             WriteMode
	unconditional    bool
	createOnly       bool
	validatorMatch   bool
	contentType      bool
	userMetadata     bool
	maxContentLength uint64
}

func NewPutSupport(
	mode WriteMode,
	unconditional, createOnly, validatorMatch, contentType, userMetadata bool,
	maxContentLength uint64,
) PutSupport {
	return PutSupport{
		mode:             mode,
		unconditional:    unconditional,
		createOnly:       createOnly,
		validatorMatch:   validatorMatch,
		contentType:      contentType,
		userMetadata:     userMetadata,
		maxContentLength: maxContentLength,
	}
}

func (s PutSupport) Mode() WriteMode          { return s.mode }
func (s PutSupport) Unconditional() bool      { return s.unconditional }
func (s PutSupport) CreateOnly() bool         { return s.createOnly }
func (s PutSupport) ValidatorMatch() bool     { return s.validatorMatch }
func (s PutSupport) ContentType() bool        { return s.contentType }
func (s PutSupport) UserMetadata() bool       { return s.userMetadata }
func (s PutSupport) MaxContentLength() uint64 { return s.maxContentLength }

// CommitKnowledge reports what is known about whether an admitted write attempt
// committed on the destination medium (DDR-0013).
type CommitKnowledge uint8

const (
	CommitNotStarted CommitKnowledge = iota
	CommitNotCommitted
	CommitCommitted
	CommitUnknown
)

func (k CommitKnowledge) String() string {
	switch k {
	case CommitNotStarted:
		return "not_started"
	case CommitNotCommitted:
		return "not_committed"
	case CommitCommitted:
		return "committed"
	case CommitUnknown:
		return "unknown"
	default:
		return "invalid"
	}
}

func (k CommitKnowledge) GoString() string {
	return "storage.CommitKnowledge(" + k.String() + ")"
}

// PutFailure pairs 4-state CommitKnowledge with the typed *ExtensionError for
// a failed PreparedPut execution. Wrapper formatting never emits cause detail text.
type PutFailure struct {
	commit CommitKnowledge
	err    *ExtensionError
}

func NewPutFailure(commit CommitKnowledge, err *ExtensionError) *PutFailure {
	return &PutFailure{commit: commit, err: err}
}

func (f *PutFailure) Commit() CommitKnowledge {
	if f == nil {
		return CommitUnknown
	}
	return f.commit
}

func (f *PutFailure) Err() *ExtensionError {
	if f == nil {
		return nil
	}
	return f.err
}

func (f *PutFailure) IntoParts() (CommitKnowledge, *ExtensionError) {
	if f == nil {
		return CommitUnknown, nil
	}
	return f.commit, f.err
}

func (f *PutFailure) Unwrap() error {
	if f == nil || f.err == nil {
		return nil
	}
	return f.err
}

func (f *PutFailure) Error() string {
	if f == nil {
		return "<nil>"
	}
	return fmt.Sprintf("admitted write (%s): %s", f.commit.String(), f.err.Error())
}

func (f *PutFailure) GoString() string {
	if f == nil {
		return "(*storage.PutFailure)(nil)"
	}
	return fmt.Sprintf("storage.PutFailure{commit:%q, err:%#v}", f.commit.String(), f.err)
}

// ReadResponseProvider supplies receipt-bearing whole-object reads (DDR-0013).
type ReadResponseProvider interface {
	ReadSupport() ReadSupport
	ReadResponse(request ReadRequest, control OperationControl) (*ReadResponse, *ExtensionError)
}

// PreparedPut is a single-use binding owning its provider handle, destination,
// and exact admitted PutOptions.
type PreparedPut interface {
	Execute(body io.Reader, control OperationControl) (PutResult, *PutFailure)
}

// AdmittedPutProvider performs I/O-free semantic write admission and returns a
// single-use PreparedPut bound to the provider instance (DDR-0013).
type AdmittedPutProvider interface {
	PutSupport() PutSupport
	AdmitPut(key string, options PutOptions, mode WriteMode) (PreparedPut, *ExtensionError)
}
