// SPDX-License-Identifier: MIT OR Apache-2.0

package s3

import (
	"context"
	"errors"
	"net/http"
	"testing"
	"time"

	"github.com/3leaps/storageprims/storage"
	"github.com/aws/smithy-go"
	smithyhttp "github.com/aws/smithy-go/transport/http"
)

func TestClassifyPreparedPutErrorPreservesRecordedAbortAndConstructionClass(t *testing.T) {
	ctrl := storage.NewOperationControl(time.Now().Add(5*time.Second), storage.NewCancellation())

	shortAbort := &bodyAbortState{}
	shortAbort.record(bodyAbortShortStream, "")

	makeSvcErr := func(status int, code string) error {
		return &smithyhttp.ResponseError{
			Response: &smithyhttp.Response{
				Response: &http.Response{
					StatusCode: status,
					Header:     http.Header{},
				},
			},
			Err: &smithy.GenericAPIError{
				Code:    code,
				Message: "secret-server-detail-sentinel",
			},
		}
	}

	// 1. 400 IncompleteBody + ShortStream -> CommitNotCommitted + ExtErrInvalidRequest
	pf400 := classifyPreparedPutError("item.bin", "bucket", storage.PreconditionModeNone, makeSvcErr(http.StatusBadRequest, "IncompleteBody"), nil, shortAbort, ctrl)
	if pf400.Commit() != storage.CommitNotCommitted || pf400.Err().Kind() != storage.ExtErrInvalidRequest {
		t.Fatalf("400 IncompleteBody + ShortStream: got %#v", pf400)
	}

	// 2. 500 InternalError + ShortStream -> CommitUnknown + ExtErrInvalidRequest
	pf500 := classifyPreparedPutError("item.bin", "bucket", storage.PreconditionModeNone, makeSvcErr(http.StatusInternalServerError, "InternalError"), nil, shortAbort, ctrl)
	if pf500.Commit() != storage.CommitUnknown || pf500.Err().Kind() != storage.ExtErrInvalidRequest {
		t.Fatalf("500 InternalError + ShortStream: got %#v", pf500)
	}

	// 3. 403 AccessDenied + ShortStream -> CommitNotCommitted + ExtErrProvider(AccessDenied)
	pf403 := classifyPreparedPutError("item.bin", "bucket", storage.PreconditionModeNone, makeSvcErr(http.StatusForbidden, "AccessDenied"), nil, shortAbort, ctrl)
	if pf403.Commit() != storage.CommitNotCommitted || pf403.Err().Kind() != storage.ExtErrProvider {
		t.Fatalf("403 AccessDenied + ShortStream: got %#v", pf403)
	}
	if se, ok := storage.AsStorageError(pf403); !ok || se.Kind() != storage.KindAccessDenied {
		t.Fatalf("expected KindAccessDenied cause, got %v", se)
	}

	// 4. SerializationError (pre-wire construction) -> CommitNotStarted + ExtErrInvalidRequest, never leaks inner error
	serErr := &smithy.SerializationError{Err: errors.New("secret-inline-payload")}
	pfSer := classifyPreparedPutError("item.bin", "bucket", storage.PreconditionModeNone, serErr, nil, nil, ctrl)
	if pfSer.Commit() != storage.CommitNotStarted || pfSer.Err().Kind() != storage.ExtErrInvalidRequest {
		t.Fatalf("SerializationError: got %#v", pfSer)
	}

	// 5. finalizePreparedPutOK: short delivered count without bodyAbort -> CommitCommitted + ExtErrProvider
	et := `"early-etag"`
	_, pfShortOK := finalizePreparedPutOK("item.bin", &et, 16, 4, &bodyAbortState{}, ctrl)
	if pfShortOK == nil || pfShortOK.Commit() != storage.CommitCommitted || pfShortOK.Err().Kind() != storage.ExtErrProvider {
		t.Fatalf("finalizePreparedPutOK short delivered: got %#v", pfShortOK)
	}
}

func TestGuardedClientMaxAttemptsRemainsOneUnderAmbientAWSMaxAttempts(t *testing.T) {
	t.Setenv("AWS_MAX_ATTEMPTS", "5")
	t.Setenv("AWS_ACCESS_KEY_ID", "AKIAIOSFODNN7EXAMPLE")
	t.Setenv("AWS_SECRET_ACCESS_KEY", "wJalrXUtnFEMI/K7MDENG/bPxRfiCYEXAMPLEKEY")
	bucket := "max-attempts-bucket"
	region := "us-east-1"
	ep := "http://127.0.0.1:9"
	prov, err := FromConfig(context.Background(), storage.ProviderConfig{
		Provider:    storage.ProviderS3,
		Target:      storage.TargetConfig{Container: &bucket, Region: &region, Endpoint: &ep},
		Credentials: storage.CredentialDefaultChain(),
	})
	if err != nil {
		t.Fatalf("FromConfig failed: %v", err)
	}
	if got := prov.guardedClient.Options().Retryer.MaxAttempts(); got != 1 {
		t.Fatalf("guardedClient MaxAttempts=%d, want 1", got)
	}
}
