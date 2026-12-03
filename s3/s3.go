// SPDX-License-Identifier: MIT OR Apache-2.0

package s3

import (
	"bytes"
	"context"
	"errors"
	"fmt"
	"io"
	"maps"
	"math"
	"net/http"
	"strings"
	"sync/atomic"
	"time"

	"github.com/3leaps/storageprims/storage"
	"github.com/aws/aws-sdk-go-v2/aws"
	v4 "github.com/aws/aws-sdk-go-v2/aws/signer/v4"
	"github.com/aws/aws-sdk-go-v2/service/s3"
)

// Provider is the pure-Go S3 and S3-compatible storage provider (ADR-0005).
// Its formatting sanitizes endpoint userinfo and omits credentials and
// selectors; its error chains never disclose raw SDK errors or root prefixes.
type Provider struct {
	client           *s3.Client
	guardedClient    *s3.Client
	bucket           string
	rootPrefix       *string
	endpoint         *string
	credentialSource storage.CredentialSourceKind
}

// S3Provider aliases Provider for naming parity with Rust storageprims-s3.
type S3Provider = Provider

// FromURI constructs a Provider from a parsed s3:// StorageURI and ProviderConfig.
func FromURI(ctx context.Context, uri storage.StorageURI, cfg storage.ProviderConfig) (*Provider, error) {
	op := storage.OpConfigureProvider
	if uri.Provider != storage.ProviderS3 {
		return nil, storage.NewInvalidArgumentError(&op, storage.SanitizeEndpoint(uri.Raw), "expected an s3:// URI")
	}
	var bucket string
	switch {
	case uri.Container != nil && *uri.Container != "":
		bucket = *uri.Container
	case cfg.Target.Container != nil && *cfg.Target.Container != "":
		bucket = *cfg.Target.Container
	default:
		return nil, storage.NewInvalidArgumentError(&op, storage.SanitizeEndpoint(uri.Raw), "S3 provider requires a bucket/container")
	}
	rootPrefix, stErr := resolveRootPrefix(uri.Path, cfg.Target.RootPrefix)
	if stErr != nil {
		return nil, stErr
	}
	return fromParts(ctx, bucket, rootPrefix, cfg)
}

// FromConfig constructs a Provider directly from a canonical ProviderConfig.
func FromConfig(ctx context.Context, cfg storage.ProviderConfig) (*Provider, error) {
	op := storage.OpConfigureProvider
	if cfg.Provider != storage.ProviderS3 {
		return nil, storage.NewInvalidArgumentError(&op, string(cfg.Provider), "provider config is not for S3")
	}
	if cfg.Target.Container == nil || *cfg.Target.Container == "" {
		return nil, storage.NewInvalidArgumentError(&op, "target.container", "S3 provider requires a bucket/container")
	}
	rootPrefix := normalizePrefix(cfg.Target.RootPrefix)
	return fromParts(ctx, *cfg.Target.Container, rootPrefix, cfg)
}

// New aliases FromConfig.
func New(ctx context.Context, cfg storage.ProviderConfig) (*Provider, error) {
	return FromConfig(ctx, cfg)
}

func fromParts(
	ctx context.Context,
	bucket string,
	rootPrefix *string,
	cfg storage.ProviderConfig,
) (*Provider, error) {
	awsCfg, stErr := loadAWSConfig(ctx, cfg)
	if stErr != nil {
		return nil, stErr
	}
	regular, guarded := buildS3Clients(awsCfg, cfg.Target)
	var epCopy *string
	if cfg.Target.Endpoint != nil && *cfg.Target.Endpoint != "" {
		ep := *cfg.Target.Endpoint
		epCopy = &ep
	} else if base := regular.Options().BaseEndpoint; base != nil && *base != "" {
		ep := *base
		epCopy = &ep
	}
	return &Provider{
		client:           regular,
		guardedClient:    guarded,
		bucket:           bucket,
		rootPrefix:       rootPrefix,
		endpoint:         epCopy,
		credentialSource: storage.CredentialKindFromConfig(cfg.Credentials),
	}, nil
}

// Bucket returns the configured bucket name.
func (p *Provider) Bucket() string {
	if p == nil {
		return ""
	}
	return p.bucket
}

// RootPrefix returns the normalized root prefix, if configured.
func (p *Provider) RootPrefix() (string, bool) {
	if p == nil || p.rootPrefix == nil {
		return "", false
	}
	return *p.rootPrefix, true
}

func (p *Provider) String() string {
	if p == nil {
		return "<nil>"
	}
	ep := "<nil>"
	if p.endpoint != nil {
		ep = fmt.Sprintf("%q", storage.SanitizeEndpoint(*p.endpoint))
	}
	rp := "<nil>"
	if p.rootPrefix != nil {
		rp = fmt.Sprintf("%q", *p.rootPrefix)
	}
	return fmt.Sprintf(
		"S3Provider{bucket:%q, root_prefix:%s, endpoint:%s, credential_source:%q}",
		p.bucket,
		rp,
		ep,
		p.credentialSource.Mode,
	)
}

func (p *Provider) GoString() string { return p.String() }

func (p *Provider) ProviderKind() storage.ProviderKind { return storage.ProviderS3 }

func (p *Provider) Capabilities() []storage.Capability {
	return []storage.Capability{
		storage.CapDelimiterListing,
		storage.CapCredentialProbe,
		storage.CapConditionalPut,
		storage.CapGuardedRead,
	}
}

func (p *Provider) ReadResponses() storage.ReadResponseProvider      { return p }
func (p *Provider) AdmittedPuts() storage.AdmittedPutProvider        { return p }
func (p *Provider) GuardedReads() storage.GuardedReadProvider        { return p }
func (p *Provider) DelimiterLists() storage.DelimiterListingProvider { return p }

func ensureCtx(ctx context.Context) context.Context {
	if ctx == nil {
		return context.Background()
	}
	return ctx
}

// List enumerates a single page of objects matching options.Prefix within the
// configured bucket and root prefix (DDR-0003).
func (p *Provider) List(ctx context.Context, options storage.ListOptions) (storage.ListResult, error) {
	ctx = ensureCtx(ctx)
	wirePrefix, stErr := resolveListPrefix(p.rootPrefix, options.Prefix)
	if stErr != nil {
		return storage.ListResult{}, stErr
	}
	maxKeys, stErr := normalizeMaxKeys(options.MaxKeys)
	if stErr != nil {
		return storage.ListResult{}, stErr
	}

	capture := &httpResponseCapture{}
	resp, err := p.client.ListObjectsV2(ctx, &s3.ListObjectsV2Input{
		Bucket:            aws.String(p.bucket),
		Prefix:            wirePrefix,
		ContinuationToken: options.ContinuationToken,
		MaxKeys:           maxKeys,
	}, s3.WithAPIOptions(captureMiddlewareOption(capture)))
	if err != nil {
		if options.ContinuationToken != nil {
			info := extractSDKError(err, capture)
			if info.class == sdkClassService && (info.code == "InvalidArgument" || info.code == "InvalidRequest" || info.code == "InvalidToken") {
				op := storage.OpList
				return storage.ListResult{}, storage.NewInvalidArgumentError(&op, "continuation_token", "provider rejected the continuation token")
			}
		}
		return storage.ListResult{}, mapSDKError(storage.OpList, options.Prefix, &p.bucket, err, capture)
	}

	objects := make([]storage.ObjectSummary, 0, len(resp.Contents))
	for _, item := range resp.Contents {
		if item.Key == nil {
			if p.rootPrefix != nil {
				prov := storage.ProviderS3
				op := storage.OpList
				return storage.ListResult{}, storage.NewOtherError(&prov, &op, "S3 returned a list entry without an object key", nil)
			}
			continue
		}
		projected, stripErr := stripRootPrefix(p.rootPrefix, *item.Key)
		if stripErr != nil {
			return storage.ListResult{}, stripErr
		}
		var sz uint64
		if item.Size != nil && *item.Size > 0 {
			sz = uint64(*item.Size) // #nosec G115 -- guarded > 0
		}
		var lastMod *string
		if item.LastModified != nil {
			lm := item.LastModified.UTC().Format(time.RFC3339Nano)
			lastMod = &lm
		}
		var etag *string
		if item.ETag != nil {
			et := *item.ETag
			etag = &et
		}
		objects = append(objects, storage.ObjectSummary{
			Path:         projected,
			Size:         sz,
			ETag:         etag,
			ContentType:  nil,
			LastModified: lastMod,
		})
	}

	isTruncated := resp.IsTruncated != nil && *resp.IsTruncated
	var nextToken *string
	if resp.NextContinuationToken != nil {
		nt := *resp.NextContinuationToken
		nextToken = &nt
	}
	return storage.ListResult{
		Objects:           objects,
		ContinuationToken: nextToken,
		IsTruncated:       isTruncated,
	}, nil
}

// SupportsDelimiter reports without I/O whether delimiter satisfies S3 delimiter rules.
func (p *Provider) SupportsDelimiter(delimiter string) bool {
	return validateDelimiter(delimiter) == nil
}

// ListDelimited returns one native delimiter-grouped page and enforces whole-page
// containment and truncation invariants (DDR-0010).
func (p *Provider) ListDelimited(ctx context.Context, request storage.DelimiterListRequest) (storage.DelimiterListResult, error) {
	ctx = ensureCtx(ctx)
	if stErr := validateDelimiter(request.Delimiter); stErr != nil {
		return storage.DelimiterListResult{}, stErr
	}
	if stErr := validateContinuationToken(request.ContinuationToken); stErr != nil {
		return storage.DelimiterListResult{}, stErr
	}
	wirePrefix, stErr := resolveListPrefix(p.rootPrefix, request.Prefix)
	if stErr != nil {
		return storage.DelimiterListResult{}, stErr
	}
	maxKeys, stErr := normalizeMaxKeys(request.MaxKeys)
	if stErr != nil {
		return storage.DelimiterListResult{}, stErr
	}

	capture := &httpResponseCapture{}
	resp, err := p.client.ListObjectsV2(ctx, &s3.ListObjectsV2Input{
		Bucket:            aws.String(p.bucket),
		Prefix:            wirePrefix,
		Delimiter:         aws.String(request.Delimiter),
		ContinuationToken: request.ContinuationToken,
		MaxKeys:           maxKeys,
	}, s3.WithAPIOptions(captureMiddlewareOption(capture)))
	if err != nil {
		if request.ContinuationToken != nil {
			info := extractSDKError(err, capture)
			if info.class == sdkClassService && (info.code == "InvalidArgument" || info.code == "InvalidRequest" || info.code == "InvalidToken") {
				op := storage.OpList
				return storage.DelimiterListResult{}, storage.NewInvalidArgumentError(&op, "continuation_token", "provider rejected the continuation token")
			}
		}
		return storage.DelimiterListResult{}, mapSDKError(storage.OpList, request.Prefix, &p.bucket, err, capture)
	}

	prov := storage.ProviderS3
	op := storage.OpList
	otherFail := func(detail string) (storage.DelimiterListResult, error) {
		return storage.DelimiterListResult{}, storage.NewOtherError(&prov, &op, detail, nil)
	}

	if resp.IsTruncated == nil {
		return otherFail("S3 returned a delimiter page without a truncation flag")
	}
	isTruncated := *resp.IsTruncated
	hasNextToken := resp.NextContinuationToken != nil
	if isTruncated != hasNextToken {
		return otherFail("S3 returned an inconsistent delimiter-listing continuation pair")
	}
	var nextToken *string
	if resp.NextContinuationToken != nil {
		nt := *resp.NextContinuationToken
		if len(nt) < 1 || len(nt) > maxContinuationTokenBytes {
			return otherFail("S3 returned an invalid delimiter-listing continuation token")
		}
		nextToken = &nt
	}

	pageBound := uint64(DefaultMaxKeys)
	if request.MaxKeys != nil && *request.MaxKeys > 0 {
		pageBound = uint64(*request.MaxKeys)
	}
	totalRows := uint64(len(resp.Contents)) + uint64(len(resp.CommonPrefixes))
	if totalRows > pageBound {
		return otherFail("S3 returned more delimiter-page rows than requested")
	}

	callerPref := ""
	if request.Prefix != nil {
		callerPref = *request.Prefix
	}

	objects := make([]storage.ObjectSummary, 0, len(resp.Contents))
	seenObjects := make(map[string]struct{}, len(resp.Contents))
	for _, item := range resp.Contents {
		if item.Key == nil {
			return otherFail("S3 returned a delimiter entry without an object key")
		}
		projected, stripErr := stripRootPrefix(p.rootPrefix, *item.Key)
		if stripErr != nil {
			return storage.DelimiterListResult{}, stripErr
		}
		if callerPref != "" && !strings.HasPrefix(projected, callerPref) {
			return otherFail("S3 returned an object outside the requested prefix")
		}
		seenObjects[projected] = struct{}{}
		var sz uint64
		if item.Size != nil && *item.Size > 0 {
			sz = uint64(*item.Size) // #nosec G115 -- guarded > 0
		}
		var lastMod *string
		if item.LastModified != nil {
			lm := item.LastModified.UTC().Format(time.RFC3339Nano)
			lastMod = &lm
		}
		var etag *string
		if item.ETag != nil {
			et := *item.ETag
			etag = &et
		}
		objects = append(objects, storage.ObjectSummary{
			Path:         projected,
			Size:         sz,
			ETag:         etag,
			ContentType:  nil,
			LastModified: lastMod,
		})
	}

	commonPrefixes := make([]string, 0, len(resp.CommonPrefixes))
	for _, cp := range resp.CommonPrefixes {
		if cp.Prefix == nil {
			return otherFail("S3 returned a common-prefix row without a prefix")
		}
		projected, stripErr := stripRootPrefix(p.rootPrefix, *cp.Prefix)
		if stripErr != nil {
			return storage.DelimiterListResult{}, stripErr
		}
		if projected == "" {
			return otherFail("S3 returned an empty projected common prefix")
		}
		if callerPref != "" && !strings.HasPrefix(projected, callerPref) {
			return otherFail("S3 returned a common prefix outside the requested prefix")
		}
		if _, collision := seenObjects[projected]; collision {
			return otherFail("S3 returned the same path as an object and common prefix")
		}
		commonPrefixes = append(commonPrefixes, projected)
	}

	return storage.DelimiterListResult{
		Objects:           objects,
		CommonPrefixes:    commonPrefixes,
		ContinuationToken: nextToken,
		IsTruncated:       isTruncated,
	}, nil
}

// Head retrieves object metadata without downloading payload bytes.
func (p *Provider) Head(ctx context.Context, key string) (storage.ObjectMetadata, error) {
	ctx = ensureCtx(ctx)
	resolved, stErr := resolveKey(p.rootPrefix, key, nil)
	if stErr != nil {
		return storage.ObjectMetadata{}, stErr
	}
	capture := &httpResponseCapture{}
	resp, err := p.client.HeadObject(ctx, &s3.HeadObjectInput{
		Bucket: aws.String(p.bucket),
		Key:    aws.String(resolved),
	}, s3.WithAPIOptions(captureMiddlewareOption(capture)))
	if err != nil {
		return storage.ObjectMetadata{}, mapSDKError(storage.OpHead, &key, &p.bucket, err, capture)
	}
	var sz uint64
	if resp.ContentLength != nil && *resp.ContentLength > 0 {
		sz = uint64(*resp.ContentLength) // #nosec G115 -- guarded > 0
	}
	var lastMod *string
	if resp.LastModified != nil {
		lm := resp.LastModified.UTC().Format(time.RFC3339Nano)
		lastMod = &lm
	}
	var meta map[string]string
	if len(resp.Metadata) > 0 {
		meta = maps.Clone(resp.Metadata)
	}
	return storage.ObjectMetadata{
		Path:         key,
		Size:         sz,
		ETag:         cloneStrPtr(resp.ETag),
		ContentType:  cloneStrPtr(resp.ContentType),
		LastModified: lastMod,
		Metadata:     meta,
	}, nil
}

// Get streams the current object payload.
func (p *Provider) Get(ctx context.Context, key string) (io.ReadCloser, error) {
	ctx = ensureCtx(ctx)
	resolved, stErr := resolveKey(p.rootPrefix, key, nil)
	if stErr != nil {
		return nil, stErr
	}
	capture := &httpResponseCapture{}
	resp, err := p.client.GetObject(ctx, &s3.GetObjectInput{
		Bucket: aws.String(p.bucket),
		Key:    aws.String(resolved),
	}, s3.WithAPIOptions(captureMiddlewareOption(capture)))
	if err != nil {
		return nil, mapSDKError(storage.OpGet, &key, &p.bucket, err, capture)
	}
	contentLen, szErr := extractNonNegativeLength(resp.ContentLength, capture, storage.OpGet)
	if szErr != nil {
		_ = resp.Body.Close()
		return nil, szErr
	}
	return newDeclaredLengthReadCloser(resp.Body, contentLen, nil), nil
}

// GetRange streams a byte window of the current object.
func (p *Provider) GetRange(ctx context.Context, request storage.GetRangeRequest) (io.ReadCloser, error) {
	ctx = ensureCtx(ctx)
	op := storage.OpGetRange
	if request.Length == 0 {
		return nil, storage.NewInvalidArgumentError(&op, "length", "range length must be greater than zero")
	}
	if request.Length-1 > math.MaxUint64-request.Offset {
		return nil, storage.NewInvalidArgumentError(&op, "length", "requested range overflows u64")
	}
	end := request.Offset + (request.Length - 1)
	resolved, stErr := resolveKey(p.rootPrefix, request.Key, nil)
	if stErr != nil {
		return nil, stErr
	}
	rangeHeader := fmt.Sprintf("bytes=%d-%d", request.Offset, end)
	capture := &httpResponseCapture{}
	target := request.Key
	resp, err := p.client.GetObject(ctx, &s3.GetObjectInput{
		Bucket: aws.String(p.bucket),
		Key:    aws.String(resolved),
		Range:  aws.String(rangeHeader),
	}, s3.WithAPIOptions(captureMiddlewareOption(capture)))
	if err != nil {
		return nil, mapSDKError(op, &target, &p.bucket, err, capture)
	}
	contentLen, szErr := extractNonNegativeLength(resp.ContentLength, capture, op)
	if szErr != nil {
		_ = resp.Body.Close()
		return nil, szErr
	}
	return newDeclaredLengthReadCloser(resp.Body, contentLen, nil), nil
}

// Put uploads a single-part object stream (<= 5 GiB), using single-attempt
// dispatch (aws.NopRetryer) whenever a PutPrecondition is set (ADR-0005 Guardrail 3).
func (p *Provider) Put(ctx context.Context, key string, body io.Reader, options storage.PutOptions) (storage.PutResult, error) {
	ctx = ensureCtx(ctx)
	op := storage.OpPut
	resolved, stErr := resolveKey(p.rootPrefix, key, nil)
	if stErr != nil {
		return storage.PutResult{}, stErr
	}
	if options.ContentLength == nil {
		return storage.PutResult{}, storage.NewInvalidArgumentError(
			&op,
			"content_length",
			"S3 uploads require a known content length for streamed request bodies",
		)
	}
	contentLength := *options.ContentLength
	if contentLength > MaxSinglePutBytes {
		return storage.PutResult{}, storage.NewInvalidArgumentError(
			&op,
			"content_length",
			"content length exceeds the 5 GiB S3 single-PUT limit",
		)
	}
	if stErr := validatePutHeaders(options.ContentType, options.Metadata); stErr != nil {
		return storage.PutResult{}, stErr
	}

	var (
		ifMatch     *string
		ifNoneMatch *string
	)
	preMode := options.Precondition.Mode()
	switch preMode {
	case storage.PreconditionModeNone:
	case storage.PreconditionModeMustNotExist:
		star := "*"
		ifNoneMatch = &star
	case storage.PreconditionModeMatch:
		tok := options.Precondition.Token()
		if stErr := validateMatchToken(tok); stErr != nil {
			return storage.PutResult{}, stErr
		}
		ifMatch = &tok
	default:
		return storage.PutResult{}, storage.NewInvalidArgumentError(&op, "precondition", "unsupported put precondition")
	}

	if body == nil {
		return storage.PutResult{}, storage.NewInvalidArgumentError(&op, "body", "put body reader must not be nil")
	}
	var (
		stream io.Reader
		pbr    *putBodyReader
	)
	if contentLength == 0 {
		// Verify empty body before network I/O, looping across (0, nil) reads.
		var probe [1]byte
		for {
			if err := ctx.Err(); err != nil {
				return storage.PutResult{}, storage.NewIOError(&op, errors.New("put cancelled before request dispatch"))
			}
			pn, perr := body.Read(probe[:])
			if pn < 0 {
				return storage.PutResult{}, storage.NewIOError(&op, errors.New("put body read failed"))
			}
			if pn > 0 {
				return storage.PutResult{}, storage.NewInvalidArgumentError(&op, "content_length", "stream exceeded declared content_length")
			}
			if errors.Is(perr, io.EOF) {
				break
			}
			if perr != nil {
				return storage.PutResult{}, storage.NewIOError(&op, errors.New("put body read failed"))
			}
		}
		stream = bytes.NewReader(nil)
	} else {
		pbr = newPutBodyReader(body, contentLength)
		defer func() { _ = pbr.Close() }()
		stream = pbr
	}

	clInt64 := int64(contentLength) // #nosec G115 -- guarded <= 5 GiB above
	input := &s3.PutObjectInput{
		Bucket:        aws.String(p.bucket),
		Key:           aws.String(resolved),
		Body:          stream,
		ContentLength: &clInt64,
		ContentType:   options.ContentType,
		IfMatch:       ifMatch,
		IfNoneMatch:   ifNoneMatch,
	}
	if len(options.Metadata) > 0 {
		input.Metadata = maps.Clone(options.Metadata)
	}

	client := p.client
	if preMode != storage.PreconditionModeNone || contentLength > 0 {
		client = p.guardedClient
	}

	capture := &httpResponseCapture{}
	resp, err := client.PutObject(
		ctx,
		input,
		s3.WithAPIOptions(
			v4.SwapComputePayloadSHA256ForUnsignedPayloadMiddleware,
			captureMiddlewareOption(capture),
		),
	)
	if err != nil {
		return storage.PutResult{}, mapPutError(key, p.bucket, preMode, err, capture)
	}
	sz := contentLength
	return storage.PutResult{
		Path: key,
		ETag: cloneStrPtr(resp.ETag),
		Size: &sz,
	}, nil
}

// Delete removes key idempotently.
func (p *Provider) Delete(ctx context.Context, key string) error {
	ctx = ensureCtx(ctx)
	resolved, stErr := resolveKey(p.rootPrefix, key, nil)
	if stErr != nil {
		return stErr
	}
	capture := &httpResponseCapture{}
	_, err := p.client.DeleteObject(ctx, &s3.DeleteObjectInput{
		Bucket: aws.String(p.bucket),
		Key:    aws.String(resolved),
	}, s3.WithAPIOptions(captureMiddlewareOption(capture)))
	if err != nil {
		return mapSDKError(storage.OpDelete, &key, &p.bucket, err, capture)
	}
	return nil
}

// Copy copies within the same bucket via native S3 CopyObject or relays across
// buckets via streamed GetObject + PutObject.
func (p *Provider) Copy(ctx context.Context, request storage.CopyRequest) (storage.CopyResult, error) {
	ctx = ensureCtx(ctx)
	src, stErr := resolveCopyLocation(p.bucket, p.rootPrefix, request.Source, "source")
	if stErr != nil {
		return storage.CopyResult{}, stErr
	}
	dst, stErr := resolveCopyLocation(p.bucket, p.rootPrefix, request.Destination, "destination")
	if stErr != nil {
		return storage.CopyResult{}, stErr
	}

	if src.bucket == dst.bucket {
		copySource := encodeCopySource(src.bucket, src.key)
		capture := &httpResponseCapture{}
		resp, err := p.client.CopyObject(ctx, &s3.CopyObjectInput{
			Bucket:     aws.String(dst.bucket),
			Key:        aws.String(dst.key),
			CopySource: aws.String(copySource),
		}, s3.WithAPIOptions(captureMiddlewareOption(capture)))
		if err != nil {
			return storage.CopyResult{}, mapSDKError(storage.OpCopy, &dst.target, &dst.bucket, err, capture)
		}
		var dstETag *string
		if resp.CopyObjectResult != nil && resp.CopyObjectResult.ETag != nil {
			dstETag = cloneStrPtr(resp.CopyObjectResult.ETag)
		}
		return storage.CopyResult{
			Source:          request.Source,
			Destination:     request.Destination,
			Strategy:        storage.CopyStrategyNative,
			BytesCopied:     nil,
			DestinationETag: dstETag,
		}, nil
	}

	getCapture := &httpResponseCapture{}
	getResp, err := p.client.GetObject(ctx, &s3.GetObjectInput{
		Bucket: aws.String(src.bucket),
		Key:    aws.String(src.key),
	}, s3.WithAPIOptions(captureMiddlewareOption(getCapture)))
	if err != nil {
		return storage.CopyResult{}, mapSDKError(storage.OpGet, &src.target, &src.bucket, err, getCapture)
	}
	defer func() { _ = getResp.Body.Close() }()

	var (
		clPtr  *int64
		copied *uint64
	)
	if getResp.ContentLength != nil && *getResp.ContentLength >= 0 {
		cl := *getResp.ContentLength
		clPtr = &cl
		u := uint64(cl) // #nosec G115 -- guarded >= 0
		copied = &u
	}

	putCapture := &httpResponseCapture{}
	putResp, err := p.guardedClient.PutObject(
		ctx,
		&s3.PutObjectInput{
			Bucket:        aws.String(dst.bucket),
			Key:           aws.String(dst.key),
			Body:          getResp.Body,
			ContentLength: clPtr,
		},
		s3.WithAPIOptions(
			v4.SwapComputePayloadSHA256ForUnsignedPayloadMiddleware,
			captureMiddlewareOption(putCapture),
		),
	)
	if err != nil {
		return storage.CopyResult{}, mapSDKError(storage.OpPut, &dst.target, &dst.bucket, err, putCapture)
	}
	return storage.CopyResult{
		Source:          request.Source,
		Destination:     request.Destination,
		Strategy:        storage.CopyStrategyRelay,
		BytesCopied:     copied,
		DestinationETag: cloneStrPtr(putResp.ETag),
	}, nil
}

// Probe checks reachability of the configured S3 bucket via HeadBucket (ADR-0001).
func (p *Provider) Probe(ctx context.Context) (storage.ProbeResult, error) {
	ctx = ensureCtx(ctx)
	start := time.Now()
	capture := &httpResponseCapture{}
	_, err := p.client.HeadBucket(ctx, &s3.HeadBucketInput{
		Bucket: aws.String(p.bucket),
	}, s3.WithAPIOptions(captureMiddlewareOption(capture)))
	if err != nil {
		return storage.ProbeResult{}, mapSDKError(storage.OpProbe, nil, &p.bucket, err, capture)
	}
	elapsedMs := time.Since(start).Milliseconds()
	var latencyMs uint64
	if elapsedMs > 0 {
		latencyMs = uint64(elapsedMs) // #nosec G115 -- elapsedMs > 0 verified above
	}
	var sanitizedEp *string
	if p.endpoint != nil {
		s := storage.SanitizeEndpoint(*p.endpoint)
		sanitizedEp = &s
	}
	return storage.ProbeResult{
		Provider:         storage.ProviderS3,
		Endpoint:         sanitizedEp,
		CredentialSource: p.credentialSource,
		Scope:            storage.ProbeScopeConfiguredContainer,
		ProbeMethod:      "s3:HeadBucket",
		LatencyMs:        latencyMs,
		Capabilities:     p.Capabilities(),
	}, nil
}

// GuardedReadTargetIdentity returns the canonical sanitized target identity string.
func (p *Provider) GuardedReadTargetIdentity() string {
	return formatTargetIdentity(p.endpoint, p.bucket, p.rootPrefix)
}

// BindGuardedRead validates and binds selector to this provider target and key.
func (p *Provider) BindGuardedRead(key string, selector storage.SourceSelector) (storage.GuardedReadSelection, error) {
	return storage.BindGuardedReadSelection(p.GuardedReadTargetIdentity(), key, selector)
}

// ObserveSource performs an uncached single-attempt HEAD observation on key.
func (p *Provider) ObserveSource(ctx context.Context, key string) (storage.SourceObservation, error) {
	ctx = ensureCtx(ctx)
	resolved, stErr := resolveKey(p.rootPrefix, key, nil)
	if stErr != nil {
		return storage.SourceObservation{}, stErr
	}
	capture := &httpResponseCapture{}
	resp, err := p.guardedClient.HeadObject(ctx, &s3.HeadObjectInput{
		Bucket: aws.String(p.bucket),
		Key:    aws.String(resolved),
	}, s3.WithAPIOptions(captureMiddlewareOption(capture)))
	if err != nil {
		return storage.SourceObservation{}, mapCurrentReadSDKError(storage.OpObserveSource, key, p.bucket, err, capture)
	}
	if (resp.DeleteMarker != nil && *resp.DeleteMarker) || capture.deleteMarker {
		return storage.SourceObservation{}, storage.NewNotFoundError(storage.ProviderS3, storage.OpObserveSource, key)
	}
	totalSize, szErr := extractNonNegativeLength(resp.ContentLength, capture, storage.OpObserveSource)
	if szErr != nil {
		return storage.SourceObservation{}, szErr
	}
	var lastMod *string
	if resp.LastModified != nil {
		lm := resp.LastModified.UTC().Format(time.RFC3339Nano)
		lastMod = &lm
	}
	var meta map[string]string
	if len(resp.Metadata) > 0 {
		meta = maps.Clone(resp.Metadata)
	}
	return storage.SourceObservation{
		Receipt: storage.SourceReceipt{
			Path:          key,
			NativeVersion: observedNativeVersion(resp.VersionId),
			Validator:     cloneStrPtr(resp.ETag),
			TotalSize:     totalSize,
		},
		ContentType:  cloneStrPtr(resp.ContentType),
		LastModified: lastMod,
		Metadata:     meta,
	}, nil
}

// GuardedHead verifies selection via a single-attempt conditional/versioned HEAD.
func (p *Provider) GuardedHead(ctx context.Context, selection storage.GuardedReadSelection) (storage.SourceReceipt, error) {
	ctx = ensureCtx(ctx)
	op := storage.OpGuardedHead
	key := selection.Key()
	if err := selection.ValidateFor(p.GuardedReadTargetIdentity(), key, op); err != nil {
		return storage.SourceReceipt{}, err
	}
	resolved, stErr := resolveKey(p.rootPrefix, key, &op)
	if stErr != nil {
		return storage.SourceReceipt{}, stErr
	}
	sel := selection.Selector()
	input := &s3.HeadObjectInput{
		Bucket: aws.String(p.bucket),
		Key:    aws.String(resolved),
	}
	applySelectorToHead(input, sel)

	capture := &httpResponseCapture{}
	resp, err := p.guardedClient.HeadObject(ctx, input, s3.WithAPIOptions(captureMiddlewareOption(capture)))
	if err != nil {
		return storage.SourceReceipt{}, mapGuardedSDKError(op, key, p.bucket, sel.Kind(), err, capture)
	}
	if (resp.DeleteMarker != nil && *resp.DeleteMarker) || capture.deleteMarker {
		return storage.SourceReceipt{}, storage.NewNotFoundError(storage.ProviderS3, op, key)
	}
	totalSize, szErr := extractNonNegativeLength(resp.ContentLength, capture, op)
	if szErr != nil {
		return storage.SourceReceipt{}, szErr
	}
	receipt, recErr := checkedReceipt(key, sel, resp.VersionId, resp.ETag, totalSize, nil, nil, op)
	if recErr != nil {
		return storage.SourceReceipt{}, recErr
	}
	return receipt, nil
}

// GuardedGet opens a whole-object guarded stream with same-response receipt verification.
func (p *Provider) GuardedGet(ctx context.Context, selection storage.GuardedReadSelection) (*storage.GuardedReadResponse, error) {
	ctx = ensureCtx(ctx)
	op := storage.OpGuardedGet
	key := selection.Key()
	if err := selection.ValidateFor(p.GuardedReadTargetIdentity(), key, op); err != nil {
		return nil, err
	}
	resolved, stErr := resolveKey(p.rootPrefix, key, &op)
	if stErr != nil {
		return nil, stErr
	}
	sel := selection.Selector()
	input := &s3.GetObjectInput{
		Bucket: aws.String(p.bucket),
		Key:    aws.String(resolved),
	}
	applySelectorToGet(input, sel)

	capture := &httpResponseCapture{}
	resp, err := p.guardedClient.GetObject(ctx, input, s3.WithAPIOptions(captureMiddlewareOption(capture)))
	if err != nil {
		return nil, mapGuardedSDKError(op, key, p.bucket, sel.Kind(), err, capture)
	}
	if (resp.DeleteMarker != nil && *resp.DeleteMarker) || capture.deleteMarker {
		_ = resp.Body.Close()
		return nil, storage.NewNotFoundError(storage.ProviderS3, op, key)
	}
	totalSize, retWindow, valErr := validateFullGetResponse(resp.ContentLength, capture, op)
	if valErr != nil {
		_ = resp.Body.Close()
		return nil, valErr
	}
	receipt, recErr := checkedReceipt(key, sel, resp.VersionId, resp.ETag, totalSize, nil, retWindow, op)
	if recErr != nil {
		_ = resp.Body.Close()
		return nil, recErr
	}
	return &storage.GuardedReadResponse{
		Receipt: receipt,
		Reader:  newDeclaredLengthReadCloser(resp.Body, totalSize, nil),
	}, nil
}

// GuardedGetRange opens a byte-range guarded stream with Content-Range verification (DDR-0008).
func (p *Provider) GuardedGetRange(ctx context.Context, request storage.GuardedRangeRequest) (*storage.GuardedReadResponse, error) {
	ctx = ensureCtx(ctx)
	op := storage.OpGuardedGetRange
	if request.Length == 0 {
		return nil, storage.NewInvalidArgumentError(&op, "length", "range length must be greater than zero")
	}
	if request.Length-1 > math.MaxUint64-request.Offset {
		return nil, storage.NewInvalidArgumentError(&op, "length", "requested range overflows u64")
	}
	requestedEnd := request.Offset + (request.Length - 1)
	key := request.Selection.Key()
	if err := request.Selection.ValidateFor(p.GuardedReadTargetIdentity(), key, op); err != nil {
		return nil, err
	}
	resolved, stErr := resolveKey(p.rootPrefix, key, &op)
	if stErr != nil {
		return nil, stErr
	}
	sel := request.Selection.Selector()
	rangeHeader := fmt.Sprintf("bytes=%d-%d", request.Offset, requestedEnd)
	input := &s3.GetObjectInput{
		Bucket: aws.String(p.bucket),
		Key:    aws.String(resolved),
		Range:  aws.String(rangeHeader),
	}
	applySelectorToGet(input, sel)

	capture := &httpResponseCapture{}
	resp, err := p.guardedClient.GetObject(ctx, input, s3.WithAPIOptions(captureMiddlewareOption(capture)))
	if err != nil {
		return nil, mapGuardedSDKError(op, key, p.bucket, sel.Kind(), err, capture)
	}
	if (resp.DeleteMarker != nil && *resp.DeleteMarker) || capture.deleteMarker {
		_ = resp.Body.Close()
		return nil, storage.NewNotFoundError(storage.ProviderS3, op, key)
	}

	rawCR := capture.contentRange
	if rawCR == "" && resp.ContentRange != nil {
		rawCR = *resp.ContentRange
	}
	if rawCR == "" {
		_ = resp.Body.Close()
		return nil, storage.NewIOError(&op, errors.New("range response is missing content range"))
	}
	parsedCR, ok := parseContentRange(rawCR)
	if !ok {
		_ = resp.Body.Close()
		return nil, storage.NewIOError(&op, errors.New("range response contains an invalid content range"))
	}

	expectedEnd := requestedEnd
	if parsedCR.totalSize != nil {
		total := *parsedCR.totalSize
		if request.Offset >= total {
			_ = resp.Body.Close()
			return nil, storage.NewInvalidArgumentError(&op, "offset", "range begins at or beyond the end of the object")
		}
		if total-1 < expectedEnd {
			expectedEnd = total - 1
		}
	}
	expectedWindow := storage.ByteWindow{Start: request.Offset, End: expectedEnd}
	if parsedCR.window != expectedWindow {
		_ = resp.Body.Close()
		return nil, storage.NewIOError(&op, errors.New("range response window does not match expected bounds"))
	}
	returnedLen, ok := parsedCR.window.CheckedLen()
	if !ok {
		_ = resp.Body.Close()
		return nil, storage.NewIOError(&op, errors.New("range response window length overflows"))
	}

	status := capture.statusCode
	wholeObject200 := status == http.StatusOK &&
		parsedCR.window.Start == 0 &&
		parsedCR.totalSize != nil &&
		*parsedCR.totalSize == returnedLen
	if status != http.StatusPartialContent && !wholeObject200 {
		_ = resp.Body.Close()
		return nil, storage.NewIOError(&op, errors.New("range response returned an unexpected HTTP status"))
	}

	cl, clErr := extractNonNegativeLength(resp.ContentLength, capture, op)
	if clErr != nil {
		_ = resp.Body.Close()
		return nil, clErr
	}
	if cl == nil || *cl != returnedLen {
		_ = resp.Body.Close()
		return nil, storage.NewIOError(&op, errors.New("range response content length does not match returned window"))
	}

	reqWin := storage.ByteWindow{Start: request.Offset, End: requestedEnd}
	retWin := parsedCR.window
	receipt, recErr := checkedReceipt(key, sel, resp.VersionId, resp.ETag, parsedCR.totalSize, &reqWin, &retWin, op)
	if recErr != nil {
		_ = resp.Body.Close()
		return nil, recErr
	}
	return &storage.GuardedReadResponse{
		Receipt: receipt,
		Reader:  newDeclaredLengthReadCloser(resp.Body, &returnedLen, nil),
	}, nil
}

// ReadSupport reports S3 ReadResponseProvider support (current, native_version, validator_match).
func (p *Provider) ReadSupport() storage.ReadSupport {
	return storage.NewReadSupport(true, true, true)
}

// ReadResponse executes a single-GET receipt-bearing whole-object read without a
// separate HEAD, degrading user metadata to Unavailable if x-amz-missing-meta != 0 (DDR-0013).
func (p *Provider) ReadResponse(
	request storage.ReadRequest,
	control storage.OperationControl,
) (*storage.ReadResponse, *storage.ExtensionError) {
	if ck, ok := control.Check(); ok {
		return nil, storage.NewExtensionError(ck, nil)
	}

	switch request.Kind() {
	case storage.ReadRequestCurrent:
		key, _ := request.CurrentKey()
		op := storage.OpGet
		resolved, stErr := resolveKey(p.rootPrefix, key, &op)
		if stErr != nil {
			return nil, storage.NewExtensionError(storage.ExtErrInvalidRequest, stErr)
		}

		ctx, cancel := controlContext(control)
		capture := &httpResponseCapture{}
		resp, err := p.guardedClient.GetObject(ctx, &s3.GetObjectInput{
			Bucket: aws.String(p.bucket),
			Key:    aws.String(resolved),
		}, s3.WithAPIOptions(captureMiddlewareOption(capture)))
		if err != nil {
			cancel()
			if ck, ok := control.Check(); ok {
				return nil, storage.NewExtensionError(ck, nil)
			}
			mapped := mapCurrentReadSDKError(op, key, p.bucket, err, capture)
			return nil, extensionErrorFromStorage(mapped)
		}
		if ck, ok := control.Check(); ok {
			_ = resp.Body.Close()
			cancel()
			return nil, storage.NewExtensionError(ck, nil)
		}
		if (resp.DeleteMarker != nil && *resp.DeleteMarker) || capture.deleteMarker {
			_ = resp.Body.Close()
			cancel()
			return nil, storage.NewExtensionError(
				storage.ExtErrProvider,
				storage.NewNotFoundError(storage.ProviderS3, op, key),
			)
		}
		totalSize, retWindow, valErr := validateFullGetResponse(resp.ContentLength, capture, op)
		if valErr != nil {
			_ = resp.Body.Close()
			cancel()
			return nil, storage.NewExtensionError(storage.ExtErrProvider, valErr)
		}
		receipt := storage.SourceReceipt{
			Path:           key,
			NativeVersion:  observedNativeVersion(resp.VersionId),
			Validator:      cloneStrPtr(resp.ETag),
			TotalSize:      totalSize,
			ReturnedWindow: retWindow,
		}
		readMeta := extractReadMetadata(resp, capture)
		reader := newDeclaredLengthReadCloser(resp.Body, totalSize, cancel)
		return storage.NewReadResponse(reader, receipt, storage.ReadEnforcementUnguarded, readMeta), nil

	case storage.ReadRequestGuarded:
		selection, _ := request.Guarded()
		op := storage.OpGuardedGet
		key := selection.Key()
		if err := selection.ValidateFor(p.GuardedReadTargetIdentity(), key, op); err != nil {
			var se *storage.StorageError
			asStorageErr(err, &se)
			return nil, storage.NewExtensionError(storage.ExtErrInvalidRequest, se)
		}
		resolved, stErr := resolveKey(p.rootPrefix, key, &op)
		if stErr != nil {
			return nil, storage.NewExtensionError(storage.ExtErrInvalidRequest, stErr)
		}
		sel := selection.Selector()
		enforcement := storage.ReadEnforcementValidatorMatch
		if sel.Kind() == storage.SelectorNativeVersion {
			enforcement = storage.ReadEnforcementNativeVersion
		}
		input := &s3.GetObjectInput{
			Bucket: aws.String(p.bucket),
			Key:    aws.String(resolved),
		}
		applySelectorToGet(input, sel)

		ctx, cancel := controlContext(control)
		capture := &httpResponseCapture{}
		resp, err := p.guardedClient.GetObject(ctx, input, s3.WithAPIOptions(captureMiddlewareOption(capture)))
		if err != nil {
			cancel()
			if ck, ok := control.Check(); ok {
				return nil, storage.NewExtensionError(ck, nil)
			}
			mapped := mapGuardedSDKError(op, key, p.bucket, sel.Kind(), err, capture)
			return nil, extensionErrorFromStorage(mapped)
		}
		if ck, ok := control.Check(); ok {
			_ = resp.Body.Close()
			cancel()
			return nil, storage.NewExtensionError(ck, nil)
		}
		if (resp.DeleteMarker != nil && *resp.DeleteMarker) || capture.deleteMarker {
			_ = resp.Body.Close()
			cancel()
			return nil, storage.NewExtensionError(
				storage.ExtErrProvider,
				storage.NewNotFoundError(storage.ProviderS3, op, key),
			)
		}
		totalSize, retWindow, valErr := validateFullGetResponse(resp.ContentLength, capture, op)
		if valErr != nil {
			_ = resp.Body.Close()
			cancel()
			return nil, storage.NewExtensionError(storage.ExtErrProvider, valErr)
		}
		receipt, recErr := checkedReceipt(key, sel, resp.VersionId, resp.ETag, totalSize, nil, retWindow, op)
		if recErr != nil {
			_ = resp.Body.Close()
			cancel()
			return nil, storage.NewExtensionError(storage.ExtErrProvider, recErr)
		}
		readMeta := extractReadMetadata(resp, capture)
		reader := newDeclaredLengthReadCloser(resp.Body, totalSize, cancel)
		return storage.NewReadResponse(reader, receipt, enforcement, readMeta), nil

	default:
		return nil, storage.NewExtensionError(storage.ExtErrUnsupportedReadSelection, nil)
	}
}

// PutSupport reports S3 single-part AdmittedPutProvider capabilities and the 5 GiB ceiling.
func (p *Provider) PutSupport() storage.PutSupport {
	return storage.NewPutSupport(
		storage.WriteModeSinglePart,
		true,
		true,
		true,
		true,
		true,
		MaxSinglePutBytes,
	)
}

// AdmitPut performs I/O-free write admission and returns a single-use PreparedPut (DDR-0013).
func (p *Provider) AdmitPut(
	key string,
	options storage.PutOptions,
	mode storage.WriteMode,
) (storage.PreparedPut, *storage.ExtensionError) {
	if mode != storage.WriteModeSinglePart {
		return nil, storage.NewExtensionError(storage.ExtErrUnsupportedWriteMode, nil)
	}
	op := storage.OpPut
	resolved, stErr := resolveKey(p.rootPrefix, key, &op)
	if stErr != nil {
		return nil, storage.NewExtensionError(storage.ExtErrInvalidRequest, stErr)
	}
	if options.ContentLength == nil {
		return nil, storage.NewExtensionError(
			storage.ExtErrLengthRequired,
			storage.NewInvalidArgumentError(&op, "content_length", "S3 admitted writes require a known content length"),
		)
	}
	contentLength := *options.ContentLength
	if contentLength > MaxSinglePutBytes {
		return nil, storage.NewExtensionError(
			storage.ExtErrLengthLimit,
			storage.NewInvalidArgumentError(&op, "content_length", "content length exceeds the 5 GiB S3 single-PUT limit"),
		)
	}
	if stErr := validatePutHeaders(options.ContentType, options.Metadata); stErr != nil {
		return nil, storage.NewExtensionError(storage.ExtErrInvalidRequest, stErr)
	}

	var (
		ifMatch     *string
		ifNoneMatch *string
	)
	preMode := options.Precondition.Mode()
	switch preMode {
	case storage.PreconditionModeNone:
	case storage.PreconditionModeMustNotExist:
		star := "*"
		ifNoneMatch = &star
	case storage.PreconditionModeMatch:
		tok := options.Precondition.Token()
		if stErr := validateMatchToken(tok); stErr != nil {
			return nil, storage.NewExtensionError(storage.ExtErrInvalidRequest, stErr)
		}
		ifMatch = &tok
	default:
		return nil, storage.NewExtensionError(storage.ExtErrUnsupportedPredicate, nil)
	}

	return &s3PreparedPut{
		provider:      p,
		unrootedKey:   key,
		resolvedKey:   resolved,
		contentLength: contentLength,
		contentType:   cloneStrPtr(options.ContentType),
		metadata:      maps.Clone(options.Metadata),
		preMode:       preMode,
		ifMatch:       ifMatch,
		ifNoneMatch:   ifNoneMatch,
	}, nil
}

type s3PreparedPut struct {
	provider      *Provider
	unrootedKey   string
	resolvedKey   string
	contentLength uint64
	contentType   *string
	metadata      map[string]string
	preMode       storage.PutPreconditionMode
	ifMatch       *string
	ifNoneMatch   *string
	used          atomic.Bool
}

func (sp *s3PreparedPut) String() string {
	if sp == nil {
		return "<nil>"
	}
	return fmt.Sprintf("s3.PreparedPut{content_length:%d, precondition:%q}", sp.contentLength, sp.preMode)
}

func (sp *s3PreparedPut) GoString() string { return sp.String() }

func (sp *s3PreparedPut) Execute(
	body io.Reader,
	control storage.OperationControl,
) (storage.PutResult, *storage.PutFailure) {
	if !sp.used.CompareAndSwap(false, true) {
		op := storage.OpPut
		return storage.PutResult{}, storage.NewPutFailure(
			storage.CommitNotStarted,
			storage.NewExtensionError(
				storage.ExtErrInvalidRequest,
				storage.NewInvalidArgumentError(&op, "prepared_put", "PreparedPut is single-use and has already been executed"),
			),
		)
	}

	if ck, ok := control.Check(); ok {
		return storage.PutResult{}, storage.NewPutFailure(
			storage.CommitNotStarted,
			storage.NewExtensionError(ck, nil),
		)
	}

	if body == nil {
		op := storage.OpPut
		return storage.PutResult{}, storage.NewPutFailure(
			storage.CommitNotStarted,
			storage.NewExtensionError(
				storage.ExtErrInvalidRequest,
				storage.NewInvalidArgumentError(&op, "body", "put body reader must not be nil"),
			),
		)
	}

	abort := &bodyAbortState{}
	delivered := &atomic.Uint64{}
	var (
		wireBody io.Reader
		tracked  *trackedPutBodyReader
	)

	if sp.contentLength == 0 {
		// Zero-length preflight before dispatching HTTP request (ADR-0005 Guardrail 5).
		var probe [1]byte
		for {
			if ck, ok := control.Check(); ok {
				return storage.PutResult{}, storage.NewPutFailure(
					storage.CommitNotStarted,
					storage.NewExtensionError(ck, nil),
				)
			}
			pn, perr := body.Read(probe[:])
			if ck, ok := control.Check(); ok {
				return storage.PutResult{}, storage.NewPutFailure(
					storage.CommitNotStarted,
					storage.NewExtensionError(ck, nil),
				)
			}
			if pn < 0 {
				op := storage.OpPut
				return storage.PutResult{}, storage.NewPutFailure(
					storage.CommitNotStarted,
					storage.NewExtensionError(
						storage.ExtErrProvider,
						storage.NewIOError(&op, errors.New("admitted write body read failed")),
					),
				)
			}
			if pn > 0 {
				op := storage.OpPut
				return storage.PutResult{}, storage.NewPutFailure(
					storage.CommitNotStarted,
					storage.NewExtensionError(
						storage.ExtErrInvalidRequest,
						storage.NewInvalidArgumentError(&op, "content_length", "stream exceeded admitted content_length"),
					),
				)
			}
			if errors.Is(perr, io.EOF) {
				break
			}
			if perr != nil {
				op := storage.OpPut
				return storage.PutResult{}, storage.NewPutFailure(
					storage.CommitNotStarted,
					storage.NewExtensionError(
						storage.ExtErrProvider,
						storage.NewIOError(&op, errors.New("admitted write body read failed")),
					),
				)
			}
		}
		if ck, ok := control.Check(); ok {
			return storage.PutResult{}, storage.NewPutFailure(
				storage.CommitNotStarted,
				storage.NewExtensionError(ck, nil),
			)
		}
		wireBody = bytes.NewReader(nil)
	} else {
		tracked = newTrackedPutBodyReader(body, sp.contentLength, abort, delivered, control)
		wireBody = tracked
	}

	clInt64 := int64(sp.contentLength) // #nosec G115 -- guarded <= 5 GiB at admission
	input := &s3.PutObjectInput{
		Bucket:        aws.String(sp.provider.bucket),
		Key:           aws.String(sp.resolvedKey),
		Body:          wireBody,
		ContentLength: &clInt64,
		ContentType:   sp.contentType,
		IfMatch:       sp.ifMatch,
		IfNoneMatch:   sp.ifNoneMatch,
	}
	if len(sp.metadata) > 0 {
		input.Metadata = maps.Clone(sp.metadata)
	}

	ctx, cancel := controlContext(control)
	defer cancel()

	capture := &httpResponseCapture{}
	resp, err := sp.provider.guardedClient.PutObject(
		ctx,
		input,
		s3.WithAPIOptions(
			v4.SwapComputePayloadSHA256ForUnsignedPayloadMiddleware,
			captureMiddlewareOption(capture),
		),
	)
	deliveredBytes := delivered.Load()
	if tracked != nil {
		_ = tracked.Close()
	}
	if err != nil {
		return storage.PutResult{}, classifyPreparedPutError(
			sp.unrootedKey,
			sp.provider.bucket,
			sp.preMode,
			err,
			capture,
			abort,
			control,
		)
	}

	return finalizePreparedPutOK(
		sp.unrootedKey,
		resp.ETag,
		sp.contentLength,
		deliveredBytes,
		abort,
		control,
	)
}

func applySelectorToHead(input *s3.HeadObjectInput, sel storage.SourceSelector) {
	tok := sel.Token()
	switch sel.Kind() {
	case storage.SelectorNativeVersion:
		input.VersionId = &tok
	case storage.SelectorValidatorMatch:
		input.IfMatch = &tok
	}
}

func applySelectorToGet(input *s3.GetObjectInput, sel storage.SourceSelector) {
	tok := sel.Token()
	switch sel.Kind() {
	case storage.SelectorNativeVersion:
		input.VersionId = &tok
	case storage.SelectorValidatorMatch:
		input.IfMatch = &tok
	}
}

func extractNonNegativeLength(
	sdkLen *int64,
	capture *httpResponseCapture,
	op storage.StorageOperation,
) (*uint64, *storage.StorageError) {
	if capture != nil && capture.hasContentLen {
		if capture.contentLength < 0 {
			return nil, storage.NewIOError(&op, errors.New("response contains an invalid content length"))
		}
		u := uint64(capture.contentLength) // #nosec G115 -- guarded >= 0
		return &u, nil
	}
	if sdkLen == nil {
		return nil, nil
	}
	if *sdkLen < 0 {
		return nil, storage.NewIOError(&op, errors.New("response contains an invalid content length"))
	}
	u := uint64(*sdkLen) // #nosec G115 -- guarded >= 0
	return &u, nil
}

func validateFullGetResponse(
	sdkLen *int64,
	capture *httpResponseCapture,
	op storage.StorageOperation,
) (*uint64, *storage.ByteWindow, *storage.StorageError) {
	if capture == nil || capture.statusCode != http.StatusOK {
		return nil, nil, storage.NewIOError(&op, errors.New("full read received a partial or unexpected successful status"))
	}
	totalSize, stErr := extractNonNegativeLength(sdkLen, capture, op)
	if stErr != nil {
		return nil, nil, stErr
	}
	if capture.hasContentRange {
		parsed, ok := parseContentRange(capture.contentRange)
		if !ok {
			return nil, nil, storage.NewIOError(&op, errors.New("full response content range does not describe the entire object"))
		}
		retLen, ok := parsed.window.CheckedLen()
		if !ok || parsed.window.Start != 0 || parsed.totalSize == nil || *parsed.totalSize != retLen || totalSize == nil || *totalSize != retLen {
			return nil, nil, storage.NewIOError(&op, errors.New("full response content range does not describe the entire object"))
		}
		win := parsed.window
		return totalSize, &win, nil
	}
	if totalSize != nil && *totalSize > 0 {
		win := storage.ByteWindow{Start: 0, End: *totalSize - 1}
		return totalSize, &win, nil
	}
	return totalSize, nil, nil
}

func checkedReceipt(
	unrootedKey string,
	sel storage.SourceSelector,
	respVersionID *string,
	respETag *string,
	totalSize *uint64,
	reqWindow *storage.ByteWindow,
	retWindow *storage.ByteWindow,
	op storage.StorageOperation,
) (storage.SourceReceipt, *storage.StorageError) {
	obsVer := observedNativeVersion(respVersionID)
	switch sel.Kind() {
	case storage.SelectorNativeVersion:
		if obsVer == nil || *obsVer != sel.Token() {
			return storage.SourceReceipt{}, storage.NewIOError(&op, errors.New("response native version does not match the selected source"))
		}
	case storage.SelectorValidatorMatch:
		if respETag == nil || !isStrongETag(*respETag) || *respETag != sel.Token() {
			return storage.SourceReceipt{}, storage.NewIOError(&op, errors.New("response validator does not match the selected source"))
		}
	}
	return storage.SourceReceipt{
		Path:            unrootedKey,
		NativeVersion:   obsVer,
		Validator:       cloneStrPtr(respETag),
		TotalSize:       totalSize,
		RequestedWindow: reqWindow,
		ReturnedWindow:  retWindow,
	}, nil
}

func extractReadMetadata(resp *s3.GetObjectOutput, capture *httpResponseCapture) storage.ReadMetadata {
	ct := storage.Available(cloneStrPtr(resp.ContentType))

	missingMeta := (resp.MissingMeta != nil && *resp.MissingMeta != 0) ||
		(capture != nil && capture.hasMissingMeta && capture.missingMetaNon0)
	if missingMeta {
		return storage.NewReadMetadata(ct, storage.Unavailable[map[string]string]())
	}
	metaMap := map[string]string{}
	if len(resp.Metadata) > 0 {
		metaMap = maps.Clone(resp.Metadata)
	}
	return storage.NewReadMetadata(ct, storage.Available(metaMap))
}

func cloneStrPtr(s *string) *string {
	if s == nil {
		return nil
	}
	cp := *s
	return &cp
}
