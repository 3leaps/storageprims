// SPDX-License-Identifier: MIT OR Apache-2.0

package storage

import "strings"

// StorageURI is a provider-neutral parsed storage target.
type StorageURI struct {
	Provider  ProviderKind `json:"provider"`
	Raw       string       `json:"raw"`
	Authority *string      `json:"authority"`
	Container *string      `json:"container"`
	Path      string       `json:"path"`
}

// StorageUri aliases StorageURI for cross-language naming parity with storageprims-core.
type StorageUri = StorageURI

// ParseURI parses s3://, gs://, azb://, or file:// URIs into a StorageURI.
func ParseURI(uri string) (StorageURI, error) {
	if rest, ok := strings.CutPrefix(uri, "s3://"); ok {
		return parseContainerPath(uri, rest, ProviderS3)
	}
	if rest, ok := strings.CutPrefix(uri, "gs://"); ok {
		return parseContainerPath(uri, rest, ProviderGCS)
	}
	if rest, ok := strings.CutPrefix(uri, "azb://"); ok {
		return parseAzure(uri, rest)
	}
	if rest, ok := strings.CutPrefix(uri, "file://"); ok {
		return parseLocal(uri, rest)
	}
	return StorageURI{}, NewInvalidURIError(uri, "unsupported scheme (expected s3://, gs://, azb://, or file://)")
}

func parseContainerPath(raw, rest string, provider ProviderKind) (StorageURI, error) {
	container, path, hasSlash := strings.Cut(rest, "/")
	if !hasSlash {
		container = rest
		path = ""
	}
	if container == "" {
		return StorageURI{}, NewInvalidURIError(raw, "container or bucket name is empty")
	}
	return StorageURI{
		Provider:  provider,
		Raw:       raw,
		Authority: nil,
		Container: ptrString(container),
		Path:      path,
	}, nil
}

func parseAzure(raw, rest string) (StorageURI, error) {
	parts := strings.SplitN(rest, "/", 3)
	if len(parts) < 2 || parts[0] == "" || parts[1] == "" {
		return StorageURI{}, NewInvalidURIError(raw, "Azure URI requires azb://account/container[/path]")
	}
	path := ""
	if len(parts) == 3 {
		path = parts[2]
	}
	return StorageURI{
		Provider:  ProviderAzureBlob,
		Raw:       raw,
		Authority: ptrString(parts[0]),
		Container: ptrString(parts[1]),
		Path:      path,
	}, nil
}

func parseLocal(raw, rest string) (StorageURI, error) {
	if !strings.HasPrefix(rest, "/") {
		op := OpParseURI
		return StorageURI{}, NewInvalidArgumentError(&op, raw, "local file URI must contain an absolute path")
	}
	return StorageURI{
		Provider:  ProviderLocal,
		Raw:       raw,
		Authority: nil,
		Container: nil,
		Path:      rest,
	}, nil
}
