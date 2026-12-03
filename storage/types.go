// SPDX-License-Identifier: MIT OR Apache-2.0

package storage

import (
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"maps"
	"math"
	"strings"
)

// Capability identifies optional provider capabilities beyond the universal contract.
type Capability string

const (
	CapDelimiterListing Capability = "delimiter_listing"
	CapMultipartUpload  Capability = "multipart_upload"
	CapCredentialProbe  Capability = "credential_probe" // #nosec G101 -- protocol enum identifier, not a credential
	CapConditionalPut   Capability = "conditional_put"
	CapGuardedRead      Capability = "guarded_read"
)

func (c Capability) IsValid() bool {
	switch c {
	case CapDelimiterListing, CapMultipartUpload, CapCredentialProbe, CapConditionalPut, CapGuardedRead:
		return true
	default:
		return false
	}
}

func (c *Capability) UnmarshalJSON(data []byte) error {
	s, err := decodeNonNullString(data, "capability")
	if err != nil {
		return err
	}
	cand := Capability(s)
	if !cand.IsValid() {
		return errors.New("storage: unknown capability")
	}
	*c = cand
	return nil
}

// ListOptions configures a flat prefix listing page.
type ListOptions struct {
	Prefix            *string `json:"prefix"`
	ContinuationToken *string `json:"continuation_token"`
	MaxKeys           *uint32 `json:"max_keys"`
}

func (o ListOptions) String() string {
	tok := "none"
	if o.ContinuationToken != nil {
		tok = "<redacted>"
	}
	return fmt.Sprintf("ListOptions{prefix:%v, continuation_token:%s, max_keys:%v}", derefStr(o.Prefix), tok, derefUint32(o.MaxKeys))
}

func (o ListOptions) GoString() string { return o.String() }

// ObjectSummary describes one listed object entry.
type ObjectSummary struct {
	Path         string  `json:"path"`
	Size         uint64  `json:"size"`
	ETag         *string `json:"etag"`
	ContentType  *string `json:"content_type"`
	LastModified *string `json:"last_modified"`
}

// ListResult holds one flat listing page.
type ListResult struct {
	Objects           []ObjectSummary `json:"objects"`
	ContinuationToken *string         `json:"continuation_token"`
	IsTruncated       bool            `json:"is_truncated"`
}

func (r ListResult) String() string {
	tok := "none"
	if r.ContinuationToken != nil {
		tok = "<redacted>"
	}
	return fmt.Sprintf("ListResult{objects:%d, continuation_token:%s, is_truncated:%t}", len(r.Objects), tok, r.IsTruncated)
}

func (r ListResult) GoString() string { return r.String() }

// DelimiterListRequest configures one native delimiter-listing page.
type DelimiterListRequest struct {
	Prefix            *string `json:"prefix"`
	Delimiter         string  `json:"delimiter"`
	ContinuationToken *string `json:"continuation_token"`
	MaxKeys           *uint32 `json:"max_keys"`
}

func (r DelimiterListRequest) String() string {
	tok := "none"
	if r.ContinuationToken != nil {
		tok = "<redacted>"
	}
	return fmt.Sprintf(
		"delimiter list(prefix=%v, delimiter=%q, continuation_token=%s, max_keys=%v)",
		derefStr(r.Prefix),
		r.Delimiter,
		tok,
		derefUint32(r.MaxKeys),
	)
}

func (r DelimiterListRequest) GoString() string {
	tok := "<nil>"
	if r.ContinuationToken != nil {
		tok = `"<redacted>"`
	}
	return fmt.Sprintf(
		"storage.DelimiterListRequest{Prefix:%v, Delimiter:%q, ContinuationToken:%s, MaxKeys:%v}",
		derefStr(r.Prefix),
		r.Delimiter,
		tok,
		derefUint32(r.MaxKeys),
	)
}

// DelimiterListResult holds one native delimiter-listing page.
type DelimiterListResult struct {
	Objects           []ObjectSummary `json:"objects"`
	CommonPrefixes    []string        `json:"common_prefixes"`
	ContinuationToken *string         `json:"continuation_token"`
	IsTruncated       bool            `json:"is_truncated"`
}

func (r DelimiterListResult) String() string {
	tok := "none"
	if r.ContinuationToken != nil {
		tok = "<redacted>"
	}
	return fmt.Sprintf(
		"DelimiterListResult{objects:%d, common_prefixes:%d, continuation_token:%s, is_truncated:%t}",
		len(r.Objects),
		len(r.CommonPrefixes),
		tok,
		r.IsTruncated,
	)
}

func (r DelimiterListResult) GoString() string { return r.String() }

// ObjectMetadata holds full object head metadata.
type ObjectMetadata struct {
	Path         string            `json:"path"`
	Size         uint64            `json:"size"`
	ETag         *string           `json:"etag"`
	ContentType  *string           `json:"content_type"`
	LastModified *string           `json:"last_modified"`
	Metadata     map[string]string `json:"metadata,omitempty"`
}

// GetRangeRequest specifies an offset-and-length byte range read.
type GetRangeRequest struct {
	Key    string `json:"key"`
	Offset uint64 `json:"offset"`
	Length uint64 `json:"length"`
}

// SourceSelectorKind identifies the kind of guarded read selector.
type SourceSelectorKind string

const (
	SelectorNativeVersion  SourceSelectorKind = "native_version"
	SelectorValidatorMatch SourceSelectorKind = "validator_match"
)

// SourceSelector specifies a source identity predicate that a provider must
// enforce while reading. Its formatting redacts the raw token.
type SourceSelector struct {
	kind  SourceSelectorKind
	token string
}

func NativeVersionSelector(token string) SourceSelector {
	return SourceSelector{kind: SelectorNativeVersion, token: token}
}

func ValidatorMatchSelector(token string) SourceSelector {
	return SourceSelector{kind: SelectorValidatorMatch, token: token}
}

func (s SourceSelector) Kind() SourceSelectorKind { return s.kind }
func (s SourceSelector) Token() string            { return s.token }

func (s SourceSelector) ArgumentName() string {
	if s.kind == SelectorNativeVersion {
		return "selector.native_version"
	}
	return "selector.validator"
}

func (s SourceSelector) Validate() error {
	switch s.kind {
	case SelectorNativeVersion:
		return validateNativeVersion(s.token)
	case SelectorValidatorMatch:
		return validateStrongETag(s.token)
	default:
		return NewInvalidArgumentError(nil, "selector", "source selector kind must be native_version or validator_match")
	}
}

func (s SourceSelector) String() string {
	switch s.kind {
	case SelectorNativeVersion:
		return "native_version(<redacted>)"
	case SelectorValidatorMatch:
		return "validator_match(<redacted>)"
	default:
		return "invalid_selector(<redacted>)"
	}
}

func (s SourceSelector) GoString() string {
	switch s.kind {
	case SelectorNativeVersion:
		return `storage.NativeVersionSelector("<redacted>")`
	case SelectorValidatorMatch:
		return `storage.ValidatorMatchSelector("<redacted>")`
	default:
		return `storage.SourceSelector{kind:"invalid"}`
	}
}

func (s SourceSelector) MarshalJSON() ([]byte, error) {
	if s.kind != SelectorNativeVersion && s.kind != SelectorValidatorMatch {
		return nil, fmt.Errorf("storage: invalid source selector kind %q", s.kind)
	}
	return json.Marshal(struct {
		Kind  SourceSelectorKind `json:"kind"`
		Token string             `json:"token"`
	}{
		Kind:  s.kind,
		Token: s.token,
	})
}

func (s *SourceSelector) UnmarshalJSON(data []byte) error {
	var wire struct {
		Kind  SourceSelectorKind `json:"kind"`
		Token string             `json:"token"`
	}
	if err := json.Unmarshal(data, &wire); err != nil {
		return err
	}
	switch wire.Kind {
	case SelectorNativeVersion, SelectorValidatorMatch:
		*s = SourceSelector{kind: wire.Kind, token: wire.Token}
		return nil
	default:
		return fmt.Errorf("storage: unknown source selector kind %q", wire.Kind)
	}
}

func validateNativeVersion(token string) error {
	if len(token) < 1 || len(token) > 1024 ||
		strings.EqualFold(token, "null") ||
		strings.EqualFold(token, `"null"`) {
		return NewInvalidArgumentError(nil, "selector.native_version", "native version selector has an invalid format")
	}
	for i := 0; i < len(token); i++ {
		b := token[i]
		if b < 0x21 || b > 0x7e || b == '"' || b == ',' || b == '\\' {
			return NewInvalidArgumentError(nil, "selector.native_version", "native version selector has an invalid format")
		}
	}
	return nil
}

func validateStrongETag(token string) error {
	if len(token) < 3 || len(token) > 128 || token[0] != '"' || token[len(token)-1] != '"' {
		return NewInvalidArgumentError(nil, "selector.validator", "validator selector must be one strong quoted entity tag")
	}
	for i := 1; i < len(token)-1; i++ {
		b := token[i]
		if b != 0x21 && (b < 0x23 || b > 0x7e) {
			return NewInvalidArgumentError(nil, "selector.validator", "validator selector must be one strong quoted entity tag")
		}
	}
	return nil
}

// GuardedReadSelection binds a validated SourceSelector to one configured
// target identity and key.
type GuardedReadSelection struct {
	targetIdentity string
	key            string
	selector       SourceSelector
}

// BindGuardedReadSelection validates selector and key and binds them to targetIdentity.
func BindGuardedReadSelection(targetIdentity, key string, selector SourceSelector) (GuardedReadSelection, error) {
	if err := selector.Validate(); err != nil {
		return GuardedReadSelection{}, err
	}
	if key == "" {
		return GuardedReadSelection{}, NewInvalidArgumentError(nil, "key", "object key must not be empty")
	}
	return GuardedReadSelection{
		targetIdentity: targetIdentity,
		key:            key,
		selector:       selector,
	}, nil
}

func (g GuardedReadSelection) Key() string              { return g.key }
func (g GuardedReadSelection) Selector() SourceSelector { return g.selector }

func (g GuardedReadSelection) ValidateFor(targetIdentity, key string, op StorageOperation) error {
	if g.targetIdentity != targetIdentity || g.key != key {
		return NewInvalidArgumentError(&op, "selection", "selection is bound to a different configured target or key")
	}
	return g.selector.Validate()
}

func (g GuardedReadSelection) String() string {
	return fmt.Sprintf("GuardedReadSelection{key:%q, selector:%s}", g.key, g.selector.String())
}

func (g GuardedReadSelection) GoString() string { return g.String() }

// ByteWindow describes an inclusive [Start, End] byte window.
type ByteWindow struct {
	Start uint64 `json:"start"`
	End   uint64 `json:"end"`
}

func (w ByteWindow) CheckedLen() (uint64, bool) {
	if w.End < w.Start {
		return 0, false
	}
	diff := w.End - w.Start
	if diff == math.MaxUint64 {
		return 0, false
	}
	return diff + 1, true
}

// SourceReceipt carries source evidence from the same provider response that
// supplied metadata or bytes. Formatting redacts NativeVersion and Validator.
type SourceReceipt struct {
	Path            string      `json:"path"`
	NativeVersion   *string     `json:"native_version"`
	Validator       *string     `json:"validator"`
	TotalSize       *uint64     `json:"total_size"`
	RequestedWindow *ByteWindow `json:"requested_window"`
	ReturnedWindow  *ByteWindow `json:"returned_window"`
}

func (r SourceReceipt) String() string {
	nv := "<nil>"
	if r.NativeVersion != nil {
		nv = "<redacted>"
	}
	val := "<nil>"
	if r.Validator != nil {
		val = "<redacted>"
	}
	return fmt.Sprintf(
		"SourceReceipt{path:%q, native_version:%s, validator:%s, total_size:%v, requested_window:%v, returned_window:%v}",
		r.Path,
		nv,
		val,
		derefUint64(r.TotalSize),
		r.RequestedWindow,
		r.ReturnedWindow,
	)
}

func (r SourceReceipt) GoString() string { return r.String() }

// SourceObservation is an unconditional source observation.
type SourceObservation struct {
	Receipt      SourceReceipt     `json:"receipt"`
	ContentType  *string           `json:"content_type"`
	LastModified *string           `json:"last_modified"`
	Metadata     map[string]string `json:"metadata,omitempty"`
}

func (o SourceObservation) String() string {
	return fmt.Sprintf("SourceObservation{receipt:%s}", o.Receipt.String())
}

func (o SourceObservation) GoString() string { return o.String() }

// GuardedReadResponse pairs an owned byte stream with same-response SourceReceipt.
type GuardedReadResponse struct {
	Receipt SourceReceipt
	Reader  io.ReadCloser
}

func (r GuardedReadResponse) String() string {
	return fmt.Sprintf("GuardedReadResponse{receipt:%s, reader:<owned stream>}", r.Receipt.String())
}

func (r GuardedReadResponse) GoString() string { return r.String() }

// GuardedRangeRequest requests a byte range over a bound GuardedReadSelection.
type GuardedRangeRequest struct {
	Selection GuardedReadSelection
	Offset    uint64
	Length    uint64
}

func (r GuardedRangeRequest) String() string {
	return fmt.Sprintf("GuardedRangeRequest{selection:%s, offset:%d, length:%d}", r.Selection.String(), r.Offset, r.Length)
}

func (r GuardedRangeRequest) GoString() string { return r.String() }

// PutPreconditionMode identifies the atomic condition enforced on write.
type PutPreconditionMode string

const (
	PreconditionModeNone         PutPreconditionMode = "none"
	PreconditionModeMustNotExist PutPreconditionMode = "must_not_exist"
	PreconditionModeMatch        PutPreconditionMode = "match"
)

// PutPrecondition specifies the provider-neutral atomic condition for Put / AdmitPut.
// Its zero value is PreconditionNone(). Formatting redacts Match tokens.
type PutPrecondition struct {
	mode  PutPreconditionMode
	token string
}

func PreconditionNone() PutPrecondition {
	return PutPrecondition{mode: PreconditionModeNone}
}

func PreconditionMustNotExist() PutPrecondition {
	return PutPrecondition{mode: PreconditionModeMustNotExist}
}

func PreconditionMatch(token string) PutPrecondition {
	return PutPrecondition{mode: PreconditionModeMatch, token: token}
}

func (p PutPrecondition) Mode() PutPreconditionMode {
	if p.mode == "" {
		return PreconditionModeNone
	}
	return p.mode
}

func (p PutPrecondition) IsNone() bool {
	return p.Mode() == PreconditionModeNone
}

func (p PutPrecondition) Token() string { return p.token }

func (p PutPrecondition) String() string {
	switch p.Mode() {
	case PreconditionModeNone:
		return "None"
	case PreconditionModeMustNotExist:
		return "MustNotExist"
	case PreconditionModeMatch:
		return `Match{token:"<redacted>"}`
	default:
		return string(p.mode)
	}
}

func (p PutPrecondition) GoString() string {
	return "storage.PutPrecondition(" + p.String() + ")"
}

func (p PutPrecondition) MarshalJSON() ([]byte, error) {
	mode := p.Mode()
	switch mode {
	case PreconditionModeNone, PreconditionModeMustNotExist:
		return json.Marshal(struct {
			Mode PutPreconditionMode `json:"mode"`
		}{Mode: mode})
	case PreconditionModeMatch:
		return json.Marshal(struct {
			Mode  PutPreconditionMode `json:"mode"`
			Token string              `json:"token"`
		}{Mode: mode, Token: p.token})
	default:
		return nil, errors.New("storage: invalid put precondition mode")
	}
}

func (p *PutPrecondition) UnmarshalJSON(data []byte) error {
	fields, err := decodeUniqueJSONObject(data)
	if err != nil {
		return err
	}
	modeStr, err := decodeRequiredString(fields, "mode")
	if err != nil {
		return err
	}
	switch PutPreconditionMode(modeStr) {
	case PreconditionModeNone:
		*p = PreconditionNone()
	case PreconditionModeMustNotExist:
		*p = PreconditionMustNotExist()
	case PreconditionModeMatch:
		tok, err := decodeRequiredString(fields, "token")
		if err != nil {
			return err
		}
		*p = PreconditionMatch(tok)
	default:
		return errors.New("storage: unknown put precondition mode")
	}
	return nil
}

// PutOptions configures Put and AdmitPut requests.
type PutOptions struct {
	ContentLength *uint64
	ContentType   *string
	Metadata      map[string]string
	Precondition  PutPrecondition
}

func (o PutOptions) Equal(other PutOptions) bool {
	if !equalUint64Ptr(o.ContentLength, other.ContentLength) ||
		!equalStrPtr(o.ContentType, other.ContentType) ||
		o.Precondition.Mode() != other.Precondition.Mode() ||
		o.Precondition.Token() != other.Precondition.Token() {
		return false
	}
	return maps.Equal(o.Metadata, other.Metadata)
}

func (o PutOptions) String() string {
	return fmt.Sprintf(
		"PutOptions{content_length:%v, content_type:%v, metadata_entries:%d, precondition:%s}",
		derefUint64(o.ContentLength),
		derefStr(o.ContentType),
		len(o.Metadata),
		o.Precondition.String(),
	)
}

func (o PutOptions) GoString() string { return o.String() }

func (o PutOptions) MarshalJSON() ([]byte, error) {
	wire := struct {
		ContentLength *uint64           `json:"content_length"`
		ContentType   *string           `json:"content_type"`
		Metadata      map[string]string `json:"metadata,omitempty"`
		Precondition  *PutPrecondition  `json:"precondition,omitempty"`
	}{
		ContentLength: o.ContentLength,
		ContentType:   o.ContentType,
	}
	if len(o.Metadata) > 0 {
		wire.Metadata = o.Metadata
	}
	if !o.Precondition.IsNone() {
		p := o.Precondition
		wire.Precondition = &p
	}
	return json.Marshal(wire)
}

func (o *PutOptions) UnmarshalJSON(data []byte) error {
	fields, err := decodeUniqueJSONObject(data)
	if err != nil {
		return err
	}
	contentLength, err := decodeOptionalUint64Ptr(fields, "content_length")
	if err != nil {
		return err
	}
	contentType, err := decodeOptionalStringPtr(fields, "content_type")
	if err != nil {
		return err
	}
	var metadata map[string]string
	if rawMeta, ok := fields["metadata"]; ok {
		metadata, err = decodeStringMapNoNulls(rawMeta, "metadata")
		if err != nil {
			return err
		}
	}
	precond := PreconditionNone()
	if rawPre, ok := fields["precondition"]; ok {
		if err := precond.UnmarshalJSON(rawPre); err != nil {
			return err
		}
	}
	*o = PutOptions{
		ContentLength: contentLength,
		ContentType:   contentType,
		Metadata:      metadata,
		Precondition:  precond,
	}
	return nil
}

// PutResult reports the outcome of a completed write.
type PutResult struct {
	Path string  `json:"path"`
	ETag *string `json:"etag"`
	Size *uint64 `json:"size"`
}

// CopyRequest specifies a single-provider source-to-destination object copy.
type CopyRequest struct {
	Source      string `json:"source"`
	Destination string `json:"destination"`
}

// CopyStrategy identifies how an object copy was executed.
type CopyStrategy string

const (
	CopyStrategyNative CopyStrategy = "native"
	CopyStrategyRelay  CopyStrategy = "relay"
)

func (s *CopyStrategy) UnmarshalJSON(data []byte) error {
	raw, err := decodeNonNullString(data, "strategy")
	if err != nil {
		return err
	}
	cand := CopyStrategy(raw)
	if cand != CopyStrategyNative && cand != CopyStrategyRelay {
		return errors.New("storage: unknown copy strategy")
	}
	*s = cand
	return nil
}

// CopyResult reports the outcome of an object copy.
type CopyResult struct {
	Source          string       `json:"source"`
	Destination     string       `json:"destination"`
	Strategy        CopyStrategy `json:"strategy"`
	BytesCopied     *uint64      `json:"bytes_copied"`
	DestinationETag *string      `json:"destination_etag"`
}

// CredentialSourceKind reports the credential source class without secret or
// selector disclosure, serializing as `{"mode": "..."}` on the wire.
type CredentialSourceKind struct {
	Mode CredentialSourceMode `json:"mode"`
}

func (k *CredentialSourceKind) UnmarshalJSON(data []byte) error {
	fields, err := decodeUniqueJSONObject(data)
	if err != nil {
		return err
	}
	modeStr, err := decodeRequiredString(fields, "mode")
	if err != nil {
		return err
	}
	cand := CredentialSourceMode(modeStr)
	switch cand {
	case CredModeDefaultChain, CredModeProfile, CredModeCredentialsFile,
		CredModeInlineStatic, CredModeEnv, CredModeInlineEnvMap, CredModeNone:
		k.Mode = cand
		return nil
	default:
		return errors.New("storage: unknown credential source kind mode")
	}
}

func CredentialKindFromConfig(src CredentialSource) CredentialSourceKind {
	return CredentialSourceKind{Mode: src.Mode()}
}

func CredentialKindNone() CredentialSourceKind {
	return CredentialSourceKind{Mode: CredModeNone}
}

// ProbeScope identifies the scope checked by a provider reachability probe.
type ProbeScope string

const (
	ProbeScopeConfiguredContainer ProbeScope = "configured_container"
)

func (s *ProbeScope) UnmarshalJSON(data []byte) error {
	raw, err := decodeNonNullString(data, "scope")
	if err != nil {
		return err
	}
	cand := ProbeScope(raw)
	if cand != ProbeScopeConfiguredContainer {
		return errors.New("storage: unknown probe scope")
	}
	*s = cand
	return nil
}

// ProbeResult reports reachability of the configured container.
// A successful probe does not establish per-object read/write authorization.
type ProbeResult struct {
	Provider         ProviderKind         `json:"provider"`
	Endpoint         *string              `json:"endpoint"`
	CredentialSource CredentialSourceKind `json:"credential_source"`
	Scope            ProbeScope           `json:"scope"`
	ProbeMethod      string               `json:"probe_method"`
	LatencyMs        uint64               `json:"latency_ms"`
	Capabilities     []Capability         `json:"capabilities"`
}

func derefUint32(v *uint32) string {
	if v == nil {
		return "<nil>"
	}
	return fmt.Sprintf("%d", *v)
}

func derefUint64(v *uint64) string {
	if v == nil {
		return "<nil>"
	}
	return fmt.Sprintf("%d", *v)
}

func equalUint64Ptr(a, b *uint64) bool {
	if a == nil || b == nil {
		return a == b
	}
	return *a == *b
}

func equalStrPtr(a, b *string) bool {
	if a == nil || b == nil {
		return a == b
	}
	return *a == *b
}
