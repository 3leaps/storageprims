// SPDX-License-Identifier: MIT OR Apache-2.0

package storage_test

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/3leaps/storageprims/storage"
)

func TestURIParsingParity(t *testing.T) {
	s3URI, err := storage.ParseURI("s3://my-bucket/path/to/object")
	if err != nil {
		t.Fatalf("parse s3: %v", err)
	}
	if s3URI.Provider != storage.ProviderS3 || s3URI.Authority != nil || s3URI.Container == nil || *s3URI.Container != "my-bucket" || s3URI.Path != "path/to/object" {
		t.Fatalf("unexpected s3 URI: %+v", s3URI)
	}

	gsURI, err := storage.ParseURI("gs://my-bucket/data/file.csv")
	if err != nil {
		t.Fatalf("parse gs: %v", err)
	}
	if gsURI.Provider != storage.ProviderGCS || gsURI.Container == nil || *gsURI.Container != "my-bucket" || gsURI.Path != "data/file.csv" {
		t.Fatalf("unexpected gs URI: %+v", gsURI)
	}

	azURI, err := storage.ParseURI("azb://myaccount/mycontainer/path/to/blob")
	if err != nil {
		t.Fatalf("parse azb: %v", err)
	}
	if azURI.Provider != storage.ProviderAzureBlob || azURI.Authority == nil || *azURI.Authority != "myaccount" || azURI.Container == nil || *azURI.Container != "mycontainer" || azURI.Path != "path/to/blob" {
		t.Fatalf("unexpected azb URI: %+v", azURI)
	}

	localURI, err := storage.ParseURI("file:///tmp/data/export.csv")
	if err != nil {
		t.Fatalf("parse file: %v", err)
	}
	if localURI.Provider != storage.ProviderLocal || localURI.Container != nil || localURI.Path != "/tmp/data/export.csv" {
		t.Fatalf("unexpected file URI: %+v", localURI)
	}

	for _, bad := range []struct {
		raw      string
		wantCode storage.ErrorCode
	}{
		{"http://example.com/file", storage.CodeInvalidURI},
		{"s3:///key", storage.CodeInvalidURI},
		{"azb://onlyaccount", storage.CodeInvalidURI},
		{"file://tmp/data.csv", storage.CodeInvalidArgument},
	} {
		_, err := storage.ParseURI(bad.raw)
		se, ok := storage.AsStorageError(err)
		if !ok || se.Code() != bad.wantCode {
			t.Fatalf("ParseURI(%q): got (%v, %v), want code %q", bad.raw, se, err, bad.wantCode)
		}
	}
}

func TestWireCompatibilityAndRedaction(t *testing.T) {
	caps := map[storage.Capability]string{
		storage.CapDelimiterListing: "delimiter_listing",
		storage.CapMultipartUpload:  "multipart_upload",
		storage.CapCredentialProbe:  "credential_probe",
		storage.CapConditionalPut:   "conditional_put",
		storage.CapGuardedRead:      "guarded_read",
	}
	for c, want := range caps {
		raw, err := json.Marshal(c)
		if err != nil {
			t.Fatal(err)
		}
		if string(raw) != `"`+want+`"` {
			t.Fatalf("cap marshal: got %s, want %q", raw, want)
		}
	}

	dims := map[storage.InspectionLimitDimension]string{
		storage.LimitPayloadBytes:     "payload_bytes",
		storage.LimitRequests:         "requests",
		storage.LimitOutputBytes:      "output_bytes",
		storage.LimitPendingLineBytes: "pending_line_bytes",
		storage.LimitLineCount:        "line_count",
		storage.LimitChunkSize:        "chunk_size",
		storage.LimitProbeSize:        "probe_size",
		storage.LimitDeadline:         "deadline",
		storage.LimitEntries:          "entries",
	}
	for d, want := range dims {
		raw, err := json.Marshal(d)
		if err != nil {
			t.Fatal(err)
		}
		if string(raw) != `"`+want+`"` {
			t.Fatalf("dim marshal: got %s, want %q", raw, want)
		}
	}

	// Default PutOptions JSON compatibility (omits empty metadata & none precondition).
	defPutRaw, err := json.Marshal(storage.PutOptions{})
	if err != nil {
		t.Fatal(err)
	}
	if string(defPutRaw) != `{"content_length":null,"content_type":null}` {
		t.Fatalf("default PutOptions JSON = %s", defPutRaw)
	}

	for _, pre := range []storage.PutPrecondition{
		storage.PreconditionNone(),
		storage.PreconditionMustNotExist(),
		storage.PreconditionMatch(`W/"opaque"`),
	} {
		opts := storage.PutOptions{Precondition: pre}
		b, err := json.Marshal(opts)
		if err != nil {
			t.Fatal(err)
		}
		var decoded storage.PutOptions
		if err := json.Unmarshal(b, &decoded); err != nil {
			t.Fatal(err)
		}
		if !opts.Equal(decoded) {
			t.Fatalf("PutOptions roundtrip mismatch: got %+v, want %+v", decoded, opts)
		}
	}

	// Redaction across %v, %+v, %#v, %s.
	sentinel := "sensitive-sentinel-value-9988"
	endpointWithCreds := "https://user-sentinel:" + sentinel + "@s3.example.com:9000/path?x=1"
	if got := storage.SanitizeEndpoint(endpointWithCreds); got != "https://***@s3.example.com:9000/path?x=1" {
		t.Fatalf("SanitizeEndpoint = %q", got)
	}

	cfg := storage.ProviderConfig{
		Provider: storage.ProviderS3,
		Target: storage.TargetConfig{
			Endpoint: &endpointWithCreds,
			Extra:    map[string]string{"secret_extra": sentinel},
		},
		Credentials: storage.CredentialInlineStatic(map[string]string{"AWS_SECRET_ACCESS_KEY": sentinel}),
	}
	sel := storage.NativeVersionSelector(sentinel)
	bound, err := storage.BindGuardedReadSelection("target-a", "obj.bin", sel)
	if err != nil {
		t.Fatal(err)
	}
	if err := bound.ValidateFor("target-b", "obj.bin", storage.OpGuardedGet); err == nil || strings.Contains(err.Error(), sentinel) {
		t.Fatalf("expected cross-target rejection without token leak, got %v", err)
	}
	sizeZero := uint64(0)
	receipt := storage.SourceReceipt{
		Path:          sentinel,
		NativeVersion: &sentinel,
		Validator:     &sentinel,
		TotalSize:     &sizeZero,
	}
	readResp := storage.NewReadResponse(
		io.NopCloser(bytes.NewReader(nil)),
		receipt,
		storage.ReadEnforcementUnguarded,
		storage.NewReadMetadata(
			storage.Available(&sentinel),
			storage.Available(map[string]string{sentinel: sentinel}),
		),
	)
	putFail := storage.NewPutFailure(
		storage.CommitCommitted,
		storage.NewExtensionError(
			storage.ExtErrProvider,
			storage.NewAccessDeniedError(storage.ProviderLocal, storage.OpPut, nil, sentinel),
		),
	)
	delimReq := storage.DelimiterListRequest{
		Delimiter:         "/",
		ContinuationToken: &sentinel,
	}

	for name, val := range map[string]any{
		"ProviderConfig":       cfg,
		"CredentialProfile":    storage.CredentialProfile(sentinel),
		"CredentialFile":       storage.CredentialFile(sentinel),
		"CredentialEnv":        storage.CredentialEnv([]string{sentinel}),
		"SourceSelector":       sel,
		"GuardedReadSelection": bound,
		"PutOptions":           storage.PutOptions{Precondition: storage.PreconditionMatch(sentinel), Metadata: map[string]string{"k": sentinel}},
		"ReadRequest":          storage.ReadCurrent(sentinel),
		"ReadMetadata":         readResp.Metadata(),
		"ReadResponse":         readResp,
		"PutFailure":           putFail,
		"DelimiterListRequest": delimReq,
	} {
		rendered := fmt.Sprintf("%v | %+v | %#v", val, val, val)
		if strings.Contains(rendered, sentinel) || strings.Contains(rendered, "user-sentinel") {
			t.Errorf("%s leaked sensitive value in %q", name, rendered)
		}
	}

	// Verify SourceReceipt redacts NativeVersion & Validator while preserving Path.
	receiptVal := "validator-secret-sentinel"
	receiptNV := "native-version-secret-sentinel"
	r2 := storage.SourceReceipt{Path: "public-key.txt", NativeVersion: &receiptNV, Validator: &receiptVal}
	r2Fmt := fmt.Sprintf("%v %+v %#v", r2, r2, r2)
	if strings.Contains(r2Fmt, receiptVal) || strings.Contains(r2Fmt, receiptNV) {
		t.Fatalf("SourceReceipt leaked validator/version: %s", r2Fmt)
	}

	// Strong selector validation parity.
	for _, badSel := range []storage.SourceSelector{
		storage.NativeVersionSelector("NULL"),
		storage.NativeVersionSelector("version,one"),
		storage.ValidatorMatchSelector(`W/"weak"`),
		storage.ValidatorMatchSelector("*"),
		storage.ValidatorMatchSelector("unquoted"),
	} {
		if err := badSel.Validate(); err == nil {
			t.Fatalf("expected invalid selector %v to fail", badSel)
		}
	}
	if err := storage.ValidatorMatchSelector(`"etag-1"`).Validate(); err != nil {
		t.Fatalf("valid strong etag rejected: %v", err)
	}
}

func TestCancellationAndOperationControl(t *testing.T) {
	for range 64 {
		latch := storage.NewCancellation()
		cloned := latch
		var wg sync.WaitGroup
		wg.Add(2)
		go func() {
			defer wg.Done()
			cloned.Cancel()
			cloned.Cancel()
		}()
		go func() {
			defer wg.Done()
			select {
			case <-latch.Done():
			case <-time.After(2 * time.Second):
				t.Errorf("cancellation wait timed out")
			}
		}()
		wg.Wait()
		if !latch.IsCancelled() || !cloned.IsCancelled() {
			t.Fatal("latch should be cancelled")
		}
	}

	ctrl := storage.NewOperationControl(time.Now().Add(-time.Millisecond), storage.NewCancellation())
	if kind, tripped := ctrl.Check(); !tripped || kind != storage.ExtErrDeadline {
		t.Fatalf("expired control Check() = (%q, %v), want deadline", kind, tripped)
	}
	ctrl.Cancellation().Cancel()
	if kind, tripped := ctrl.Check(); !tripped || kind != storage.ExtErrCancelled {
		t.Fatalf("cancelled control Check() = (%q, %v), want cancelled", kind, tripped)
	}
}

func TestInspectionErrorCodeMappingAndUnwrapChain(t *testing.T) {
	prov := storage.ProviderLocal
	dim := storage.LimitEntries
	insp := storage.NewInspectionError(&prov, storage.OpList, storage.InspectionLimitExceeded, &dim, 100_000, 100_001)
	if insp.Kind() != storage.KindInspection || insp.Code() != storage.CodeOther {
		t.Fatalf("inspection kind/code = (%q, %q)", insp.Kind(), insp.Code())
	}

	cause := errors.New("contained object write denied")
	op := storage.OpPut
	ioErr := storage.NewIOError(&op, cause)
	fail := storage.NewPutFailure(storage.CommitNotCommitted, storage.NewExtensionError(storage.ExtErrProvider, ioErr))

	var extracted *storage.StorageError
	if !errors.As(fail, &extracted) || extracted.Code() != storage.CodeIO {
		t.Fatalf("errors.As failed to reach StorageError through PutFailure -> ExtensionError")
	}
	if !errors.Is(fail, cause) {
		t.Fatalf("errors.Is failed to reach sanitized cause")
	}
}

type dummyProvider struct{}

func (dummyProvider) ProviderKind() storage.ProviderKind               { return storage.ProviderLocal }
func (dummyProvider) Capabilities() []storage.Capability               { return nil }
func (dummyProvider) ReadResponses() storage.ReadResponseProvider      { return nil }
func (dummyProvider) AdmittedPuts() storage.AdmittedPutProvider        { return nil }
func (dummyProvider) GuardedReads() storage.GuardedReadProvider        { return nil }
func (dummyProvider) DelimiterLists() storage.DelimiterListingProvider { return nil }
func (dummyProvider) List(context.Context, storage.ListOptions) (storage.ListResult, error) {
	return storage.ListResult{}, nil
}
func (dummyProvider) Head(context.Context, string) (storage.ObjectMetadata, error) {
	return storage.ObjectMetadata{}, nil
}
func (dummyProvider) Get(context.Context, string) (io.ReadCloser, error) {
	return io.NopCloser(bytes.NewReader(nil)), nil
}
func (dummyProvider) GetRange(context.Context, storage.GetRangeRequest) (io.ReadCloser, error) {
	return io.NopCloser(bytes.NewReader(nil)), nil
}
func (dummyProvider) Put(context.Context, string, io.Reader, storage.PutOptions) (storage.PutResult, error) {
	return storage.PutResult{}, nil
}
func (dummyProvider) Delete(context.Context, string) error { return nil }
func (dummyProvider) Copy(context.Context, storage.CopyRequest) (storage.CopyResult, error) {
	return storage.CopyResult{}, nil
}
func (dummyProvider) Probe(context.Context) (storage.ProbeResult, error) {
	return storage.ProbeResult{}, storage.NewUnsupportedCapabilityError(storage.ProviderLocal, storage.OpProbe, storage.CapCredentialProbe)
}

func TestProviderCapabilityRefusalHelpers(t *testing.T) {
	var p storage.Provider = dummyProvider{}
	if storage.HasCapability(p, storage.CapDelimiterListing) {
		t.Fatal("unexpected delimiter capability")
	}
	if _, err := storage.RequireDelimiterListing(p); err == nil {
		t.Fatal("expected delimiter refusal")
	}
	if _, err := storage.RequireGuardedReads(p, storage.OpGuardedGet); err == nil {
		t.Fatal("expected guarded read refusal")
	}
}

func TestZeroCredentialSourceAndMalformedWireRefusals(t *testing.T) {
	var zeroCred storage.CredentialSource
	if zeroCred.IsValid() || zeroCred.Mode() != "" || zeroCred.String() != "Unconfigured" {
		t.Fatalf("zero CredentialSource looked configured: mode=%q valid=%v str=%q", zeroCred.Mode(), zeroCred.IsValid(), zeroCred.String())
	}
	if _, err := zeroCred.MarshalJSON(); err == nil {
		t.Fatal("expected zero CredentialSource MarshalJSON to fail")
	}

	var discardedCfg storage.ProviderConfig
	if err := discardedCfg.UnmarshalJSON([]byte(`{"provider":"local","target":{}}`)); err == nil {
		t.Fatal("expected missing credentials to fail UnmarshalJSON")
	}
	if discardedCfg.Credentials.IsValid() || discardedCfg.Credentials.Mode() != "" {
		t.Fatalf("discarded UnmarshalJSON left configured Credentials: %+v", discardedCfg.Credentials)
	}
	if _, err := discardedCfg.MarshalJSON(); err == nil {
		t.Fatal("expected unconfigured ProviderConfig MarshalJSON to fail")
	}

	const marker = "INERT-CRED-MARKER-88421"
	for label, run := range map[string]func() error{
		"cfg_string_credentials": func() error {
			var v storage.ProviderConfig
			return json.Unmarshal([]byte(`{"provider":"s3","target":{},"credentials":"`+marker+`"}`), &v)
		},
		"cfg_string_values_map": func() error {
			var v storage.ProviderConfig
			return json.Unmarshal([]byte(`{"provider":"s3","target":{},"credentials":{"mode":"inline_static","values":"`+marker+`"}}`), &v)
		},
		"cfg_bad_value_under_secret_key": func() error {
			var v storage.ProviderConfig
			return json.Unmarshal([]byte(`{"provider":"s3","target":{},"credentials":{"mode":"inline_static","values":{"`+marker+`":123}}}`), &v)
		},
		"cfg_null_value_under_secret_key": func() error {
			var v storage.ProviderConfig
			return json.Unmarshal([]byte(`{"provider":"s3","target":{},"credentials":{"mode":"inline_env_map","values":{"`+marker+`":null}}}`), &v)
		},
		"cfg_duplicate_secret_key": func() error {
			var v storage.ProviderConfig
			return json.Unmarshal([]byte(`{"provider":"s3","target":{},"credentials":{"mode":"inline_static","values":{"`+marker+`":"a","`+marker+`":"b"}}}`), &v)
		},
		"cfg_unknown_credential_mode": func() error {
			var v storage.ProviderConfig
			return json.Unmarshal([]byte(`{"provider":"s3","target":{},"credentials":{"mode":"`+marker+`"}}`), &v)
		},
		"cfg_string_env_variables": func() error {
			var v storage.ProviderConfig
			return json.Unmarshal([]byte(`{"provider":"s3","target":{},"credentials":{"mode":"env","variables":"`+marker+`"}}`), &v)
		},
		"cfg_unknown_provider": func() error {
			var v storage.ProviderConfig
			return json.Unmarshal([]byte(`{"provider":"`+marker+`","target":{},"credentials":{"mode":"default_chain"}}`), &v)
		},
		"cfg_string_target_extra": func() error {
			var v storage.ProviderConfig
			return json.Unmarshal([]byte(`{"provider":"s3","target":{"extra":"`+marker+`"},"credentials":{"mode":"default_chain"}}`), &v)
		},
		"putopt_string_precondition": func() error {
			var v storage.PutOptions
			return json.Unmarshal([]byte(`{"precondition":"`+marker+`"}`), &v)
		},
		"putopt_unknown_precondition_mode": func() error {
			var v storage.PutOptions
			return json.Unmarshal([]byte(`{"precondition":{"mode":"`+marker+`"}}`), &v)
		},
		"putopt_bad_metadata_under_key": func() error {
			var v storage.PutOptions
			return json.Unmarshal([]byte(`{"metadata":{"`+marker+`":false}}`), &v)
		},
		"cred_kind_unknown_mode": func() error {
			var v storage.CredentialSourceKind
			return json.Unmarshal([]byte(`{"mode":"`+marker+`"}`), &v)
		},
		"marshal_invalid_provider": func() error {
			bad := storage.ProviderConfig{
				Provider:    storage.ProviderKind(marker),
				Credentials: storage.CredentialDefaultChain(),
			}
			_, err := bad.MarshalJSON()
			return err
		},
	} {
		err := run()
		if err == nil {
			t.Fatalf("%s: expected error for malformed input", label)
		}
		if strings.Contains(err.Error(), marker) {
			t.Fatalf("%s: error leaked marker: %v", label, err)
		}
	}
}
