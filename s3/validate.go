// SPDX-License-Identifier: MIT OR Apache-2.0

package s3

import (
	"fmt"
	"math"
	"slices"
	"strconv"
	"strings"
	"time"
	"unicode/utf8"

	"github.com/3leaps/storageprims/storage"
)

const (
	// DefaultMaxKeys is the S3 default single-page listing bound.
	DefaultMaxKeys uint32 = 1_000
	// MaxSinglePutBytes is the 5 GiB single-part S3 PUT payload ceiling.
	MaxSinglePutBytes uint64 = 5 * 1024 * 1024 * 1024

	maxDelimiterBytes         = 1_024
	maxContinuationTokenBytes = 8_192
	streamReadChunkBytes      = 8 * 1024
)

func normalizePrefix(p *string) *string {
	if p == nil {
		return nil
	}
	trimmed := strings.Trim(*p, "/")
	if trimmed == "" {
		return nil
	}
	return &trimmed
}

func resolveRootPrefix(uriPath string, configuredRoot *string) (*string, *storage.StorageError) {
	uriCopy := uriPath
	uriRoot := normalizePrefix(&uriCopy)
	cfgRoot := normalizePrefix(configuredRoot)
	if uriRoot != nil && cfgRoot != nil {
		op := storage.OpConfigureProvider
		return nil, storage.NewInvalidArgumentError(
			&op,
			"target.root_prefix",
			"URI path and configured root prefix cannot both be set",
		)
	}
	if cfgRoot != nil {
		return cfgRoot, nil
	}
	return uriRoot, nil
}

func joinKey(rootPrefix *string, key string) string {
	trimmed := strings.TrimLeft(key, "/")
	if rootPrefix != nil && *rootPrefix != "" {
		return *rootPrefix + "/" + trimmed
	}
	return trimmed
}

func resolveKey(rootPrefix *string, key string, op *storage.StorageOperation) (string, *storage.StorageError) {
	if strings.TrimLeft(key, "/") == "" {
		return "", storage.NewInvalidArgumentError(op, "key", "object key must not be empty")
	}
	return joinKey(rootPrefix, key), nil
}

type copyLocation struct {
	bucket string
	key    string
	target string
}

func resolveCopyLocation(
	defaultBucket string,
	rootPrefix *string,
	rawValue string,
	field string,
) (copyLocation, *storage.StorageError) {
	op := storage.OpCopy
	if strings.HasPrefix(rawValue, "s3://") {
		uri, err := storage.ParseURI(rawValue)
		if err != nil {
			var se *storage.StorageError
			if ok := asStorageErr(err, &se); ok {
				return copyLocation{}, se
			}
			return copyLocation{}, storage.NewInvalidURIError(storage.SanitizeEndpoint(rawValue), "invalid S3 URI")
		}
		if uri.Provider != storage.ProviderS3 || uri.Container == nil || *uri.Container == "" {
			return copyLocation{}, storage.NewInvalidURIError(storage.SanitizeEndpoint(rawValue), "container or bucket name is empty")
		}
		if strings.TrimLeft(uri.Path, "/") == "" {
			return copyLocation{}, storage.NewInvalidArgumentError(&op, field, "object key must not be empty")
		}
		return copyLocation{
			bucket: *uri.Container,
			key:    uri.Path,
			target: uri.Path,
		}, nil
	}

	resolved, stErr := resolveKey(rootPrefix, rawValue, nil)
	if stErr != nil {
		return copyLocation{}, stErr
	}
	return copyLocation{
		bucket: defaultBucket,
		key:    resolved,
		target: rawValue,
	}, nil
}

func encodeCopySource(bucket, key string) string {
	var b strings.Builder
	b.Grow((len(bucket)+len(key))*3 + 1)
	encodeCopyComponent(&b, bucket)
	b.WriteByte('/')
	encodeCopyComponent(&b, key)
	return b.String()
}

func encodeCopyComponent(b *strings.Builder, s string) {
	const hexUpper = "0123456789ABCDEF"
	for i := 0; i < len(s); i++ {
		ch := s[i]
		if (ch >= 'A' && ch <= 'Z') || (ch >= 'a' && ch <= 'z') || (ch >= '0' && ch <= '9') {
			b.WriteByte(ch)
			continue
		}
		b.WriteByte('%')
		b.WriteByte(hexUpper[ch>>4])
		b.WriteByte(hexUpper[ch&0x0f])
	}
}

func startsWithURIScheme(s string) bool {
	idx := strings.Index(s, "://")
	if idx <= 0 {
		return false
	}
	scheme := s[:idx]
	b0 := scheme[0]
	if (b0 < 'A' || b0 > 'Z') && (b0 < 'a' || b0 > 'z') {
		return false
	}
	for i := 1; i < len(scheme); i++ {
		c := scheme[i]
		isAlphaNum := (c >= 'A' && c <= 'Z') || (c >= 'a' && c <= 'z') || (c >= '0' && c <= '9')
		if !isAlphaNum && c != '+' && c != '-' && c != '.' {
			return false
		}
	}
	return true
}

func resolveListPrefix(rootPrefix, callerPrefix *string) (*string, *storage.StorageError) {
	var cp string
	hasCaller := false
	if callerPrefix != nil {
		if strings.HasPrefix(*callerPrefix, "/") || startsWithURIScheme(*callerPrefix) {
			op := storage.OpList
			return nil, storage.NewInvalidArgumentError(&op, "prefix", "list prefix must be provider-relative")
		}
		if *callerPrefix != "" {
			cp = *callerPrefix
			hasCaller = true
		}
	}
	if rootPrefix != nil && *rootPrefix != "" {
		boundary := *rootPrefix + "/"
		if hasCaller {
			joined := boundary + cp
			return &joined, nil
		}
		return &boundary, nil
	}
	if hasCaller {
		return &cp, nil
	}
	return nil, nil
}

func stripRootPrefix(rootPrefix *string, key string) (string, *storage.StorageError) {
	if rootPrefix == nil || *rootPrefix == "" {
		return key, nil
	}
	boundary := *rootPrefix + "/"
	after, ok := strings.CutPrefix(key, boundary)
	if !ok {
		p := storage.ProviderS3
		op := storage.OpList
		return "", storage.NewOtherError(&p, &op, "S3 returned an object outside the configured list boundary", nil)
	}
	return after, nil
}

func normalizeMaxKeys(maxKeys *uint32) (*int32, *storage.StorageError) {
	if maxKeys == nil || *maxKeys == 0 {
		return nil, nil
	}
	if *maxKeys > uint32(math.MaxInt32) {
		op := storage.OpList
		return nil, storage.NewInvalidArgumentError(&op, "max_keys", "value exceeds the S3 request limit")
	}
	v := int32(*maxKeys) // #nosec G115 -- guarded by math.MaxInt32 above
	return &v, nil
}

func validateDelimiter(delimiter string) *storage.StorageError {
	op := storage.OpList
	if len(delimiter) < 1 || len(delimiter) > maxDelimiterBytes || !utf8.ValidString(delimiter) {
		return storage.NewInvalidArgumentError(&op, "delimiter", "delimiter must be 1..=1024 UTF-8 bytes with no control characters")
	}
	for i := 0; i < len(delimiter); i++ {
		b := delimiter[i]
		if b <= 0x1f || b == 0x7f {
			return storage.NewInvalidArgumentError(&op, "delimiter", "delimiter must be 1..=1024 UTF-8 bytes with no control characters")
		}
	}
	return nil
}

func validateContinuationToken(token *string) *storage.StorageError {
	if token == nil {
		return nil
	}
	if len(*token) < 1 || len(*token) > maxContinuationTokenBytes {
		op := storage.OpList
		return storage.NewInvalidArgumentError(&op, "continuation_token", "continuation token must be 1..=8192 bytes")
	}
	return nil
}

func isValidHeaderValueByte(b byte) bool {
	return b == '\t' || (b >= 0x20 && b <= 0x7e)
}

func isHTTPTchar(b byte) bool {
	if (b >= 'A' && b <= 'Z') || (b >= 'a' && b <= 'z') || (b >= '0' && b <= '9') {
		return true
	}
	switch b {
	case '!', '#', '$', '%', '&', '\'', '*', '+', '-', '.', '^', '_', '`', '|', '~':
		return true
	default:
		return false
	}
}

func validatePutHeaders(contentType *string, metadata map[string]string) *storage.StorageError {
	op := storage.OpPut
	if contentType != nil {
		ct := *contentType
		for i := 0; i < len(ct); i++ {
			if !isValidHeaderValueByte(ct[i]) {
				return storage.NewInvalidArgumentError(
					&op,
					"content_type",
					"content_type contains invalid or non-ASCII HTTP header bytes",
				)
			}
		}
	}
	if len(metadata) == 0 {
		return nil
	}
	keys := make([]string, 0, len(metadata))
	for k := range metadata {
		keys = append(keys, k)
	}
	slices.Sort(keys)

	seenLower := make(map[string]struct{}, len(keys))
	for _, k := range keys {
		if len(k) == 0 {
			return storage.NewInvalidArgumentError(
				&op,
				"metadata",
				"user metadata contains an invalid or non-ASCII HTTP header name or value",
			)
		}
		for i := 0; i < len(k); i++ {
			if !isHTTPTchar(k[i]) {
				return storage.NewInvalidArgumentError(
					&op,
					"metadata",
					"user metadata contains an invalid or non-ASCII HTTP header name or value",
				)
			}
		}
		v := metadata[k]
		for i := 0; i < len(v); i++ {
			if !isValidHeaderValueByte(v[i]) {
				return storage.NewInvalidArgumentError(
					&op,
					"metadata",
					"user metadata contains an invalid or non-ASCII HTTP header name or value",
				)
			}
		}
		folded := strings.ToLower(k)
		if _, dup := seenLower[folded]; dup {
			return storage.NewInvalidArgumentError(
				&op,
				"metadata",
				"user metadata contains duplicate case-insensitive header names",
			)
		}
		seenLower[folded] = struct{}{}
	}
	return nil
}

func validateMatchToken(token string) *storage.StorageError {
	op := storage.OpPut
	etag := strings.TrimPrefix(token, "W/")
	if len(etag) < 2 || etag[0] != '"' || etag[len(etag)-1] != '"' {
		return storage.NewInvalidArgumentError(&op, "precondition.match", "match token is not a valid S3 entity tag")
	}
	for i := 1; i < len(etag)-1; i++ {
		b := etag[i]
		if b != 0x21 && (b < 0x23 || b > 0x7e) {
			return storage.NewInvalidArgumentError(&op, "precondition.match", "match token is not a valid S3 entity tag")
		}
	}
	return nil
}

func isStrongETag(token string) bool {
	if len(token) < 3 || len(token) > 128 || token[0] != '"' || token[len(token)-1] != '"' {
		return false
	}
	for i := 1; i < len(token)-1; i++ {
		b := token[i]
		if b != 0x21 && (b < 0x23 || b > 0x7e) {
			return false
		}
	}
	return true
}

func observedNativeVersion(v *string) *string {
	if v == nil || strings.EqualFold(*v, "null") {
		return nil
	}
	cp := *v
	return &cp
}

type parsedContentRange struct {
	window    storage.ByteWindow
	totalSize *uint64
}

func parseContentRange(raw string) (parsedContentRange, bool) {
	rest, ok := strings.CutPrefix(strings.TrimSpace(raw), "bytes ")
	if !ok {
		return parsedContentRange{}, false
	}
	rangePart, totalPart, ok := strings.Cut(rest, "/")
	if !ok {
		return parsedContentRange{}, false
	}
	startStr, endStr, ok := strings.Cut(rangePart, "-")
	if !ok {
		return parsedContentRange{}, false
	}
	start, err := strconv.ParseUint(startStr, 10, 64)
	if err != nil {
		return parsedContentRange{}, false
	}
	end, err := strconv.ParseUint(endStr, 10, 64)
	if err != nil || end < start {
		return parsedContentRange{}, false
	}
	var totalPtr *uint64
	if totalPart != "*" {
		total, err := strconv.ParseUint(totalPart, 10, 64)
		if err != nil || total == 0 || end >= total {
			return parsedContentRange{}, false
		}
		totalPtr = &total
	}
	return parsedContentRange{
		window:    storage.ByteWindow{Start: start, End: end},
		totalSize: totalPtr,
	}, true
}

func parseRetryAfterValue(raw string) *time.Duration {
	if raw == "" {
		return nil
	}
	start := -1
	end := -1
	for i := 0; i < len(raw); i++ {
		if raw[i] >= '0' && raw[i] <= '9' {
			if start < 0 {
				start = i
			}
			end = i + 1
		} else if start >= 0 {
			break
		}
	}
	if start < 0 {
		return nil
	}
	secs, err := strconv.ParseUint(raw[start:end], 10, 64)
	if err != nil || secs > uint64(math.MaxInt64/int64(time.Second)) {
		return nil
	}
	d := time.Duration(secs) * time.Second // #nosec G115 -- guarded above
	return &d
}

func formatTargetIdentity(endpoint *string, bucket string, rootPrefix *string) string {
	ep := "aws"
	if endpoint != nil && *endpoint != "" {
		ep = storage.SanitizeEndpoint(*endpoint)
	}
	rp := ""
	if rootPrefix != nil {
		rp = *rootPrefix
	}
	return fmt.Sprintf("s3|%s|%s|%s", ep, bucket, rp)
}
