// SPDX-License-Identifier: MIT OR Apache-2.0

package storage

import (
	"context"
	"io"
	"slices"
)

// DelimiterListingProvider supplies optional native delimiter/common-prefix listing.
type DelimiterListingProvider interface {
	SupportsDelimiter(delimiter string) bool
	ListDelimited(ctx context.Context, request DelimiterListRequest) (DelimiterListResult, error)
}

// GuardedReadProvider supplies optional source-enforced read operations.
type GuardedReadProvider interface {
	GuardedReadTargetIdentity() string
	BindGuardedRead(key string, selector SourceSelector) (GuardedReadSelection, error)
	ObserveSource(ctx context.Context, key string) (SourceObservation, error)
	GuardedHead(ctx context.Context, selection GuardedReadSelection) (SourceReceipt, error)
	GuardedGet(ctx context.Context, selection GuardedReadSelection) (*GuardedReadResponse, error)
	GuardedGetRange(ctx context.Context, request GuardedRangeRequest) (*GuardedReadResponse, error)
}

// Provider is the canonical provider-neutral storage contract, mirroring Rust's
// StorageProvider trait.
type Provider interface {
	ProviderKind() ProviderKind
	Capabilities() []Capability
	ReadResponses() ReadResponseProvider
	AdmittedPuts() AdmittedPutProvider
	GuardedReads() GuardedReadProvider
	DelimiterLists() DelimiterListingProvider

	List(ctx context.Context, options ListOptions) (ListResult, error)
	Head(ctx context.Context, key string) (ObjectMetadata, error)
	Get(ctx context.Context, key string) (io.ReadCloser, error)
	GetRange(ctx context.Context, request GetRangeRequest) (io.ReadCloser, error)
	Put(ctx context.Context, key string, body io.Reader, options PutOptions) (PutResult, error)
	Delete(ctx context.Context, key string) error
	Copy(ctx context.Context, request CopyRequest) (CopyResult, error)
	Probe(ctx context.Context) (ProbeResult, error)
}

// StorageProvider aliases Provider for naming parity with Rust storageprims-core.
type StorageProvider = Provider

// HasCapability reports whether p advertises capability.
func HasCapability(p Provider, capability Capability) bool {
	return slices.Contains(p.Capabilities(), capability)
}

// RequireDelimiterListing returns p's DelimiterListingProvider or the canonical
// UnsupportedCapability error.
func RequireDelimiterListing(p Provider) (DelimiterListingProvider, error) {
	if dl := p.DelimiterLists(); dl != nil {
		return dl, nil
	}
	return nil, NewUnsupportedCapabilityError(p.ProviderKind(), OpList, CapDelimiterListing)
}

// RequireGuardedReads returns p's GuardedReadProvider or the canonical
// UnsupportedCapability error.
func RequireGuardedReads(p Provider, op StorageOperation) (GuardedReadProvider, error) {
	if gr := p.GuardedReads(); gr != nil {
		return gr, nil
	}
	return nil, NewUnsupportedCapabilityError(p.ProviderKind(), op, CapGuardedRead)
}
