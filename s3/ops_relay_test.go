// SPDX-License-Identifier: MIT OR Apache-2.0

package s3_test

import (
	"bufio"
	"bytes"
	"context"
	"io"
	"net"
	"net/http"
	"net/http/httptest"
	"sync/atomic"
	"testing"
	"time"

	"github.com/3leaps/storageprims/local"
	"github.com/3leaps/storageprims/ops"
	"github.com/3leaps/storageprims/storage"
)

func TestRelayCopySingleSDKPutAttemptMissingMetaAndTruncatedTailWithholding(t *testing.T) {
	// Subcase 1: Single PUT attempt on 500 for both 0-byte and streamed 9-byte payloads.
	var srcPayload atomic.Value
	var srcMissingMeta atomic.Value
	srcPayload.Store([]byte{})
	srcMissingMeta.Store("")

	srcSrv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		body := srcPayload.Load().([]byte)
		w.Header().Set("ETag", `"src-etag"`)
		w.Header().Set("Content-Type", "application/octet-stream")
		if mm := srcMissingMeta.Load().(string); mm != "" {
			w.Header().Set("x-amz-missing-meta", mm)
		}
		w.Header().Set("Content-Length", itoa(len(body)))
		w.WriteHeader(http.StatusOK)
		_, _ = w.Write(body)
	}))
	defer srcSrv.Close()

	var dstHits atomic.Int32
	dstSrv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		dstHits.Add(1)
		_, _ = io.ReadAll(r.Body)
		w.Header().Set("Content-Type", "application/xml")
		w.WriteHeader(http.StatusInternalServerError)
		_, _ = w.Write([]byte(`<?xml version="1.0" encoding="UTF-8"?><Error><Code>InternalError</Code></Error>`))
	}))
	defer dstSrv.Close()

	srcProv := mustTestProvider(t, srcSrv.URL, "src-bucket", nil)
	dstProv := mustTestProvider(t, dstSrv.URL, "dst-bucket", nil)

	budget, err := ops.NewTransferBudget(1024, 4, 5*time.Second)
	if err != nil {
		t.Fatal(err)
	}

	// 0-byte relay against 500 -> exact 1 PUT attempt, FailureDestination, CommitUnknown
	dstHits.Store(0)
	_, fail0 := ops.RelayCopy(
		srcProv,
		dstProv,
		ops.NewRelayRequest(storage.ReadCurrent("empty.bin"), "out.bin", storage.PreconditionNone(), ops.MetadataPolicyNone, budget),
		storage.NewCancellation(),
	)
	if fail0 == nil || fail0.Kind() != ops.FailureDestination || fail0.Commit() != storage.CommitUnknown || dstHits.Load() != 1 {
		t.Fatalf("0-byte 500 relay: fail=%#v hits=%d", fail0, dstHits.Load())
	}

	// 9-byte relay against 500 -> exact 1 PUT attempt, FailureDestination, CommitUnknown, (9,9)
	srcPayload.Store([]byte("ninebytes"))
	dstHits.Store(0)
	_, fail9 := ops.RelayCopy(
		srcProv,
		dstProv,
		ops.NewRelayRequest(storage.ReadCurrent("nine.bin"), "out.bin", storage.PreconditionNone(), ops.MetadataPolicyNone, budget),
		storage.NewCancellation(),
	)
	if fail9 == nil || fail9.Kind() != ops.FailureDestination || fail9.Commit() != storage.CommitUnknown || dstHits.Load() != 1 {
		t.Fatalf("9-byte 500 relay: fail=%#v hits=%d", fail9, dstHits.Load())
	}
	if fail9.SourceBytesConsumed() != 9 || fail9.DestinationBytesHandedOff() != 9 {
		t.Fatalf("expected (9,9), got (%d,%d)", fail9.SourceBytesConsumed(), fail9.DestinationBytesHandedOff())
	}

	// Subcase 1b: x-amz-missing-meta != 0 refuses before destination dispatch (0 dst hits!)
	srcMissingMeta.Store("2")
	dstHits.Store(0)
	_, failMM := ops.RelayCopy(
		srcProv,
		dstProv,
		ops.NewRelayRequest(storage.ReadCurrent("nine.bin"), "out.bin", storage.PreconditionNone(), ops.MetadataPolicyContentTypeAndUserMetadata, budget),
		storage.NewCancellation(),
	)
	if failMM == nil || failMM.Kind() != ops.FailureAdmission || failMM.Commit() != storage.CommitNotStarted || dstHits.Load() != 0 {
		t.Fatalf("missing-meta relay: fail=%#v dstHits=%d", failMM, dstHits.Load())
	}
	if failMM.Cause() == nil || failMM.Cause().Kind() != storage.ExtErrUnsupportedMetadata {
		t.Fatalf("expected ExtErrUnsupportedMetadata, got %v", failMM.Cause())
	}

	// Subcase 2: Truncated S3 GET stream (declares Content-Length: 8, sends "12345" then drops socket, buffer=3)
	// withholds unvalidated tail from destination TCP wire!
	lnSrc, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	defer func() { _ = lnSrc.Close() }()
	go func() {
		conn, err := lnSrc.Accept()
		if err != nil {
			return
		}
		defer func() { _ = conn.Close() }()
		br := bufio.NewReader(conn)
		for {
			line, err := br.ReadString('\n')
			if err != nil || line == "\r\n" {
				break
			}
		}
		_, _ = conn.Write([]byte("HTTP/1.1 200 OK\r\nETag: \"trunc-etag\"\r\nContent-Length: 8\r\nConnection: close\r\n\r\n12345"))
	}()

	lnDst, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	defer func() { _ = lnDst.Close() }()
	_ = lnDst.(*net.TCPListener).SetDeadline(time.Now().Add(400 * time.Millisecond))
	wireCh := make(chan []byte, 1)
	go func() {
		conn, err := lnDst.Accept()
		if err != nil {
			wireCh <- nil
			return
		}
		defer func() { _ = conn.Close() }()
		_ = conn.SetReadDeadline(time.Now().Add(250 * time.Millisecond))
		var received []byte
		buf := make([]byte, 2048)
		for {
			n, err := conn.Read(buf)
			if n > 0 {
				received = append(received, buf[:n]...)
			}
			if err != nil {
				break
			}
		}
		wireCh <- received
	}()

	truncSrc := mustTestProvider(t, "http://"+lnSrc.Addr().String(), "trunc-src", nil)
	truncDst := mustTestProvider(t, "http://"+lnDst.Addr().String(), "trunc-dst", nil)
	buf3Budget, _ := ops.NewTransferBudget(1024, 3, 5*time.Second)

	_, failTrunc := ops.RelayCopy(
		truncSrc,
		truncDst,
		ops.NewRelayRequest(storage.ReadCurrent("trunc.bin"), "out.bin", storage.PreconditionNone(), ops.MetadataPolicyNone, buf3Budget),
		storage.NewCancellation(),
	)
	if failTrunc == nil || failTrunc.Kind() != ops.FailureSourceBody || failTrunc.DestinationBytesHandedOff() >= 8 {
		t.Fatalf("truncated GET relay: got %#v", failTrunc)
	}
	wire := <-wireCh
	if sep := bytes.Index(wire, []byte("\r\n\r\n")); sep >= 0 {
		wireBody := wire[sep+4:]
		if len(wireBody) >= 8 {
			t.Fatalf("destination wire received >= 8 declared bytes on truncated source: %q", wireBody)
		}
	}
}

func TestRelayCopyBridgesLocalAndScriptedS3Bidirectional(t *testing.T) {
	ctx := context.Background()
	localDir := t.TempDir()
	locProv, err := local.New(localDir)
	if err != nil {
		t.Fatal(err)
	}
	defer func() { _ = locProv.Close() }()

	// Seed 19-byte local file
	localData := []byte("local-to-s3-payload")
	sz19 := uint64(len(localData))
	if _, err := locProv.Put(ctx, "outbound/report.txt", bytes.NewReader(localData), storage.PutOptions{ContentLength: &sz19}); err != nil {
		t.Fatal(err)
	}

	var gotMethod, gotPath, gotIfNoneMatch string
	var gotBody []byte
	s3Srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.Method == http.MethodPut {
			gotMethod = r.Method
			gotPath = r.URL.Path
			gotIfNoneMatch = r.Header.Get("If-None-Match")
			gotBody, _ = io.ReadAll(r.Body)
			w.Header().Set("ETag", `"uploaded-etag"`)
			w.WriteHeader(http.StatusOK)
			return
		}
		payload := []byte("s3-to-local-payload")
		w.Header().Set("ETag", `"s3-src-etag"`)
		w.Header().Set("Content-Length", itoa(len(payload)))
		w.WriteHeader(http.StatusOK)
		_, _ = w.Write(payload)
	}))
	defer s3Srv.Close()

	prefixA := "prefix-a"
	s3Prov := mustTestProvider(t, s3Srv.URL, "archive-bucket", &prefixA)
	budget8, _ := ops.NewTransferBudget(1024, 8, 5*time.Second)

	// 1. Local -> S3
	recL2S, failL2S := ops.RelayCopy(
		locProv,
		s3Prov,
		ops.NewRelayRequest(storage.ReadCurrent("outbound/report.txt"), "ingested/report.txt", storage.PreconditionMustNotExist(), ops.MetadataPolicyNone, budget8),
		storage.NewCancellation(),
	)
	if failL2S != nil {
		t.Fatalf("Local->S3 relay failed: %v", failL2S)
	}
	if recL2S.Enforcement() != storage.ReadEnforcementUnguarded || recL2S.SourceBytesConsumed() != 19 || recL2S.DestinationBytesHandedOff() != 19 {
		t.Fatalf("unexpected Local->S3 receipt: %+v", recL2S)
	}
	if recL2S.Destination().ETag == nil || *recL2S.Destination().ETag != `"uploaded-etag"` {
		t.Fatalf("unexpected destination ETag: %+v", recL2S.Destination())
	}
	if gotMethod != http.MethodPut || gotPath != "/archive-bucket/prefix-a/ingested/report.txt" || gotIfNoneMatch != "*" || !bytes.Equal(gotBody, localData) {
		t.Fatalf("unexpected wire PUT: %s %s inm=%q body=%q", gotMethod, gotPath, gotIfNoneMatch, gotBody)
	}

	// 2. S3 -> Local metadata preflight fails without dialing dead S3 endpoint
	deadS3 := mustTestProvider(t, "http://127.0.0.1:9", "dead-bucket", nil)
	_, failMeta := ops.RelayCopy(
		deadS3,
		locProv,
		ops.NewRelayRequest(storage.ReadCurrent("k"), "inbound/never.txt", storage.PreconditionNone(), ops.MetadataPolicyContentTypeOnly, budget8),
		storage.NewCancellation(),
	)
	if failMeta == nil || failMeta.Kind() != ops.FailureAdmission || failMeta.Commit() != storage.CommitNotStarted || failMeta.Cause().Kind() != storage.ExtErrUnsupportedMetadata {
		t.Fatalf("expected S3->Local metadata preflight refusal, got %#v", failMeta)
	}

	// 3. S3 -> Local atomic relay
	budget5, _ := ops.NewTransferBudget(1024, 5, 5*time.Second)
	recS2L, failS2L := ops.RelayCopy(
		s3Prov,
		locProv,
		ops.NewRelayRequest(storage.ReadCurrent("remote/report.txt"), "inbound/report.txt", storage.PreconditionMustNotExist(), ops.MetadataPolicyNone, budget5),
		storage.NewCancellation(),
	)
	if failS2L != nil {
		t.Fatalf("S3->Local relay failed: %v", failS2L)
	}
	if recS2L.Source().Validator == nil || *recS2L.Source().Validator != `"s3-src-etag"` || recS2L.DestinationBytesHandedOff() != 19 {
		t.Fatalf("unexpected S3->Local receipt: %+v", recS2L)
	}
	rc, err := locProv.Get(ctx, "inbound/report.txt")
	if err != nil {
		t.Fatal(err)
	}
	gotLocal, err := io.ReadAll(rc)
	_ = rc.Close()
	if err != nil || string(gotLocal) != "s3-to-local-payload" {
		t.Fatalf("unexpected local file content: %q err=%v", gotLocal, err)
	}
}

func TestPreviewBytesRefusesWireLevelReplacementAfterObservation(t *testing.T) {
	var step atomic.Int32
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		cur := step.Add(1)
		switch cur {
		case 1: // ObserveSource HEAD
			w.Header().Set("ETag", `"etag-v1"`)
			w.Header().Set("Content-Length", "10")
			w.WriteHeader(http.StatusOK)
		case 2: // GuardedHead If-Match: "etag-v1"
			if r.Header.Get("If-Match") != `"etag-v1"` {
				t.Errorf("GuardedHead missing If-Match: %q", r.Header.Get("If-Match"))
			}
			w.Header().Set("ETag", `"etag-v1"`)
			w.Header().Set("Content-Length", "10")
			w.WriteHeader(http.StatusOK)
		default: // GuardedGetRange If-Match: "etag-v1" -> replaced concurrently -> 412!
			if r.Header.Get("If-Match") != `"etag-v1"` || r.Header.Get("Range") != "bytes=0-2" {
				t.Errorf("unexpected GuardedGetRange headers: If-Match=%q Range=%q", r.Header.Get("If-Match"), r.Header.Get("Range"))
			}
			w.Header().Set("Content-Type", "application/xml")
			w.WriteHeader(http.StatusPreconditionFailed)
			_, _ = w.Write([]byte(`<?xml version="1.0" encoding="UTF-8"?><Error><Code>PreconditionFailed</Code></Error>`))
		}
	}))
	defer srv.Close()

	prov := mustTestProvider(t, srv.URL, "preview-bucket", nil)
	_, err := ops.PreviewBytes(context.Background(), prov, "mutable.txt", 3, ops.DefaultInspectionBudget())
	if ck, ok := storage.IsConflict(err); !ok || ck != storage.ConflictTokenMismatch {
		t.Fatalf("expected ConflictTokenMismatch on wire replacement, got %v", err)
	}
}

func itoa(n int) string {
	var b [20]byte
	pos := len(b)
	if n == 0 {
		return "0"
	}
	for n > 0 {
		pos--
		b[pos] = byte('0' + (n % 10))
		n /= 10
	}
	return string(b[pos:])
}
