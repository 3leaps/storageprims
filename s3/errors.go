// SPDX-License-Identifier: MIT OR Apache-2.0

package s3

import (
	"context"
	"errors"
	"net/http"
	"strconv"
	"strings"
	"sync"

	"github.com/3leaps/storageprims/storage"
	"github.com/aws/smithy-go"
	"github.com/aws/smithy-go/middleware"
	smithyhttp "github.com/aws/smithy-go/transport/http"
)

func asStorageErr(err error, target **storage.StorageError) bool {
	return errors.As(err, target) && *target != nil
}

// httpResponseCapture records raw HTTP status and selected S3 headers from the
// single underlying HTTP response via Smithy DeserializeMiddleware.
type httpResponseCapture struct {
	mu              sync.Mutex
	hasResponse     bool
	statusCode      int
	deleteMarker    bool
	hasMissingMeta  bool
	missingMetaNon0 bool
	hasContentRange bool
	contentRange    string
	hasContentLen   bool
	contentLength   int64
	retryAfter      string
}

func (c *httpResponseCapture) reset() {
	if c == nil {
		return
	}
	c.mu.Lock()
	defer c.mu.Unlock()
	c.hasResponse = false
	c.statusCode = 0
	c.deleteMarker = false
	c.hasMissingMeta = false
	c.missingMetaNon0 = false
	c.hasContentRange = false
	c.contentRange = ""
	c.hasContentLen = false
	c.contentLength = 0
	c.retryAfter = ""
}

func (c *httpResponseCapture) record(resp *http.Response) {
	if resp == nil {
		return
	}
	c.mu.Lock()
	defer c.mu.Unlock()
	c.hasResponse = true
	c.statusCode = resp.StatusCode
	c.deleteMarker = strings.EqualFold(strings.TrimSpace(resp.Header.Get("x-amz-delete-marker")), "true")

	if mmVals := resp.Header.Values("x-amz-missing-meta"); len(mmVals) > 0 {
		c.hasMissingMeta = true
		for _, raw := range mmVals {
			trimmed := strings.TrimSpace(raw)
			if trimmed == "" {
				c.missingMetaNon0 = true
				break
			}
			v, err := strconv.ParseInt(trimmed, 10, 64)
			if err != nil || v != 0 {
				c.missingMetaNon0 = true
				break
			}
		}
	}

	if crVals := resp.Header.Values("Content-Range"); len(crVals) > 0 {
		c.hasContentRange = true
		if len(crVals) == 1 {
			c.contentRange = crVals[0]
		} else {
			c.contentRange = ""
		}
	}

	if rawCL := strings.TrimSpace(resp.Header.Get("Content-Length")); rawCL != "" {
		if cl, err := strconv.ParseInt(rawCL, 10, 64); err == nil {
			c.hasContentLen = true
			c.contentLength = cl
		}
	}

	c.retryAfter = resp.Header.Get("Retry-After")
}

func captureMiddlewareOption(capture *httpResponseCapture) func(*middleware.Stack) error {
	return func(stack *middleware.Stack) error {
		return stack.Deserialize.Add(
			middleware.DeserializeMiddlewareFunc(
				"StorageprimsCaptureHTTPMeta",
				func(ctx context.Context, in middleware.DeserializeInput, next middleware.DeserializeHandler) (middleware.DeserializeOutput, middleware.Metadata, error) {
					capture.reset()
					out, meta, err := next.HandleDeserialize(ctx, in)
					if raw, ok := out.RawResponse.(*smithyhttp.Response); ok && raw != nil && raw.Response != nil {
						capture.record(raw.Response)
					}
					return out, meta, err
				},
			),
			middleware.Before,
		)
	}
}

type sdkFailureClass uint8

const (
	sdkClassUnknown sdkFailureClass = iota
	sdkClassService
	sdkClassConstruction
	sdkClassResponse
	sdkClassTransport
)

type extractedSDKError struct {
	class        sdkFailureClass
	statusCode   int
	code         string
	deleteMarker bool
	retryAfter   string
}

func extractSDKError(err error, capture *httpResponseCapture) extractedSDKError {
	var info extractedSDKError

	var re *smithyhttp.ResponseError
	hasRespErr := errors.As(err, &re) && re != nil && re.Response != nil && re.Response.Response != nil && re.HTTPStatusCode() >= 100
	var apiErr smithy.APIError
	hasAPIErr := errors.As(err, &apiErr) && apiErr != nil

	// Check response deserialization failure on non-error HTTP statuses (e.g., 200 OK
	// with truncated/malformed XML) before treating the response as a structured S3 API error.
	var deserErr *smithy.DeserializationError
	if !hasAPIErr && errors.As(err, &deserErr) && (!hasRespErr || re.HTTPStatusCode() < 400) {
		info.class = sdkClassResponse
		return info
	}

	if hasRespErr {
		info.class = sdkClassService
		info.statusCode = re.HTTPStatusCode()
		hdr := re.Response.Header
		if strings.EqualFold(strings.TrimSpace(hdr.Get("x-amz-delete-marker")), "true") {
			info.deleteMarker = true
		}
		if ra := hdr.Get("Retry-After"); ra != "" {
			info.retryAfter = ra
		}
	}

	if hasAPIErr && (info.statusCode >= 100 || apiErr.ErrorCode() != "") {
		info.class = sdkClassService
		info.code = apiErr.ErrorCode()
		if capture != nil && info.statusCode == 0 {
			capture.mu.Lock()
			if capture.hasResponse && capture.statusCode >= 100 {
				info.statusCode = capture.statusCode
				info.deleteMarker = info.deleteMarker || capture.deleteMarker
				if info.retryAfter == "" {
					info.retryAfter = capture.retryAfter
				}
			}
			capture.mu.Unlock()
		}
	}

	if info.class == sdkClassService {
		return info
	}

	var serErr *smithy.SerializationError
	var invParams *smithy.InvalidParamsError
	if errors.As(err, &serErr) || errors.As(err, &invParams) {
		info.class = sdkClassConstruction
		return info
	}

	if errors.As(err, &deserErr) {
		info.class = sdkClassResponse
		return info
	}

	info.class = sdkClassTransport
	return info
}

func isBodylessOrGenericCode(code string) bool {
	switch code {
	case "", "UnknownError", "BadRequest", "Unauthorized", "Forbidden", "TooManyRequests":
		return true
	default:
		return false
	}
}

func isSafeErrorCodeToken(code string) bool {
	if len(code) == 0 || len(code) > 64 {
		return false
	}
	for i := 0; i < len(code); i++ {
		c := code[i]
		ok := (c >= 'A' && c <= 'Z') || (c >= 'a' && c <= 'z') || (c >= '0' && c <= '9') || c == '_' || c == '-'
		if !ok {
			return false
		}
	}
	return true
}

// mapSDKError maps general S3 SDK errors onto sanitized *storage.StorageError values
// with zero wrapped AWS/Smithy/HTTP causes (ADR-0005 Guardrail 1 & SDR-0001).
func mapSDKError(
	op storage.StorageOperation,
	target *string,
	bucket *string,
	err error,
	capture *httpResponseCapture,
) *storage.StorageError {
	info := extractSDKError(err, capture)
	prov := storage.ProviderS3
	targetOrEmpty := ""
	if target != nil {
		targetOrEmpty = *target
	}
	bucketOrEmpty := ""
	if bucket != nil {
		bucketOrEmpty = *bucket
	}

	switch info.class {
	case sdkClassConstruction:
		return storage.NewInvalidArgumentError(&op, targetOrEmpty, "failed to construct S3 request")
	case sdkClassResponse:
		return storage.NewProviderUnavailableError(prov, op, "S3 response transport failed")
	case sdkClassTransport:
		return storage.NewProviderUnavailableError(prov, op, "S3 request transport failed")
	}

	retryAfter := parseRetryAfterValue(info.retryAfter)

	switch info.code {
	case "NoSuchKey", "NotFound":
		if op == storage.OpProbe {
			return storage.NewContainerNotFoundError(prov, op, bucketOrEmpty)
		}
		return storage.NewNotFoundError(prov, op, targetOrEmpty)
	case "NoSuchBucket":
		return storage.NewContainerNotFoundError(prov, op, bucketOrEmpty)
	case "AccessDenied":
		return storage.NewAccessDeniedError(prov, op, target, "access denied")
	case "InvalidAccessKeyId", "SignatureDoesNotMatch", "ExpiredToken":
		return storage.NewInvalidCredentialsError(prov, info.code)
	case "SlowDown", "Throttling", "TooManyRequestsException":
		return storage.NewThrottledError(prov, op, retryAfter)
	case "PreconditionFailed", "ConditionalRequestConflict":
		return storage.NewConflictError(prov, op, target, storage.ConflictOther, info.code)
	case "InvalidRequest", "InvalidWriteOffset":
		return storage.NewInvalidArgumentError(&op, targetOrEmpty, info.code)
	}

	if isBodylessOrGenericCode(info.code) {
		switch info.statusCode {
		case http.StatusNotFound:
			if op == storage.OpProbe {
				return storage.NewContainerNotFoundError(prov, op, bucketOrEmpty)
			}
			return storage.NewNotFoundError(prov, op, targetOrEmpty)
		case http.StatusForbidden:
			return storage.NewAccessDeniedError(prov, op, target, "access denied")
		case http.StatusUnauthorized:
			return storage.NewInvalidCredentialsError(prov, "unauthorized")
		case http.StatusTooManyRequests:
			return storage.NewThrottledError(prov, op, retryAfter)
		}
	}

	return storage.NewOtherError(&prov, &op, "S3 request failed", nil)
}

func mapPutError(
	unrootedKey string,
	bucket string,
	precondition storage.PutPreconditionMode,
	err error,
	capture *httpResponseCapture,
) *storage.StorageError {
	info := extractSDKError(err, capture)
	prov := storage.ProviderS3
	op := storage.OpPut
	target := unrootedKey

	switch info.class {
	case sdkClassConstruction:
		return storage.NewInvalidArgumentError(&op, unrootedKey, "failed to construct S3 put request")
	case sdkClassResponse, sdkClassTransport:
		return storage.NewProviderUnavailableError(prov, op, "S3 put request outcome is unknown")
	}

	retryAfter := parseRetryAfterValue(info.retryAfter)

	conflictForIntent := func() storage.ConflictKind {
		switch precondition {
		case storage.PreconditionModeMustNotExist:
			return storage.ConflictAlreadyExists
		case storage.PreconditionModeMatch:
			return storage.ConflictTokenMismatch
		default:
			return storage.ConflictOther
		}
	}

	switch info.code {
	case "PreconditionFailed":
		return storage.NewConflictError(prov, op, &target, conflictForIntent(), "precondition failed")
	case "ConditionalRequestConflict":
		return storage.NewConflictError(prov, op, &target, storage.ConflictOther, "conditional request conflict")
	case "NoSuchKey", "NotFound":
		return storage.NewNotFoundError(prov, op, unrootedKey)
	case "NoSuchBucket":
		return storage.NewContainerNotFoundError(prov, op, bucket)
	case "AccessDenied":
		return storage.NewAccessDeniedError(prov, op, &target, "access denied")
	case "InvalidAccessKeyId", "SignatureDoesNotMatch", "ExpiredToken":
		return storage.NewInvalidCredentialsError(prov, info.code)
	case "SlowDown", "Throttling", "TooManyRequestsException":
		return storage.NewThrottledError(prov, op, retryAfter)
	case "EntityTooLarge", "MaxMessageLengthExceeded":
		return storage.NewInvalidArgumentError(&op, "content_length", info.code)
	case "InvalidRequest", "InvalidWriteOffset":
		return storage.NewInvalidArgumentError(&op, unrootedKey, info.code)
	}

	if isBodylessOrGenericCode(info.code) {
		switch info.statusCode {
		case http.StatusPreconditionFailed:
			return storage.NewConflictError(prov, op, &target, conflictForIntent(), "precondition failed")
		case http.StatusConflict:
			return storage.NewConflictError(prov, op, &target, storage.ConflictOther, "conditional request conflict")
		case http.StatusForbidden:
			return storage.NewAccessDeniedError(prov, op, &target, "access denied")
		case http.StatusUnauthorized:
			return storage.NewInvalidCredentialsError(prov, "unauthorized")
		case http.StatusTooManyRequests:
			return storage.NewThrottledError(prov, op, retryAfter)
		case http.StatusNotFound:
			return storage.NewNotFoundError(prov, op, unrootedKey)
		}
	}

	detail := "S3 put failed"
	if info.code != "" && info.code != "UnknownError" && isSafeErrorCodeToken(info.code) {
		detail = info.code
	}
	return storage.NewOtherError(&prov, &op, detail, nil)
}

func mapGuardedSDKError(
	op storage.StorageOperation,
	unrootedKey string,
	bucket string,
	selectorKind storage.SourceSelectorKind,
	err error,
	capture *httpResponseCapture,
) *storage.StorageError {
	info := extractSDKError(err, capture)
	prov := storage.ProviderS3
	target := unrootedKey

	if info.class == sdkClassService {
		if info.statusCode == http.StatusNotModified {
			return storage.NewIOError(&op, errors.New("guarded read received an unexpected not-modified response"))
		}
		if info.statusCode == http.StatusMethodNotAllowed && info.deleteMarker {
			return storage.NewNotFoundError(prov, op, unrootedKey)
		}
		if (info.statusCode == http.StatusPreconditionFailed || info.code == "PreconditionFailed") &&
			selectorKind == storage.SelectorValidatorMatch {
			return storage.NewConflictError(prov, op, &target, storage.ConflictTokenMismatch, "source validator did not match")
		}
		if info.statusCode == http.StatusRequestedRangeNotSatisfiable ||
			info.code == "InvalidRange" ||
			info.code == "RequestedRangeNotSatisfiable" {
			return storage.NewInvalidArgumentError(&op, "offset", "requested range is outside the object")
		}
		if info.statusCode == http.StatusForbidden && (isBodylessOrGenericCode(info.code) || info.code == "AccessDenied") {
			return storage.NewAccessDeniedError(prov, op, &target, "access denied")
		}
		if info.code == "NoSuchVersion" {
			return storage.NewNotFoundError(prov, op, unrootedKey)
		}
	}

	return mapSDKError(op, &target, &bucket, err, capture)
}

func mapCurrentReadSDKError(
	op storage.StorageOperation,
	unrootedKey string,
	bucket string,
	err error,
	capture *httpResponseCapture,
) *storage.StorageError {
	info := extractSDKError(err, capture)
	prov := storage.ProviderS3
	target := unrootedKey

	if info.class == sdkClassService {
		if info.statusCode == http.StatusNotModified {
			return storage.NewIOError(&op, errors.New("current read received an unexpected not-modified response"))
		}
		if info.statusCode == http.StatusMethodNotAllowed && info.deleteMarker {
			return storage.NewNotFoundError(prov, op, unrootedKey)
		}
		if info.statusCode == http.StatusForbidden && (isBodylessOrGenericCode(info.code) || info.code == "AccessDenied") {
			return storage.NewAccessDeniedError(prov, op, &target, "access denied")
		}
		if info.statusCode == http.StatusNotFound && isBodylessOrGenericCode(info.code) {
			return storage.NewNotFoundError(prov, op, unrootedKey)
		}
	}

	return mapSDKError(op, &target, &bucket, err, capture)
}

func extensionErrorFromStorage(se *storage.StorageError) *storage.ExtensionError {
	if se == nil {
		return storage.NewExtensionError(storage.ExtErrProvider, nil)
	}
	if se.Kind() == storage.KindInvalidArgument {
		return storage.NewExtensionError(storage.ExtErrInvalidRequest, se)
	}
	return storage.NewExtensionError(storage.ExtErrProvider, se)
}

func bodyAbortExtensionError(
	abortKind bodyAbortKind,
	abortControl storage.ExtensionErrorKind,
	control storage.OperationControl,
) *storage.ExtensionError {
	if ck, ok := control.Check(); ok {
		return storage.NewExtensionError(ck, nil)
	}
	op := storage.OpPut
	switch abortKind {
	case bodyAbortControl:
		if abortControl != "" {
			return storage.NewExtensionError(abortControl, nil)
		}
		return storage.NewExtensionError(storage.ExtErrCancelled, nil)
	case bodyAbortShortStream:
		return storage.NewExtensionError(
			storage.ExtErrInvalidRequest,
			storage.NewInvalidArgumentError(&op, "content_length", "stream ended short of admitted content_length"),
		)
	case bodyAbortOverlongStream:
		return storage.NewExtensionError(
			storage.ExtErrInvalidRequest,
			storage.NewInvalidArgumentError(&op, "content_length", "stream exceeded admitted content_length"),
		)
	case bodyAbortReadError:
		return storage.NewExtensionError(
			storage.ExtErrProvider,
			storage.NewIOError(&op, errors.New("admitted write body read failed")),
		)
	default:
		return storage.NewExtensionError(storage.ExtErrProvider, nil)
	}
}

func finalizePreparedPutOK(
	unrootedKey string,
	etag *string,
	contentLength uint64,
	delivered uint64,
	abort *bodyAbortState,
	control storage.OperationControl,
) (storage.PutResult, *storage.PutFailure) {
	if abort != nil {
		if ak, ck := abort.load(); ak != bodyAbortNone {
			return storage.PutResult{}, storage.NewPutFailure(
				storage.CommitCommitted,
				bodyAbortExtensionError(ak, ck, control),
			)
		}
	}
	if delivered != contentLength {
		op := storage.OpPut
		return storage.PutResult{}, storage.NewPutFailure(
			storage.CommitCommitted,
			storage.NewExtensionError(
				storage.ExtErrProvider,
				storage.NewIOError(&op, errors.New("S3 acknowledged put before reading admitted content_length")),
			),
		)
	}
	if ck, ok := control.Check(); ok {
		return storage.PutResult{}, storage.NewPutFailure(
			storage.CommitCommitted,
			storage.NewExtensionError(ck, nil),
		)
	}
	sz := contentLength
	var etCopy *string
	if etag != nil {
		s := *etag
		etCopy = &s
	}
	return storage.PutResult{
		Path: unrootedKey,
		ETag: etCopy,
		Size: &sz,
	}, nil
}

func classifyPreparedPutError(
	unrootedKey string,
	bucket string,
	precondition storage.PutPreconditionMode,
	err error,
	capture *httpResponseCapture,
	abort *bodyAbortState,
	control storage.OperationControl,
) *storage.PutFailure {
	info := extractSDKError(err, capture)
	var (
		abortKind bodyAbortKind
		abortCtrl storage.ExtensionErrorKind
	)
	if abort != nil {
		abortKind, abortCtrl = abort.load()
	}

	if info.class == sdkClassConstruction {
		if ck, ok := control.Check(); ok {
			return storage.NewPutFailure(storage.CommitNotStarted, storage.NewExtensionError(ck, nil))
		}
		mapped := mapPutError(unrootedKey, bucket, precondition, err, capture)
		return storage.NewPutFailure(
			storage.CommitNotStarted,
			storage.NewExtensionError(storage.ExtErrInvalidRequest, mapped),
		)
	}

	if info.class == sdkClassService {
		commit := storage.CommitUnknown
		if info.statusCode >= 400 && info.statusCode <= 499 && info.statusCode != http.StatusRequestTimeout {
			commit = storage.CommitNotCommitted
		}
		if ck, ok := control.Check(); ok {
			return storage.NewPutFailure(commit, storage.NewExtensionError(ck, nil))
		}
		isLengthLimit := info.code == "EntityTooLarge" || info.code == "MaxMessageLengthExceeded"
		mapped := mapPutError(unrootedKey, bucket, precondition, err, capture)
		if !isLengthLimit && mapped.Kind() == storage.KindOther && abortKind != bodyAbortNone {
			return storage.NewPutFailure(commit, bodyAbortExtensionError(abortKind, abortCtrl, control))
		}
		extKind := storage.ExtErrProvider
		if isLengthLimit {
			extKind = storage.ExtErrLengthLimit
		} else if mapped.Kind() == storage.KindInvalidArgument {
			extKind = storage.ExtErrInvalidRequest
		}
		return storage.NewPutFailure(commit, storage.NewExtensionError(extKind, mapped))
	}

	// Transport / timeout / lost-ACK after dispatch -> CommitUnknown
	if ck, ok := control.Check(); ok {
		return storage.NewPutFailure(storage.CommitUnknown, storage.NewExtensionError(ck, nil))
	}
	if abortKind != bodyAbortNone {
		return storage.NewPutFailure(storage.CommitUnknown, bodyAbortExtensionError(abortKind, abortCtrl, control))
	}
	mapped := storage.NewProviderUnavailableError(storage.ProviderS3, storage.OpPut, "S3 put request outcome is unknown")
	return storage.NewPutFailure(storage.CommitUnknown, storage.NewExtensionError(storage.ExtErrProvider, mapped))
}
