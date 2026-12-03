//go:build integration

// SPDX-License-Identifier: MIT OR Apache-2.0

package s3_test

import (
	"bytes"
	"context"
	"fmt"
	"io"
	"math"
	"os"
	"slices"
	"sync/atomic"
	"testing"
	"time"

	"github.com/3leaps/storageprims/s3"
	"github.com/3leaps/storageprims/storage"
	awscfg "github.com/aws/aws-sdk-go-v2/aws"
	"github.com/aws/aws-sdk-go-v2/credentials"
	awss3 "github.com/aws/aws-sdk-go-v2/service/s3"
	"github.com/aws/aws-sdk-go-v2/service/s3/types"
)

var itSeq atomic.Uint64

func localstackEndpoint() string {
	if ep := os.Getenv("STORAGEPRIMS_S3_TEST_ENDPOINT"); ep != "" {
		return ep
	}
	return "http://127.0.0.1:4566"
}

func newAdminS3Client(endpoint string) *awss3.Client {
	cfg := awscfg.Config{
		Region:      "us-east-1",
		Credentials: credentials.NewStaticCredentialsProvider("test", "test", ""),
	}
	return awss3.NewFromConfig(cfg, func(o *awss3.Options) {
		o.UsePathStyle = true
		o.BaseEndpoint = awscfg.String(endpoint)
		o.RequestChecksumCalculation = awscfg.RequestChecksumCalculationWhenRequired
		o.ResponseChecksumValidation = awscfg.ResponseChecksumValidationWhenRequired
	})
}

func createTestBucket(t *testing.T, versioned bool) (string, *awss3.Client) {
	t.Helper()
	ctx := context.Background()
	ep := localstackEndpoint()
	admin := newAdminS3Client(ep)
	bucket := fmt.Sprintf("storageprims-go-it-%d-%d", time.Now().UnixNano(), itSeq.Add(1))

	if _, err := admin.CreateBucket(ctx, &awss3.CreateBucketInput{
		Bucket: awscfg.String(bucket),
	}); err != nil {
		t.Fatalf("CreateBucket(%s) failed against LocalStack (%s): %v", bucket, ep, err)
	}
	if versioned {
		if _, err := admin.PutBucketVersioning(ctx, &awss3.PutBucketVersioningInput{
			Bucket: awscfg.String(bucket),
			VersioningConfiguration: &types.VersioningConfiguration{
				Status: types.BucketVersioningStatusEnabled,
			},
		}); err != nil {
			t.Fatalf("PutBucketVersioning(%s) failed: %v", bucket, err)
		}
	}

	t.Cleanup(func() {
		// Best-effort cleanup of objects and versions before deleting bucket.
		vers, err := admin.ListObjectVersions(ctx, &awss3.ListObjectVersionsInput{Bucket: awscfg.String(bucket)})
		if err == nil {
			for _, v := range vers.Versions {
				_, _ = admin.DeleteObject(ctx, &awss3.DeleteObjectInput{
					Bucket:    awscfg.String(bucket),
					Key:       v.Key,
					VersionId: v.VersionId,
				})
			}
			for _, dm := range vers.DeleteMarkers {
				_, _ = admin.DeleteObject(ctx, &awss3.DeleteObjectInput{
					Bucket:    awscfg.String(bucket),
					Key:       dm.Key,
					VersionId: dm.VersionId,
				})
			}
		}
		_, _ = admin.DeleteBucket(ctx, &awss3.DeleteBucketInput{Bucket: awscfg.String(bucket)})
	})

	return bucket, admin
}

func newLocalstackProvider(t *testing.T, bucket string, rootPrefix *string) *s3.Provider {
	t.Helper()
	ep := localstackEndpoint()
	fps := true
	region := "us-east-1"
	prov, err := s3.FromConfig(context.Background(), storage.ProviderConfig{
		Provider: storage.ProviderS3,
		Target: storage.TargetConfig{
			Container:      &bucket,
			RootPrefix:     rootPrefix,
			Region:         &region,
			Endpoint:       &ep,
			ForcePathStyle: &fps,
		},
		Credentials: storage.CredentialInlineStatic(map[string]string{
			"AWS_ACCESS_KEY_ID":     "test",
			"AWS_SECRET_ACCESS_KEY": "test",
		}),
	})
	if err != nil {
		t.Fatalf("newLocalstackProvider failed: %v", err)
	}
	return prov
}

func TestIntegrationS3RoundTripsAndNativeCopy(t *testing.T) {
	ctx := context.Background()
	bucket, _ := createTestBucket(t, false)
	prov := newLocalstackProvider(t, bucket, nil)

	payload := []byte("hello-localstack-go")
	sz := uint64(len(payload))
	ct := "text/plain"
	putRes, err := prov.Put(ctx, "items/hello.txt", bytes.NewReader(payload), storage.PutOptions{
		ContentLength: &sz,
		ContentType:   &ct,
		Metadata:      map[string]string{"env": "integration"},
	})
	if err != nil {
		t.Fatalf("Put failed: %v", err)
	}
	if putRes.Path != "items/hello.txt" || putRes.ETag == nil {
		t.Fatalf("unexpected PutResult: %+v", putRes)
	}

	head, err := prov.Head(ctx, "items/hello.txt")
	if err != nil {
		t.Fatalf("Head failed: %v", err)
	}
	if head.Size != sz || head.Metadata["env"] != "integration" {
		t.Fatalf("unexpected Head: %+v", head)
	}

	rc, err := prov.Get(ctx, "items/hello.txt")
	if err != nil {
		t.Fatal(err)
	}
	got, err := io.ReadAll(rc)
	_ = rc.Close()
	if err != nil || !bytes.Equal(got, payload) {
		t.Fatalf("Get mismatch: %q err=%v", got, err)
	}

	// Native same-bucket Copy with reserved characters in destination key
	dstKey := "copied/path with spaces/a+b#c.txt"
	cpRes, err := prov.Copy(ctx, storage.CopyRequest{
		Source:      "items/hello.txt",
		Destination: dstKey,
	})
	if err != nil {
		t.Fatalf("Copy failed: %v", err)
	}
	if cpRes.Strategy != storage.CopyStrategyNative || cpRes.DestinationETag == nil {
		t.Fatalf("unexpected CopyResult: %+v", cpRes)
	}
	rcCp, err := prov.Get(ctx, dstKey)
	if err != nil {
		t.Fatal(err)
	}
	gotCp, _ := io.ReadAll(rcCp)
	_ = rcCp.Close()
	if !bytes.Equal(gotCp, payload) {
		t.Fatalf("copied payload mismatch: %q", gotCp)
	}

	// Idempotent double Delete
	if err := prov.Delete(ctx, "items/hello.txt"); err != nil {
		t.Fatalf("first Delete failed: %v", err)
	}
	if err := prov.Delete(ctx, "items/hello.txt"); err != nil {
		t.Fatalf("second idempotent Delete failed: %v", err)
	}
	if _, err := prov.Head(ctx, "items/hello.txt"); !storage.IsNotFound(err) {
		t.Fatalf("expected NotFound after Delete, got %v", err)
	}
}

func TestIntegrationS3ConditionalPutAndTransportDistinction(t *testing.T) {
	ctx := context.Background()
	bucket, _ := createTestBucket(t, false)
	prov := newLocalstackProvider(t, bucket, nil)

	v1 := []byte("version-1")
	sz1 := uint64(len(v1))
	res1, err := prov.Put(ctx, "cas/head.json", bytes.NewReader(v1), storage.PutOptions{
		ContentLength: &sz1,
		Precondition:  storage.PreconditionMustNotExist(),
	})
	if err != nil {
		t.Fatalf("initial MustNotExist Put failed: %v", err)
	}

	// Duplicate MustNotExist -> ConflictAlreadyExists
	_, dupErr := prov.Put(ctx, "cas/head.json", bytes.NewReader(v1), storage.PutOptions{
		ContentLength: &sz1,
		Precondition:  storage.PreconditionMustNotExist(),
	})
	if ck, ok := storage.IsConflict(dupErr); !ok || ck != storage.ConflictAlreadyExists {
		t.Fatalf("expected ConflictAlreadyExists, got %v (%v)", dupErr, ck)
	}

	// Matching Match(firstETag) -> succeeds
	v2 := []byte("version-22")
	sz2 := uint64(len(v2))
	res2, err := prov.Put(ctx, "cas/head.json", bytes.NewReader(v2), storage.PutOptions{
		ContentLength: &sz2,
		Precondition:  storage.PreconditionMatch(*res1.ETag),
	})
	if err != nil || res2.ETag == nil {
		t.Fatalf("matching Match Put failed: %v", err)
	}

	// Stale Match(firstETag) -> ConflictTokenMismatch
	_, staleErr := prov.Put(ctx, "cas/head.json", bytes.NewReader(v1), storage.PutOptions{
		ContentLength: &sz1,
		Precondition:  storage.PreconditionMatch(*res1.ETag),
	})
	if ck, ok := storage.IsConflict(staleErr); !ok || ck != storage.ConflictTokenMismatch {
		t.Fatalf("expected ConflictTokenMismatch on stale ETag, got %v (%v)", staleErr, ck)
	}

	// Match on missing key -> NotFound
	_, missingMatchErr := prov.Put(ctx, "cas/missing.json", bytes.NewReader(v1), storage.PutOptions{
		ContentLength: &sz1,
		Precondition:  storage.PreconditionMatch(*res2.ETag),
	})
	if !storage.IsNotFound(missingMatchErr) {
		t.Fatalf("expected NotFound on Match against missing key, got %v", missingMatchErr)
	}

	// Unreachable endpoint with MustNotExist -> ProviderUnavailable (never Conflict!)
	deadProv := mustTestProvider(t, "http://127.0.0.1:9", bucket, nil)
	_, deadErr := deadProv.Put(ctx, "cas/head.json", bytes.NewReader(v1), storage.PutOptions{
		ContentLength: &sz1,
		Precondition:  storage.PreconditionMustNotExist(),
	})
	if se, ok := storage.AsStorageError(deadErr); !ok || se.Kind() != storage.KindProviderUnavailable {
		t.Fatalf("expected ProviderUnavailable on dead endpoint, got %v", deadErr)
	}
}

func TestIntegrationS3PaginationRootedContainmentDelimiterAndRanges(t *testing.T) {
	ctx := context.Background()
	bucket, _ := createTestBucket(t, false)
	unrooted := newLocalstackProvider(t, bucket, nil)

	// Seed sibling prefixes "team/..." and "team2/..."
	for _, k := range []string{"team/root.txt", "team/docs/a.md", "team/images/b.png", "team2/leak.txt"} {
		data := []byte(k)
		sz := uint64(len(data))
		if _, err := unrooted.Put(ctx, k, bytes.NewReader(data), storage.PutOptions{ContentLength: &sz}); err != nil {
			t.Fatal(err)
		}
	}

	team := "team"
	rooted := newLocalstackProvider(t, bucket, &team)

	// Rooted flat list contains strictly "team/" and paginates with max_keys=2
	two := uint32(2)
	page1, err := rooted.List(ctx, storage.ListOptions{MaxKeys: &two})
	if err != nil {
		t.Fatal(err)
	}
	if !page1.IsTruncated || page1.ContinuationToken == nil || len(page1.Objects) != 2 {
		t.Fatalf("unexpected page1: %+v", page1)
	}
	page2, err := rooted.List(ctx, storage.ListOptions{MaxKeys: &two, ContinuationToken: page1.ContinuationToken})
	if err != nil {
		t.Fatal(err)
	}
	var allPaths []string
	for _, o := range append(page1.Objects, page2.Objects...) {
		allPaths = append(allPaths, o.Path)
	}
	if !slices.Equal(allPaths, []string{"docs/a.md", "images/b.png", "root.txt"}) {
		t.Fatalf("rooted paginated paths=%v", allPaths)
	}

	// Zero max_keys uses S3 default; overflow rejected pre-IO
	var zeroU32 uint32
	zeroRes, err := rooted.List(ctx, storage.ListOptions{MaxKeys: &zeroU32})
	if err != nil || len(zeroRes.Objects) != 3 {
		t.Fatalf("zero max_keys list failed: %+v %v", zeroRes, err)
	}
	maxU32 := uint32(math.MaxUint32)
	if _, err := rooted.List(ctx, storage.ListOptions{MaxKeys: &maxU32}); err == nil {
		t.Fatal("expected u32::MAX max_keys rejected")
	}

	// Rooted ListDelimited returns ["root.txt"] + ["docs/", "images/"]
	dlRes, err := rooted.ListDelimited(ctx, storage.DelimiterListRequest{Delimiter: "/"})
	if err != nil {
		t.Fatal(err)
	}
	if len(dlRes.Objects) != 1 || dlRes.Objects[0].Path != "root.txt" || !slices.Equal(dlRes.CommonPrefixes, []string{"docs/", "images/"}) {
		t.Fatalf("unexpected ListDelimited: %+v", dlRes)
	}

	// Range boundaries: first byte, last byte, whole object, length=0, out-of-range offset
	six := []byte("012345")
	sz6 := uint64(6)
	if _, err := rooted.Put(ctx, "range.bin", bytes.NewReader(six), storage.PutOptions{ContentLength: &sz6}); err != nil {
		t.Fatal(err)
	}
	rFirst, err := rooted.GetRange(ctx, storage.GetRangeRequest{Key: "range.bin", Offset: 0, Length: 1})
	if err != nil {
		t.Fatal(err)
	}
	bFirst, _ := io.ReadAll(rFirst)
	_ = rFirst.Close()
	if string(bFirst) != "0" {
		t.Fatalf("first byte=%q", bFirst)
	}
	rLast, err := rooted.GetRange(ctx, storage.GetRangeRequest{Key: "range.bin", Offset: 5, Length: 1})
	if err != nil {
		t.Fatal(err)
	}
	bLast, _ := io.ReadAll(rLast)
	_ = rLast.Close()
	if string(bLast) != "5" {
		t.Fatalf("last byte=%q", bLast)
	}
	if _, err := rooted.GetRange(ctx, storage.GetRangeRequest{Key: "range.bin", Offset: 0, Length: 0}); err == nil {
		t.Fatal("expected length=0 rejected")
	}
	if _, err := rooted.GetRange(ctx, storage.GetRangeRequest{Key: "range.bin", Offset: 9, Length: 1}); err == nil {
		t.Fatal("expected out-of-range offset rejected")
	}
}

func TestIntegrationS3CrossBucketCopyProbeMissingBucketAndExtensions(t *testing.T) {
	ctx := context.Background()
	bucketA, _ := createTestBucket(t, false)
	bucketB, _ := createTestBucket(t, false)

	provA := newLocalstackProvider(t, bucketA, nil)
	provB := newLocalstackProvider(t, bucketB, nil)

	// Cross-bucket Copy uses CopyStrategyRelay
	data := []byte("cross-bucket-payload")
	sz := uint64(len(data))
	if _, err := provA.Put(ctx, "relay/source.bin", bytes.NewReader(data), storage.PutOptions{ContentLength: &sz}); err != nil {
		t.Fatal(err)
	}
	cpRes, err := provA.Copy(ctx, storage.CopyRequest{
		Source:      "relay/source.bin",
		Destination: fmt.Sprintf("s3://%s/relay/dest.bin", bucketB),
	})
	if err != nil {
		t.Fatalf("cross-bucket Copy failed: %v", err)
	}
	if cpRes.Strategy != storage.CopyStrategyRelay || cpRes.BytesCopied == nil || *cpRes.BytesCopied != sz {
		t.Fatalf("unexpected cross-bucket CopyResult: %+v", cpRes)
	}
	rcB, err := provB.Get(ctx, "relay/dest.bin")
	if err != nil {
		t.Fatal(err)
	}
	gotB, _ := io.ReadAll(rcB)
	_ = rcB.Close()
	if !bytes.Equal(gotB, data) {
		t.Fatalf("cross-bucket payload mismatch: %q", gotB)
	}

	// Missing bucket -> Head fails as service error (not ProviderUnavailable), Get/Probe report ContainerNotFound
	missingBucketProv := newLocalstackProvider(t, "nonexistent-bucket-"+fmt.Sprint(time.Now().UnixNano()), nil)
	_, mbHeadErr := missingBucketProv.Head(ctx, "any.txt")
	if se, ok := storage.AsStorageError(mbHeadErr); !ok || se.Kind() == storage.KindProviderUnavailable {
		t.Fatalf("expected service error (not ProviderUnavailable) on missing bucket Head, got %v", mbHeadErr)
	}
	_, mbGetErr := missingBucketProv.Get(ctx, "any.txt")
	if se, ok := storage.AsStorageError(mbGetErr); !ok || se.Kind() != storage.KindContainerNotFound {
		t.Fatalf("expected ContainerNotFound on missing bucket Get, got %v", mbGetErr)
	}
	_, mbProbeErr := missingBucketProv.Probe(ctx)
	if se, ok := storage.AsStorageError(mbProbeErr); !ok || se.Kind() != storage.KindContainerNotFound {
		t.Fatalf("expected ContainerNotFound on missing bucket Probe, got %v", mbProbeErr)
	}

	// Probe checks configured bucket via s3:HeadBucket
	probeRes, err := provA.Probe(ctx)
	if err != nil {
		t.Fatalf("Probe failed: %v", err)
	}
	if probeRes.ProbeMethod != "s3:HeadBucket" || probeRes.Scope != storage.ProbeScopeConfiguredContainer || probeRes.CredentialSource.Mode != storage.CredModeInlineStatic {
		t.Fatalf("unexpected ProbeResult: %+v", probeRes)
	}

	// Rooted AdmittedPutProvider + GuardedReadSelection + ReadResponseProvider end-to-end
	extRoot := "ext-root"
	extProv := newLocalstackProvider(t, bucketA, &extRoot)
	extBody := []byte("coherent-extension-payload")
	extSz := uint64(len(extBody))
	extCT := "application/json"
	prep, extErr := extProv.AdmitPut("sub/item.json", storage.PutOptions{
		ContentLength: &extSz,
		ContentType:   &extCT,
		Metadata:      map[string]string{"stage": "live"},
		Precondition:  storage.PreconditionMustNotExist(),
	}, storage.WriteModeSinglePart)
	if extErr != nil {
		t.Fatal(extErr)
	}
	putOut, pf := prep.Execute(bytes.NewReader(extBody), activeControl(10*time.Second))
	if pf != nil {
		t.Fatalf("PreparedPut Execute failed: %v", pf)
	}

	// Duplicate MustNotExist PreparedPut -> CommitNotCommitted + ConflictAlreadyExists
	prepDup, _ := extProv.AdmitPut("sub/item.json", storage.PutOptions{
		ContentLength: &extSz,
		Precondition:  storage.PreconditionMustNotExist(),
	}, storage.WriteModeSinglePart)
	_, pfDup := prepDup.Execute(bytes.NewReader(extBody), activeControl(10*time.Second))
	if pfDup == nil || pfDup.Commit() != storage.CommitNotCommitted {
		t.Fatalf("expected duplicate PreparedPut NotCommitted, got %#v", pfDup)
	}

	sel, err := extProv.BindGuardedRead("sub/item.json", storage.ValidatorMatchSelector(*putOut.ETag))
	if err != nil {
		t.Fatal(err)
	}
	rrOut, rrErr := extProv.ReadResponse(storage.ReadGuarded(sel), activeControl(10*time.Second))
	if rrErr != nil {
		t.Fatalf("ReadResponse(Guarded) failed: %v", rrErr)
	}
	rrBytes, err := io.ReadAll(rrOut.Reader())
	_ = rrOut.Reader().Close()
	if err != nil || !bytes.Equal(rrBytes, extBody) {
		t.Fatalf("ReadResponse body mismatch: %q err=%v", rrBytes, err)
	}
	if rrOut.Enforcement() != storage.ReadEnforcementValidatorMatch || rrOut.Receipt().Path != "sub/item.json" {
		t.Fatalf("unexpected ReadResponse receipt/enforcement: %+v %q", rrOut.Receipt(), rrOut.Enforcement())
	}
	if md, ok := rrOut.Metadata().UserMetadata().Value(); !ok || md["stage"] != "live" {
		t.Fatalf("unexpected ReadResponse metadata: %v %v", md, ok)
	}
}
