// SPDX-License-Identifier: MIT OR Apache-2.0

package s3_test

import (
	"bytes"
	"context"
	"errors"
	"fmt"
	"io"
	"math"
	"net/http"
	"net/http/httptest"
	"net/url"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"sync/atomic"
	"testing"
	"time"

	"github.com/3leaps/storageprims/s3"
	"github.com/3leaps/storageprims/storage"
	"github.com/aws/smithy-go"
	smithyhttp "github.com/aws/smithy-go/transport/http"
)

type panicOnRead struct{}

func (panicOnRead) Read([]byte) (int, error) {
	panic("unexpected Read before admission or preflight")
}

func testProviderConfig(endpoint, bucket string, rootPrefix *string) storage.ProviderConfig {
	fps := true
	region := "us-east-1"
	return storage.ProviderConfig{
		Provider: storage.ProviderS3,
		Target: storage.TargetConfig{
			Container:      &bucket,
			RootPrefix:     rootPrefix,
			Region:         &region,
			Endpoint:       &endpoint,
			ForcePathStyle: &fps,
		},
		Credentials: storage.CredentialInlineStatic(map[string]string{
			"AWS_ACCESS_KEY_ID":     "AKIAIOSFODNN7EXAMPLE",
			"AWS_SECRET_ACCESS_KEY": "wJalrXUtnFEMI/K7MDENG/bPxRfiCYEXAMPLEKEY",
		}),
	}
}

func mustTestProvider(t *testing.T, endpoint, bucket string, rootPrefix *string) *s3.Provider {
	t.Helper()
	prov, err := s3.FromConfig(context.Background(), testProviderConfig(endpoint, bucket, rootPrefix))
	if err != nil {
		t.Fatalf("FromConfig failed: %v", err)
	}
	return prov
}

func assertNoSDKTypesOrSecretsInError(t *testing.T, err error, forbidden ...string) {
	t.Helper()
	if err == nil {
		t.Fatal("expected non-nil error")
	}
	var apiErr smithy.APIError
	if errors.As(err, &apiErr) {
		t.Fatalf("StorageError leaked smithy.APIError via errors.As: %T", apiErr)
	}
	var opErr *smithy.OperationError
	if errors.As(err, &opErr) {
		t.Fatalf("StorageError leaked *smithy.OperationError via errors.As")
	}
	var respErr *smithyhttp.ResponseError
	if errors.As(err, &respErr) {
		t.Fatalf("StorageError leaked *smithyhttp.ResponseError via errors.As")
	}
	var urlErr *url.Error
	if errors.As(err, &urlErr) {
		t.Fatalf("StorageError leaked *url.Error via errors.As")
	}

	rendered := []string{
		err.Error(),
		fmt.Sprintf("%v", err),
		fmt.Sprintf("%+v", err),
		fmt.Sprintf("%#v", err),
	}
	for cur := errors.Unwrap(err); cur != nil; cur = errors.Unwrap(cur) {
		rendered = append(rendered, cur.Error(), fmt.Sprintf("%#v", cur))
	}
	for _, s := range rendered {
		for _, marker := range forbidden {
			if marker != "" && strings.Contains(s, marker) {
				t.Fatalf("error rendering %q leaked forbidden marker %q", s, marker)
			}
		}
	}
}

func TestRegionalSigningUsesHMACAndRefusesMRAPBeforeNetworkIO(t *testing.T) {
	var seenAuth []string
	var seenRegionSet int32
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.Header.Get("x-amz-region-set") != "" {
			atomic.AddInt32(&seenRegionSet, 1)
		}
		seenAuth = append(seenAuth, r.Header.Get("Authorization"))
		w.Header().Set("ETag", `"etag-1"`)
		w.Header().Set("Content-Length", "0")
		w.WriteHeader(http.StatusOK)
	}))
	defer srv.Close()

	prov := mustTestProvider(t, srv.URL, "regional-bucket", nil)
	ctx := context.Background()

	if _, err := prov.Head(ctx, "k1"); err != nil {
		t.Fatalf("Head failed: %v", err)
	}
	sel, err := prov.BindGuardedRead("k1", storage.ValidatorMatchSelector(`"etag-1"`))
	if err != nil {
		t.Fatal(err)
	}
	if _, err := prov.GuardedHead(ctx, sel); err != nil {
		t.Fatalf("GuardedHead failed: %v", err)
	}
	var zero uint64
	prep, extErr := prov.AdmitPut("k1", storage.PutOptions{ContentLength: &zero}, storage.WriteModeSinglePart)
	if extErr != nil {
		t.Fatal(extErr)
	}
	ctrl := storage.NewOperationControl(time.Now().Add(5*time.Second), storage.NewCancellation())
	if _, pf := prep.Execute(bytes.NewReader(nil), ctrl); pf != nil {
		t.Fatalf("PreparedPut failed: %v", pf)
	}

	if atomic.LoadInt32(&seenRegionSet) != 0 {
		t.Fatal("unexpected SigV4a x-amz-region-set header")
	}
	if len(seenAuth) != 3 {
		t.Fatalf("expected 3 signed requests, got %d", len(seenAuth))
	}
	for i, auth := range seenAuth {
		if !strings.HasPrefix(auth, "AWS4-HMAC-SHA256 ") || !strings.Contains(auth, "/us-east-1/s3/aws4_request") {
			t.Fatalf("call %d did not use regional AWS4-HMAC-SHA256: %q", i, auth)
		}
	}

	// MRAP ARN must fail closed before opening any HTTP connection.
	var mrapHits atomic.Int32
	mrapSrv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		mrapHits.Add(1)
		w.WriteHeader(http.StatusOK)
	}))
	defer mrapSrv.Close()

	mrapARN := "arn:aws:s3::123456789012:accesspoint/sample.mrap"
	mrapProv := mustTestProvider(t, mrapSrv.URL, mrapARN, nil)

	_, headErr := mrapProv.Head(ctx, "obj.txt")
	assertNoSDKTypesOrSecretsInError(t, headErr, "wJalrXUtnFEMI")
	if se, ok := storage.AsStorageError(headErr); !ok || se.Kind() != storage.KindProviderUnavailable {
		t.Fatalf("expected ProviderUnavailable on MRAP Head, got %v", headErr)
	}

	_, ghErr := mrapProv.ObserveSource(ctx, "obj.txt")
	assertNoSDKTypesOrSecretsInError(t, ghErr, "wJalrXUtnFEMI")

	mrapPrep, extErr := mrapProv.AdmitPut("obj.txt", storage.PutOptions{ContentLength: &zero}, storage.WriteModeSinglePart)
	if extErr != nil {
		t.Fatal(extErr)
	}
	_, mrapPF := mrapPrep.Execute(bytes.NewReader(nil), storage.NewOperationControl(time.Now().Add(5*time.Second), storage.NewCancellation()))
	if mrapPF == nil || mrapPF.Commit() != storage.CommitUnknown {
		t.Fatalf("expected CommitUnknown on MRAP PreparedPut, got %#v", mrapPF)
	}
	assertNoSDKTypesOrSecretsInError(t, mrapPF, "wJalrXUtnFEMI")
	if mrapHits.Load() != 0 {
		t.Fatalf("expected 0 network calls on MRAP ARN, got %d", mrapHits.Load())
	}
}

func TestCredentialBoundariesAndSecrevCarryForwards(t *testing.T) {
	ctx := context.Background()
	bucket := "cred-bucket"
	region := "us-east-1"

	// 1. Unconfigured zero CredentialSource rejected at construction.
	_, err := s3.FromConfig(ctx, storage.ProviderConfig{
		Provider: storage.ProviderS3,
		Target:   storage.TargetConfig{Container: &bucket, Region: &region},
	})
	if se, ok := storage.AsStorageError(err); !ok || se.Kind() != storage.KindInvalidArgument || se.Argument() != "credentials.mode" {
		t.Fatalf("expected InvalidArgument on credentials.mode for zero CredentialSource, got %v", err)
	}

	// 2. CredentialsFile (empty and non-empty) rejected without path disclosure.
	for _, secretPath := range []string{"", "/private/secret/aws-creds-sentinel.ini"} {
		_, cfErr := s3.FromConfig(ctx, storage.ProviderConfig{
			Provider:    storage.ProviderS3,
			Target:      storage.TargetConfig{Container: &bucket, Region: &region},
			Credentials: storage.CredentialFile(secretPath),
		})
		if se, ok := storage.AsStorageError(cfErr); !ok || se.Kind() != storage.KindInvalidArgument || se.Argument() != "credentials.mode" {
			t.Fatalf("CredentialsFile(%q): got %v", secretPath, cfErr)
		}
		if secretPath != "" {
			assertNoSDKTypesOrSecretsInError(t, cfErr, secretPath, "aws-creds-sentinel")
		}
	}

	// 3. Empty/whitespace/control-char Profile names rejected without value disclosure or ambient fallback.
	t.Setenv("AWS_ACCESS_KEY_ID", "AMBIENT_SHOULD_NOT_WIN")
	t.Setenv("AWS_SECRET_ACCESS_KEY", "AMBIENT_SECRET_SENTINEL")
	for _, badProfile := range []string{"", "   ", "bad\nprofile-sentinel", "bad\x00profile"} {
		_, pErr := s3.FromConfig(ctx, storage.ProviderConfig{
			Provider:    storage.ProviderS3,
			Target:      storage.TargetConfig{Container: &bucket, Region: &region},
			Credentials: storage.CredentialProfile(badProfile),
		})
		if se, ok := storage.AsStorageError(pErr); !ok || se.Kind() != storage.KindInvalidArgument || se.Argument() != "credentials.name" {
			t.Fatalf("CredentialProfile(%q): got %v", badProfile, pErr)
		}
		assertNoSDKTypesOrSecretsInError(t, pErr, "profile-sentinel", "AMBIENT_SECRET_SENTINEL")
	}

	// 4. Missing InlineStatic and Env keys never echo provided secret values.
	_, inErr := s3.FromConfig(ctx, storage.ProviderConfig{
		Provider: storage.ProviderS3,
		Target:   storage.TargetConfig{Container: &bucket, Region: &region},
		Credentials: storage.CredentialInlineStatic(map[string]string{
			"AWS_SECRET_ACCESS_KEY": "SUPER_SECRET_INLINE_SENTINEL",
		}),
	})
	assertNoSDKTypesOrSecretsInError(t, inErr, "SUPER_SECRET_INLINE_SENTINEL")

	t.Setenv("CUSTOM_SECRET_ONLY", "SUPER_SECRET_ENV_SENTINEL")
	_, envErr := s3.FromConfig(ctx, storage.ProviderConfig{
		Provider:    storage.ProviderS3,
		Target:      storage.TargetConfig{Container: &bucket, Region: &region},
		Credentials: storage.CredentialEnv([]string{"CUSTOM_SECRET_ONLY"}),
	})
	assertNoSDKTypesOrSecretsInError(t, envErr, "SUPER_SECRET_ENV_SENTINEL")
}

func TestCredentialResolutionModesIsolationAndPrecedence(t *testing.T) {
	var gotAuth string
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		gotAuth = r.Header.Get("Authorization")
		w.WriteHeader(http.StatusOK)
	}))
	defer srv.Close()

	tmp := t.TempDir()
	credsFile := filepath.Join(tmp, "credentials")
	cfgFile := filepath.Join(tmp, "config")
	if err := os.WriteFile(credsFile, []byte("[isolated]\naws_access_key_id = PROFILEAKID123\naws_secret_access_key = profilesecret\n[chainprofile]\naws_access_key_id = CHAINPROFILEAKID\naws_secret_access_key = chainsecret\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(cfgFile, []byte("[profile isolated]\nregion = us-east-1\n[profile chainprofile]\nregion = us-east-1\n"), 0o600); err != nil {
		t.Fatal(err)
	}

	t.Setenv("AWS_SHARED_CREDENTIALS_FILE", credsFile)
	t.Setenv("AWS_CONFIG_FILE", cfgFile)
	t.Setenv("AWS_ACCESS_KEY_ID", "ENVAKID999")
	t.Setenv("AWS_SECRET_ACCESS_KEY", "envsecret999")
	t.Setenv("AWS_PROFILE", "chainprofile")

	bucket := "b"
	region := "us-east-1"
	ep := srv.URL
	fps := true
	target := storage.TargetConfig{Container: &bucket, Region: &region, Endpoint: &ep, ForcePathStyle: &fps}

	// 1. CredentialProfile("isolated") uses named profile even when AWS_ACCESS_KEY_ID is set in env!
	pProf, err := s3.FromConfig(context.Background(), storage.ProviderConfig{
		Provider:    storage.ProviderS3,
		Target:      target,
		Credentials: storage.CredentialProfile("isolated"),
	})
	if err != nil {
		t.Fatalf("CredentialProfile failed: %v", err)
	}
	if _, err := pProf.Head(context.Background(), "x"); err != nil {
		t.Fatal(err)
	}
	if !strings.Contains(gotAuth, "Credential=PROFILEAKID123/") {
		t.Fatalf("expected PROFILEAKID123 in Authorization, got %q", gotAuth)
	}

	// 2. DefaultChain prefers env over AWS_PROFILE when both are set.
	pDef, err := s3.FromConfig(context.Background(), storage.ProviderConfig{
		Provider:    storage.ProviderS3,
		Target:      target,
		Credentials: storage.CredentialDefaultChain(),
	})
	if err != nil {
		t.Fatal(err)
	}
	if _, err := pDef.Head(context.Background(), "x"); err != nil {
		t.Fatal(err)
	}
	if !strings.Contains(gotAuth, "Credential=ENVAKID999/") {
		t.Fatalf("expected ENVAKID999 in DefaultChain Authorization, got %q", gotAuth)
	}

	// 3. DefaultChain falls back to AWS_PROFILE when env keys are unset.
	t.Setenv("AWS_ACCESS_KEY_ID", "")
	t.Setenv("AWS_SECRET_ACCESS_KEY", "")
	pFallback, err := s3.FromConfig(context.Background(), storage.ProviderConfig{
		Provider:    storage.ProviderS3,
		Target:      target,
		Credentials: storage.CredentialDefaultChain(),
	})
	if err != nil {
		t.Fatal(err)
	}
	if _, err := pFallback.Head(context.Background(), "x"); err != nil {
		t.Fatal(err)
	}
	if !strings.Contains(gotAuth, "Credential=CHAINPROFILEAKID/") {
		t.Fatalf("expected CHAINPROFILEAKID fallback, got %q", gotAuth)
	}

	// 4. CredentialEnv uses ONLY listed variables, ignoring AWS_PROFILE.
	t.Setenv("access_key", "SCOPEDENVAKID")
	t.Setenv("secret_key", "scopedsecret")
	pEnv, err := s3.FromConfig(context.Background(), storage.ProviderConfig{
		Provider:    storage.ProviderS3,
		Target:      target,
		Credentials: storage.CredentialEnv([]string{"access_key", "secret_key"}),
	})
	if err != nil {
		t.Fatal(err)
	}
	if _, err := pEnv.Head(context.Background(), "x"); err != nil {
		t.Fatal(err)
	}
	if !strings.Contains(gotAuth, "Credential=SCOPEDENVAKID/") {
		t.Fatalf("expected SCOPEDENVAKID, got %q", gotAuth)
	}
}

func TestFromURIRootPrefixCapabilitiesHeadersAndAdmissionValidation(t *testing.T) {
	ctx := context.Background()
	deadEndpoint := "http://127.0.0.1:9"

	// Dual root sources fail without disclosing either path.
	uri, err := storage.ParseURI("s3://my-bucket/secret-uri-root/")
	if err != nil {
		t.Fatal(err)
	}
	cfgRoot := "secret-cfg-root"
	cfg := testProviderConfig(deadEndpoint, "my-bucket", &cfgRoot)
	_, dualErr := s3.FromURI(ctx, uri, cfg)
	assertNoSDKTypesOrSecretsInError(t, dualErr, "secret-uri-root", "secret-cfg-root")
	if se, ok := storage.AsStorageError(dualErr); !ok || se.Argument() != "target.root_prefix" {
		t.Fatalf("expected target.root_prefix InvalidArgument, got %v", dualErr)
	}

	// Slash-only URI root + configured root succeeds.
	slashURI, err := storage.ParseURI("s3://my-bucket///")
	if err != nil {
		t.Fatal(err)
	}
	prov, err := s3.FromURI(ctx, slashURI, cfg)
	if err != nil {
		t.Fatalf("expected slash URI + cfg root success: %v", err)
	}
	if rp, ok := prov.RootPrefix(); !ok || rp != "secret-cfg-root" {
		t.Fatalf("unexpected RootPrefix: %q %v", rp, ok)
	}

	// Endpoint userinfo sanitized in String/GoString and GuardedReadTargetIdentity.
	userinfoEp := "https://alice:super-secret-pass@s3.example.com:9000"
	provSan := mustTestProvider(t, userinfoEp, "my-bucket", nil)
	for _, s := range []string{provSan.String(), fmt.Sprintf("%#v", provSan), provSan.GuardedReadTargetIdentity()} {
		if strings.Contains(s, "alice") || strings.Contains(s, "super-secret-pass") {
			t.Fatalf("userinfo leaked in %q", s)
		}
		if !strings.Contains(s, "https://***@s3.example.com:9000") {
			t.Fatalf("expected sanitized endpoint in %q", s)
		}
	}

	// Exact 4 capabilities, no CapMultipartUpload.
	wantCaps := []storage.Capability{
		storage.CapDelimiterListing,
		storage.CapCredentialProbe,
		storage.CapConditionalPut,
		storage.CapGuardedRead,
	}
	if !slices.Equal(prov.Capabilities(), wantCaps) {
		t.Fatalf("Capabilities=%v, want %v", prov.Capabilities(), wantCaps)
	}

	// SupportsDelimiter without I/O against dead endpoint.
	dl := prov.DelimiterLists()
	if !dl.SupportsDelimiter("/") || !dl.SupportsDelimiter("..") || !dl.SupportsDelimiter("🦀") || !dl.SupportsDelimiter(strings.Repeat("a", 1024)) {
		t.Fatal("expected valid delimiters supported")
	}
	if dl.SupportsDelimiter("") || dl.SupportsDelimiter("\x00") || dl.SupportsDelimiter("\n") || dl.SupportsDelimiter("\x7f") || dl.SupportsDelimiter(strings.Repeat("a", 1025)) {
		t.Fatal("expected invalid delimiters rejected")
	}

	// List prefix validation (rejects leading "/" and URI schemes, allows ".." and "docs/http://archive/").
	for _, badPref := range []string{"/leading", "s3://bucket/k", "https://example.com/k"} {
		bp := badPref
		if _, err := prov.List(ctx, storage.ListOptions{Prefix: &bp}); err == nil {
			t.Fatalf("expected List prefix %q rejected", badPref)
		}
	}
	// Overflow max_keys rejected before network I/O without echoing value.
	maxU32 := uint32(math.MaxUint32)
	_, mkErr := prov.List(ctx, storage.ListOptions{MaxKeys: &maxU32})
	assertNoSDKTypesOrSecretsInError(t, mkErr, "4294967295")
	if se, ok := storage.AsStorageError(mkErr); !ok || se.Argument() != "max_keys" {
		t.Fatalf("expected max_keys InvalidArgument, got %v", mkErr)
	}

	// Copy empty absolute keys rejected before network I/O.
	for _, emptyURI := range []string{"s3://b", "s3://b/", "s3://b////"} {
		if _, err := prov.Copy(ctx, storage.CopyRequest{Source: emptyURI, Destination: "dst"}); err == nil {
			t.Fatalf("expected empty source %q rejected", emptyURI)
		}
		if _, err := prov.Copy(ctx, storage.CopyRequest{Source: "src", Destination: emptyURI}); err == nil {
			t.Fatalf("expected empty destination %q rejected", emptyURI)
		}
	}

	// Put & AdmitPut preflight validation (never polls panicOnRead or dials 127.0.0.1:9!).
	ap := prov.AdmittedPuts()
	max5GiB := s3.MaxSinglePutBytes
	over5GiB := s3.MaxSinglePutBytes + 1

	// Exact 5 GiB admitted without I/O.
	if _, extErr := ap.AdmitPut("ok.bin", storage.PutOptions{ContentLength: &max5GiB}, storage.WriteModeSinglePart); extErr != nil {
		t.Fatalf("expected exact 5 GiB admitted: %v", extErr)
	}
	// > 5 GiB rejected on both Put and AdmitPut without polling panicOnRead.
	if _, err := prov.Put(ctx, "big.bin", panicOnRead{}, storage.PutOptions{ContentLength: &over5GiB}); err == nil {
		t.Fatal("expected Put >5 GiB rejected")
	}
	if _, extErr := ap.AdmitPut("big.bin", storage.PutOptions{ContentLength: &over5GiB}, storage.WriteModeSinglePart); extErr == nil || extErr.Kind() != storage.ExtErrLengthLimit {
		t.Fatalf("expected ExtErrLengthLimit, got %v", extErr)
	}
	// Missing ContentLength rejected.
	if _, extErr := ap.AdmitPut("nolength.bin", storage.PutOptions{}, storage.WriteModeSinglePart); extErr == nil || extErr.Kind() != storage.ExtErrLengthRequired {
		t.Fatalf("expected ExtErrLengthRequired, got %v", extErr)
	}
	// Empty / slash-only key rejected.
	if _, extErr := ap.AdmitPut("///", storage.PutOptions{ContentLength: &max5GiB}, storage.WriteModeSinglePart); extErr == nil || extErr.Kind() != storage.ExtErrInvalidRequest {
		t.Fatalf("expected empty key ExtErrInvalidRequest, got %v", extErr)
	}

	// Header injection, non-ASCII, empty metadata key, and case-colliding metadata rejected without echoing caller bytes.
	badCT := "text/plain\r\nX-Injected: secret-header-sentinel"
	_, ctErr := prov.Put(ctx, "k", panicOnRead{}, storage.PutOptions{ContentLength: &max5GiB, ContentType: &badCT})
	assertNoSDKTypesOrSecretsInError(t, ctErr, "secret-header-sentinel")

	nonASCIICT := "text/é"
	_, ctErr2 := prov.Put(ctx, "k", panicOnRead{}, storage.PutOptions{ContentLength: &max5GiB, ContentType: &nonASCIICT})
	assertNoSDKTypesOrSecretsInError(t, ctErr2, "é")

	dupMeta := map[string]string{"Alpha": "1", "alpha": "2"}
	if _, extErr := ap.AdmitPut("k", storage.PutOptions{ContentLength: &max5GiB, Metadata: dupMeta}, storage.WriteModeSinglePart); extErr == nil || extErr.Kind() != storage.ExtErrInvalidRequest {
		t.Fatalf("expected duplicate case-insensitive metadata rejected, got %v", extErr)
	}
	emptyKeyMeta := map[string]string{"": "secret-meta-sentinel"}
	_, mkMetaErr := prov.Put(ctx, "k", panicOnRead{}, storage.PutOptions{ContentLength: &max5GiB, Metadata: emptyKeyMeta})
	assertNoSDKTypesOrSecretsInError(t, mkMetaErr, "secret-meta-sentinel")

	// Empty, unquoted, control, and non-ASCII match tokens rejected without token disclosure, while strong & weak valid ETags are accepted.
	for _, validTok := range []string{`"opaque"`, `W/"weak-form"`, `""`, `"!#$%&'()*+,-./:;<=>?@[]^_{|}~"`} {
		if _, extErr := ap.AdmitPut("k", storage.PutOptions{
			ContentLength: &max5GiB,
			Precondition:  storage.PreconditionMatch(validTok),
		}, storage.WriteModeSinglePart); extErr != nil {
			t.Fatalf("expected valid match token %q accepted, got %v", validTok, extErr)
		}
	}
	for _, invalidTok := range []string{"", "unquoted-token-sentinel", "\"bad\ntoken-sentinel\"", "\"bad\x00token\"", "\"bad\x7ftoken\"", "\"é-sentinel\""} {
		_, mErr := prov.Put(ctx, "k", panicOnRead{}, storage.PutOptions{
			ContentLength: &max5GiB,
			Precondition:  storage.PreconditionMatch(invalidTok),
		})
		assertNoSDKTypesOrSecretsInError(t, mErr, "unquoted-token-sentinel", "token-sentinel", "é-sentinel")
		if _, extErr := ap.AdmitPut("k", storage.PutOptions{
			ContentLength: &max5GiB,
			Precondition:  storage.PreconditionMatch(invalidTok),
		}, storage.WriteModeSinglePart); extErr == nil || extErr.Kind() != storage.ExtErrInvalidRequest {
			t.Fatalf("expected invalid match token %q rejected in AdmitPut, got %v", invalidTok, extErr)
		}
	}

	// PreparedPut String()/GoString() must redact resolvedKey, rootPrefix, match tokens, and user metadata.
	prepRedact, extErr := ap.AdmitPut("secret-key-sentinel.bin", storage.PutOptions{
		ContentLength: &max5GiB,
		Precondition:  storage.PreconditionMatch(`"secret-etag-token"`),
		Metadata:      map[string]string{"owner": "secret-meta-owner"},
	}, storage.WriteModeSinglePart)
	if extErr != nil {
		t.Fatalf("AdmitPut failed: %v", extErr)
	}
	formattedPrep := fmt.Sprintf("%v | %+v | %#v", prepRedact, prepRedact, prepRedact)
	for _, forbidden := range []string{"secret-key-sentinel", "tenant-a", "secret-etag-token", "secret-meta-owner"} {
		if strings.Contains(formattedPrep, forbidden) {
			t.Fatalf("PreparedPut formatting leaked %q: %s", forbidden, formattedPrep)
		}
	}

	// SupportsDelimiter rejects invalid UTF-8 bytes.
	if prov.SupportsDelimiter("\xff") {
		t.Fatal("expected SupportsDelimiter to reject invalid UTF-8 byte")
	}

	// FromURI sanitizes userinfo on invalid scheme/empty-container URI inputs.
	badURI := storage.StorageURI{
		Raw:      "https://user:secret-uri-pass@s3.example.test/bucket",
		Provider: storage.ProviderGCS,
	}
	_, uriErr := s3.FromURI(ctx, badURI, cfg)
	assertNoSDKTypesOrSecretsInError(t, uriErr, "secret-uri-pass")
}

func TestProxyIsolationIncompleteProfileRefusalAndBrokenAmbientProfileBypass(t *testing.T) {
	ctx := context.Background()

	// 1. Ambient HTTP_PROXY / HTTPS_PROXY must be ignored (Proxy == nil).
	var proxyHits atomic.Int32
	proxySrv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		proxyHits.Add(1)
		w.WriteHeader(http.StatusBadGateway)
	}))
	defer proxySrv.Close()

	originSrv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.WriteHeader(http.StatusOK)
	}))
	defer originSrv.Close()

	t.Setenv("HTTP_PROXY", proxySrv.URL)
	t.Setenv("HTTPS_PROXY", proxySrv.URL)
	t.Setenv("NO_PROXY", "")

	prov := mustTestProvider(t, originSrv.URL, "proxy-test-bucket", nil)
	if _, err := prov.Probe(ctx); err != nil {
		t.Fatalf("Probe failed against origin server: %v", err)
	}
	if got := proxyHits.Load(); got != 0 {
		t.Fatalf("expected 0 proxy hits with hardened transport, got %d", got)
	}

	// 2. CredModeProfile with a credentials-less [profile] section must fail closed at FromConfig.
	tmp := t.TempDir()
	cfgFile := filepath.Join(tmp, "config")
	credFile := filepath.Join(tmp, "credentials")
	if err := os.WriteFile(cfgFile, []byte("[profile regiononly]\nregion = us-west-2\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(credFile, []byte(""), 0o600); err != nil {
		t.Fatal(err)
	}
	t.Setenv("AWS_CONFIG_FILE", cfgFile)
	t.Setenv("AWS_SHARED_CREDENTIALS_FILE", credFile)

	bucket := "prof-bucket"
	region := "us-east-1"
	_, profErr := s3.FromConfig(ctx, storage.ProviderConfig{
		Provider:    storage.ProviderS3,
		Target:      storage.TargetConfig{Container: &bucket, Region: &region},
		Credentials: storage.CredentialProfile("regiononly"),
	})
	if se, ok := storage.AsStorageError(profErr); !ok || se.Kind() != storage.KindInvalidCredentials {
		t.Fatalf("expected InvalidCredentials for credentials-less profile, got %v", profErr)
	}
	assertNoSDKTypesOrSecretsInError(t, profErr, "regiononly", cfgFile)

	// 3. CredModeInlineStatic / InlineEnvMap / Env must succeed even when ambient AWS_PROFILE is broken/nonexistent.
	t.Setenv("AWS_PROFILE", "nonexistent-broken-profile-sentinel")
	t.Setenv("access_key", "AKIAIOSFODNN7EXAMPLE")
	t.Setenv("secret_key", "wJalrXUtnFEMI/K7MDENG/bPxRfiCYEXAMPLEKEY")
	ep := originSrv.URL
	fps := true
	for _, cs := range []storage.CredentialSource{
		storage.CredentialInlineStatic(map[string]string{
			"AWS_ACCESS_KEY_ID":     "AKIAIOSFODNN7EXAMPLE",
			"AWS_SECRET_ACCESS_KEY": "wJalrXUtnFEMI/K7MDENG/bPxRfiCYEXAMPLEKEY",
		}),
		storage.CredentialInlineEnvMap(map[string]string{
			"AWS_ACCESS_KEY_ID":     "AKIAIOSFODNN7EXAMPLE",
			"AWS_SECRET_ACCESS_KEY": "wJalrXUtnFEMI/K7MDENG/bPxRfiCYEXAMPLEKEY",
		}),
		storage.CredentialEnv([]string{"access_key", "secret_key"}),
	} {
		p, err := s3.FromConfig(ctx, storage.ProviderConfig{
			Provider:    storage.ProviderS3,
			Target:      storage.TargetConfig{Container: &bucket, Region: &region, Endpoint: &ep, ForcePathStyle: &fps},
			Credentials: cs,
		})
		if err != nil {
			t.Fatalf("mode %s failed under broken ambient AWS_PROFILE: %v", cs.Mode(), err)
		}
		if _, err := p.Probe(ctx); err != nil {
			t.Fatalf("mode %s Probe failed: %v", cs.Mode(), err)
		}
	}
}

func TestDotSegmentWirePreservationAndNilBodyRejection(t *testing.T) {
	ctx := context.Background()
	var gotURI atomic.Value
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		gotURI.Store(r.RequestURI)
		w.Header().Set("Content-Length", "2")
		w.WriteHeader(http.StatusOK)
		_, _ = w.Write([]byte("ok"))
	}))
	defer srv.Close()

	root := "tenant-a"
	prov := mustTestProvider(t, srv.URL, "dot-bucket", &root)
	rc, err := prov.Get(ctx, "../tenant-b/secret.txt")
	if err != nil {
		t.Fatalf("Get with dot-segment key failed: %v", err)
	}
	_, _ = io.ReadAll(rc)
	_ = rc.Close()

	rawURI, _ := gotURI.Load().(string)
	uriPath, _, _ := strings.Cut(rawURI, "?")
	if uriPath != "/dot-bucket/tenant-a/../tenant-b/secret.txt" {
		t.Fatalf("expected literal uncleaned dot-segments on wire, got %q (raw %q)", uriPath, rawURI)
	}

	// Nil body rejected pre-IO in both Put and PreparedPut.Execute.
	five := uint64(5)
	if _, putNilErr := prov.Put(ctx, "nil.bin", nil, storage.PutOptions{ContentLength: &five}); putNilErr == nil {
		t.Fatal("expected Put(nil body) to fail")
	}
	prep, _ := prov.AdmitPut("nil.bin", storage.PutOptions{ContentLength: &five}, storage.WriteModeSinglePart)
	_, pfNil := prep.Execute(nil, storage.NewOperationControl(time.Now().Add(5*time.Second), storage.NewCancellation()))
	if pfNil == nil || pfNil.Commit() != storage.CommitNotStarted || pfNil.Err().Kind() != storage.ExtErrInvalidRequest {
		t.Fatalf("expected Execute(nil) -> CommitNotStarted + ExtErrInvalidRequest, got %#v", pfNil)
	}
}
