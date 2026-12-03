// SPDX-License-Identifier: MIT OR Apache-2.0

package s3_test

import (
	"bufio"
	"bytes"
	"context"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/http/httptest"
	"sync/atomic"
	"testing"
	"time"

	"github.com/3leaps/storageprims/storage"
)

func activeControl(timeout time.Duration) storage.OperationControl {
	return storage.NewOperationControl(time.Now().Add(timeout), storage.NewCancellation())
}

type stalledAfterPrefixReader struct {
	prefix    []byte
	emitted   bool
	done      chan struct{}
	closeOnce atomic.Bool
}

func (r *stalledAfterPrefixReader) Read(p []byte) (int, error) {
	if !r.emitted {
		r.emitted = true
		n := copy(p, r.prefix)
		return n, nil
	}
	<-r.done
	return 0, fmt.Errorf("stream stalled after prefix")
}

func (r *stalledAfterPrefixReader) Close() error {
	if r.closeOnce.CompareAndSwap(false, true) {
		close(r.done)
	}
	return nil
}

func TestPreparedPutSingleAttemptCommitKnowledgeAndPreconditionMapping(t *testing.T) {
	// 1. HTTP 500 InternalError: ordinary Put retries >= 2 times, while PreparedPut
	// makes strictly 1 attempt (for both 0-byte and 4-byte payloads) -> CommitUnknown!
	var hits500 atomic.Int32
	srv500 := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		hits500.Add(1)
		w.Header().Set("Content-Type", "application/xml")
		w.WriteHeader(http.StatusInternalServerError)
		_, _ = w.Write([]byte(`<?xml version="1.0" encoding="UTF-8"?><Error><Code>InternalError</Code><Message>boom</Message></Error>`))
	}))
	defer srv500.Close()

	root := "secret-root-prefix"
	prov500 := mustTestProvider(t, srv500.URL, "bucket-500", &root)

	var zero uint64
	_, _ = prov500.Put(context.Background(), "retry-check.bin", bytes.NewReader(nil), storage.PutOptions{ContentLength: &zero})
	if hits500.Load() < 2 {
		t.Fatalf("expected regular client to retry 500 (>=2 attempts), got %d", hits500.Load())
	}

	// PreparedPut 0-byte -> exact 1 attempt, CommitUnknown
	hits500.Store(0)
	prep0, extErr := prov500.AdmitPut("zero.bin", storage.PutOptions{ContentLength: &zero}, storage.WriteModeSinglePart)
	if extErr != nil {
		t.Fatal(extErr)
	}
	_, pf0 := prep0.Execute(bytes.NewReader(nil), activeControl(5*time.Second))
	if pf0 == nil || pf0.Commit() != storage.CommitUnknown || hits500.Load() != 1 {
		t.Fatalf("0-byte 500: pf=%#v hits=%d", pf0, hits500.Load())
	}
	assertNoSDKTypesOrSecretsInError(t, pf0, "secret-root-prefix")

	// PreparedPut 4-byte -> exact 1 attempt, CommitUnknown
	hits500.Store(0)
	four := uint64(4)
	prep4, extErr := prov500.AdmitPut("four.bin", storage.PutOptions{ContentLength: &four, Precondition: storage.PreconditionMustNotExist()}, storage.WriteModeSinglePart)
	if extErr != nil {
		t.Fatal(extErr)
	}
	_, pf4 := prep4.Execute(bytes.NewReader([]byte("data")), activeControl(5*time.Second))
	if pf4 == nil || pf4.Commit() != storage.CommitUnknown || hits500.Load() != 1 {
		t.Fatalf("4-byte 500: pf=%#v hits=%d", pf4, hits500.Load())
	}

	// 2. TCP socket dropped after reading request (lost ACK after server commit) -> 1 attempt, CommitUnknown!
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	defer func() { _ = ln.Close() }()
	var dropHits atomic.Int32
	go func() {
		for {
			conn, err := ln.Accept()
			if err != nil {
				return
			}
			dropHits.Add(1)
			go func(c net.Conn) {
				defer func() { _ = c.Close() }()
				_ = c.SetReadDeadline(time.Now().Add(time.Second))
				br := bufio.NewReader(c)
				for {
					line, err := br.ReadString('\n')
					if err != nil || line == "\r\n" {
						break
					}
				}
				var body [4]byte
				_, _ = io.ReadFull(br, body[:])
				// Close TCP socket without writing any HTTP response (lost ACK)!
			}(conn)
		}
	}()

	provDrop := mustTestProvider(t, "http://"+ln.Addr().String(), "bucket-drop", &root)
	prepDrop, extErr := provDrop.AdmitPut("lost-ack.bin", storage.PutOptions{
		ContentLength: &four,
		Precondition:  storage.PreconditionMustNotExist(),
	}, storage.WriteModeSinglePart)
	if extErr != nil {
		t.Fatal(extErr)
	}
	_, pfDrop := prepDrop.Execute(bytes.NewReader([]byte("abcd")), activeControl(5*time.Second))
	if pfDrop == nil || pfDrop.Commit() != storage.CommitUnknown || dropHits.Load() != 1 {
		t.Fatalf("lost ACK: pf=%#v hits=%d", pfDrop, dropHits.Load())
	}
	assertNoSDKTypesOrSecretsInError(t, pfDrop, "secret-root-prefix")

	// 3. HTTP 412 PreconditionFailed & 409 ConditionalRequestConflict & 408 RequestTimeout
	var nextStatus atomic.Int32
	var nextCode atomic.Value
	nextStatus.Store(http.StatusPreconditionFailed)
	nextCode.Store("PreconditionFailed")

	var conflictHits atomic.Int32
	srvConflict := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		conflictHits.Add(1)
		st := int(nextStatus.Load())
		code := nextCode.Load().(string)
		w.Header().Set("Content-Type", "application/xml")
		w.WriteHeader(st)
		if code != "" {
			_, _ = fmt.Fprintf(w, `<?xml version="1.0" encoding="UTF-8"?><Error><Code>%s</Code></Error>`, code)
		}
	}))
	defer srvConflict.Close()

	provConf := mustTestProvider(t, srvConflict.URL, "bucket-conf", &root)

	// 412 + MustNotExist -> CommitNotCommitted + ConflictAlreadyExists, 1 attempt, root_prefix redacted
	conflictHits.Store(0)
	pMNE, _ := provConf.AdmitPut("item.txt", storage.PutOptions{ContentLength: &four, Precondition: storage.PreconditionMustNotExist()}, storage.WriteModeSinglePart)
	_, pfMNE := pMNE.Execute(bytes.NewReader([]byte("abcd")), activeControl(5*time.Second))
	if pfMNE == nil || pfMNE.Commit() != storage.CommitNotCommitted || conflictHits.Load() != 1 {
		t.Fatalf("412 MustNotExist: pf=%#v hits=%d", pfMNE, conflictHits.Load())
	}
	if ck, ok := storage.IsConflict(pfMNE); !ok || ck != storage.ConflictAlreadyExists {
		t.Fatalf("expected ConflictAlreadyExists, got %v (%v)", ck, ok)
	}
	assertNoSDKTypesOrSecretsInError(t, pfMNE, "secret-root-prefix")

	// 412 + Match -> CommitNotCommitted + ConflictTokenMismatch
	pMatch, _ := provConf.AdmitPut("item.txt", storage.PutOptions{ContentLength: &four, Precondition: storage.PreconditionMatch(`"etag-old"`)}, storage.WriteModeSinglePart)
	_, pfMatch := pMatch.Execute(bytes.NewReader([]byte("abcd")), activeControl(5*time.Second))
	if ck, ok := storage.IsConflict(pfMatch); !ok || ck != storage.ConflictTokenMismatch || pfMatch.Commit() != storage.CommitNotCommitted {
		t.Fatalf("412 Match: got %#v ck=%v", pfMatch, ck)
	}

	// 409 ConditionalRequestConflict -> stays ConflictOther even when MustNotExist!
	nextStatus.Store(http.StatusConflict)
	nextCode.Store("ConditionalRequestConflict")
	p409, _ := provConf.AdmitPut("item.txt", storage.PutOptions{ContentLength: &four, Precondition: storage.PreconditionMustNotExist()}, storage.WriteModeSinglePart)
	_, pf409 := p409.Execute(bytes.NewReader([]byte("abcd")), activeControl(5*time.Second))
	if ck, ok := storage.IsConflict(pf409); !ok || ck != storage.ConflictOther || pf409.Commit() != storage.CommitNotCommitted {
		t.Fatalf("409 ConditionalRequestConflict: got %#v ck=%v", pf409, ck)
	}

	// 408 RequestTimeout -> CommitUnknown!
	nextStatus.Store(http.StatusRequestTimeout)
	nextCode.Store("RequestTimeout")
	p408, _ := provConf.AdmitPut("item.txt", storage.PutOptions{ContentLength: &four}, storage.WriteModeSinglePart)
	_, pf408 := p408.Execute(bytes.NewReader([]byte("abcd")), activeControl(5*time.Second))
	if pf408 == nil || pf408.Commit() != storage.CommitUnknown {
		t.Fatalf("expected 408 CommitUnknown, got %#v", pf408)
	}
}

func TestPreparedPutBodyWithholdingZeroLengthPreflightAndEarlyAck(t *testing.T) {
	deadProv := mustTestProvider(t, "http://127.0.0.1:9", "dead-bucket", nil)
	four := uint64(4)
	var zero uint64

	// 1. Pre-cancelled control -> CommitNotStarted + Cancelled without polling panicOnRead.
	cancel := storage.NewCancellation()
	cancel.Cancel()
	stoppedCtrl := storage.NewOperationControl(time.Now().Add(5*time.Second), cancel)
	pStop, _ := deadProv.AdmitPut("stopped.bin", storage.PutOptions{ContentLength: &four}, storage.WriteModeSinglePart)
	_, pfStop := pStop.Execute(panicOnRead{}, stoppedCtrl)
	if pfStop == nil || pfStop.Commit() != storage.CommitNotStarted || pfStop.Err().Kind() != storage.ExtErrCancelled {
		t.Fatalf("stopped control: got %#v", pfStop)
	}

	// 2. Zero-length overlong stream ("x") fails pre-dispatch -> CommitNotStarted + ExtErrInvalidRequest, 0 network calls.
	pZero, _ := deadProv.AdmitPut("zero.bin", storage.PutOptions{ContentLength: &zero}, storage.WriteModeSinglePart)
	_, pfZero := pZero.Execute(bytes.NewReader([]byte("x")), activeControl(5*time.Second))
	if pfZero == nil || pfZero.Commit() != storage.CommitNotStarted || pfZero.Err().Kind() != storage.ExtErrInvalidRequest {
		t.Fatalf("zero overlong: got %#v", pfZero)
	}

	// 3. Non-empty overlong stream (content_length=9000, 9001-byte stream) flushes first 8192-byte chunk
	// and withholds final 808-byte chunk when byte 9001 is detected, so < 9000 body bytes hit TCP socket!
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	defer func() { _ = ln.Close() }()
	_ = ln.(*net.TCPListener).SetDeadline(time.Now().Add(500 * time.Millisecond))

	wireCh := make(chan []byte, 1)
	go func() {
		conn, err := ln.Accept()
		if err != nil {
			wireCh <- nil
			return
		}
		defer func() { _ = conn.Close() }()
		_ = conn.SetReadDeadline(time.Now().Add(300 * time.Millisecond))
		var received []byte
		buf := make([]byte, 4096)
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

	liveProv := mustTestProvider(t, "http://"+ln.Addr().String(), "wire-bucket", nil)
	declaredNineK := uint64(9000)
	pOver, _ := liveProv.AdmitPut("overlong.bin", storage.PutOptions{ContentLength: &declaredNineK}, storage.WriteModeSinglePart)
	_, pfOver := pOver.Execute(bytes.NewReader(bytes.Repeat([]byte("X"), 9001)), activeControl(5*time.Second))
	if pfOver == nil || pfOver.Err().Kind() != storage.ExtErrInvalidRequest {
		t.Fatalf("overlong stream: got %#v", pfOver)
	}
	wireBytes := <-wireCh
	if sep := bytes.Index(wireBytes, []byte("\r\n\r\n")); sep >= 0 {
		wireBody := wireBytes[sep+4:]
		if len(wireBody) >= 9000 {
			t.Fatalf("overlong body flushed %d >= 9000 bytes onto wire", len(wireBody))
		}
	}

	// 4. ShortStream over live HTTP aborts client body read -> CommitUnknown + ExtErrInvalidRequest.
	{
		srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			_, _ = io.ReadAll(r.Body)
			w.WriteHeader(http.StatusBadRequest)
		}))
		p := mustTestProvider(t, srv.URL, "b", nil)
		ten := uint64(10)
		prep, _ := p.AdmitPut("short.bin", storage.PutOptions{ContentLength: &ten}, storage.WriteModeSinglePart)
		_, pf := prep.Execute(bytes.NewReader([]byte("123")), activeControl(5*time.Second))
		srv.Close()
		if pf == nil || pf.Commit() != storage.CommitUnknown || pf.Err().Kind() != storage.ExtErrInvalidRequest {
			t.Fatalf("short stream live HTTP: got %#v", pf)
		}
	}

	// 5. Rogue server returning early 200 OK before reading full admitted content_length -> CommitCommitted failure!
	lnEarly, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	defer func() { _ = lnEarly.Close() }()
	unblockStall := make(chan struct{})

	stalled := &stalledAfterPrefixReader{prefix: bytes.Repeat([]byte("A"), 4096), done: unblockStall}
	go func() {
		defer func() {
			time.Sleep(15 * time.Millisecond)
			_ = stalled.Close()
		}()
		conn, err := lnEarly.Accept()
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
		_, _ = conn.Write([]byte("HTTP/1.1 200 OK\r\nETag: \"early\"\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"))
	}()

	provEarly := mustTestProvider(t, "http://"+lnEarly.Addr().String(), "early-bucket", nil)
	eightKiB := uint64(8192)
	prepEarly, _ := provEarly.AdmitPut("early.bin", storage.PutOptions{ContentLength: &eightKiB}, storage.WriteModeSinglePart)
	_, pfEarly := prepEarly.Execute(stalled, activeControl(5*time.Second))
	_ = stalled.Close()
	if pfEarly == nil || pfEarly.Commit() != storage.CommitCommitted || pfEarly.Err().Kind() != storage.ExtErrProvider {
		t.Fatalf("expected early 200 OK -> CommitCommitted + ExtErrProvider, got %#v", pfEarly)
	}
}

func TestReadResponseGuardedReadsAndDelimiterListingValidation(t *testing.T) {
	ctx := context.Background()
	root := "secret-tenant-root"

	// 1. ReadResponse single-GET receipt + metadata + x-amz-missing-meta != 0 -> Unavailable + 405 delete marker
	var mode atomic.Int32
	srvRead := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch mode.Load() {
		case 0: // Current read with metadata
			if r.Method != http.MethodGet || r.URL.Path != "/read-bucket/secret-tenant-root/doc.txt" {
				t.Errorf("unexpected request: %s %s", r.Method, r.URL.Path)
			}
			w.Header().Set("Content-Type", "application/json")
			w.Header().Set("ETag", `"etag-cur"`)
			w.Header().Set("x-amz-version-id", "ver-cur")
			w.Header().Set("x-amz-meta-owner", "alpha")
			w.Header().Set("Content-Length", "5")
			w.WriteHeader(http.StatusOK)
			_, _ = w.Write([]byte("hello"))
		case 1: // x-amz-missing-meta: 1 -> user_metadata Unavailable
			w.Header().Set("Content-Type", "text/plain")
			w.Header().Set("ETag", `"etag-mm"`)
			w.Header().Set("x-amz-missing-meta", "1")
			w.Header().Set("Content-Length", "2")
			w.WriteHeader(http.StatusOK)
			_, _ = w.Write([]byte("ok"))
		case 2: // 405 with x-amz-delete-marker: true -> NotFound
			w.Header().Set("x-amz-delete-marker", "true")
			w.WriteHeader(http.StatusMethodNotAllowed)
		case 3: // plain 405 without delete marker -> Other
			w.WriteHeader(http.StatusMethodNotAllowed)
		}
	}))
	defer srvRead.Close()

	provRead := mustTestProvider(t, srvRead.URL, "read-bucket", &root)
	rr := provRead.ReadResponses()

	resp0, extErr := rr.ReadResponse(storage.ReadCurrent("doc.txt"), activeControl(5*time.Second))
	if extErr != nil {
		t.Fatalf("ReadResponse(Current) failed: %v", extErr)
	}
	data0, err := io.ReadAll(resp0.Reader())
	_ = resp0.Reader().Close()
	if err != nil || string(data0) != "hello" {
		t.Fatalf("body=%q err=%v", data0, err)
	}
	if resp0.Receipt().Path != "doc.txt" || *resp0.Receipt().Validator != `"etag-cur"` || *resp0.Receipt().NativeVersion != "ver-cur" {
		t.Fatalf("unexpected receipt: %+v", resp0.Receipt())
	}
	if ct, ok := resp0.Metadata().ContentType().Value(); !ok || ct == nil || *ct != "application/json" {
		t.Fatalf("unexpected content_type: %v %v", ct, ok)
	}
	if md, ok := resp0.Metadata().UserMetadata().Value(); !ok || md["owner"] != "alpha" {
		t.Fatalf("unexpected user_metadata: %v %v", md, ok)
	}

	mode.Store(1)
	resp1, extErr := rr.ReadResponse(storage.ReadCurrent("doc.txt"), activeControl(5*time.Second))
	if extErr != nil {
		t.Fatal(extErr)
	}
	_ = resp1.Reader().Close()
	if resp1.Metadata().UserMetadata().IsAvailable() {
		t.Fatal("expected UserMetadata Unavailable when x-amz-missing-meta=1")
	}
	if !resp1.Metadata().ContentType().IsAvailable() {
		t.Fatal("expected ContentType still Available when x-amz-missing-meta=1")
	}

	mode.Store(2)
	_, extErr2 := rr.ReadResponse(storage.ReadCurrent("doc.txt"), activeControl(5*time.Second))
	if extErr2 == nil || !storage.IsNotFound(extErr2) {
		t.Fatalf("expected 405+delete-marker -> NotFound, got %v", extErr2)
	}
	assertNoSDKTypesOrSecretsInError(t, extErr2, "secret-tenant-root")

	mode.Store(3)
	_, extErr3 := rr.ReadResponse(storage.ReadCurrent("doc.txt"), activeControl(5*time.Second))
	if extErr3 == nil || storage.IsNotFound(extErr3) {
		t.Fatalf("expected plain 405 NOT NotFound, got %v", extErr3)
	}

	// 2. GuardedGetRange: EOF clipping, ignored Range (200 without Content-Range), bodyless 412/403/416,Retry-After 503
	var rangeStep atomic.Int32
	srvRange := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch rangeStep.Load() {
		case 0: // Clipped at EOF: requested 1-10 on 2-byte object -> 206 bytes 1-1/2
			w.Header().Set("ETag", `"etag-r"`)
			w.Header().Set("Content-Range", "bytes 1-1/2")
			w.Header().Set("Content-Length", "1")
			w.WriteHeader(http.StatusPartialContent)
			_, _ = w.Write([]byte("B"))
		case 1: // Ignored Range: 200 OK without Content-Range -> must fail KindIO!
			w.Header().Set("ETag", `"etag-r"`)
			w.Header().Set("Content-Length", "2")
			w.WriteHeader(http.StatusOK)
			_, _ = w.Write([]byte("AB"))
		case 2: // Bodyless 412 -> ConflictTokenMismatch
			w.WriteHeader(http.StatusPreconditionFailed)
		case 3: // Bodyless 403 -> AccessDenied
			w.WriteHeader(http.StatusForbidden)
		case 4: // Bodyless 416 -> InvalidArgument
			w.WriteHeader(http.StatusRequestedRangeNotSatisfiable)
		case 5: // 503 SlowDown + Retry-After: 17 -> Throttled(17s)
			w.Header().Set("Content-Type", "application/xml")
			w.Header().Set("Retry-After", "17")
			w.WriteHeader(http.StatusServiceUnavailable)
			_, _ = w.Write([]byte(`<?xml version="1.0" encoding="UTF-8"?><Error><Code>SlowDown</Code></Error>`))
		}
	}))
	defer srvRange.Close()

	provRange := mustTestProvider(t, srvRange.URL, "range-bucket", &root)
	selR, err := provRange.BindGuardedRead("item.bin", storage.ValidatorMatchSelector(`"etag-r"`))
	if err != nil {
		t.Fatal(err)
	}

	gr0, err := provRange.GuardedGetRange(ctx, storage.GuardedRangeRequest{Selection: selR, Offset: 1, Length: 10})
	if err != nil {
		t.Fatalf("clipped GuardedGetRange failed: %v", err)
	}
	rb0, err := io.ReadAll(gr0.Reader)
	_ = gr0.Reader.Close()
	if err != nil || string(rb0) != "B" {
		t.Fatalf("clipped body=%q err=%v", rb0, err)
	}
	if gr0.Receipt.RequestedWindow.End != 10 || gr0.Receipt.ReturnedWindow.End != 1 || *gr0.Receipt.TotalSize != 2 {
		t.Fatalf("unexpected clipped receipt: %+v", gr0.Receipt)
	}

	rangeStep.Store(1)
	if _, err := provRange.GuardedGetRange(ctx, storage.GuardedRangeRequest{Selection: selR, Offset: 0, Length: 1}); err == nil {
		t.Fatal("expected 200 without Content-Range rejected")
	} else if se, ok := storage.AsStorageError(err); !ok || se.Kind() != storage.KindIO {
		t.Fatalf("expected KindIO, got %v", err)
	}

	rangeStep.Store(2)
	if _, err := provRange.GuardedGetRange(ctx, storage.GuardedRangeRequest{Selection: selR, Offset: 0, Length: 1}); err == nil {
		t.Fatal("expected 412 conflict")
	} else if ck, ok := storage.IsConflict(err); !ok || ck != storage.ConflictTokenMismatch {
		t.Fatalf("expected ConflictTokenMismatch, got %v", err)
	}

	rangeStep.Store(3)
	if _, err := provRange.GuardedHead(ctx, selR); err == nil {
		t.Fatal("expected 403 AccessDenied")
	} else if se, ok := storage.AsStorageError(err); !ok || se.Kind() != storage.KindAccessDenied {
		t.Fatalf("expected KindAccessDenied, got %v", err)
	}

	rangeStep.Store(4)
	if _, err := provRange.GuardedGetRange(ctx, storage.GuardedRangeRequest{Selection: selR, Offset: 9, Length: 1}); err == nil {
		t.Fatal("expected 416 InvalidArgument")
	} else if se, ok := storage.AsStorageError(err); !ok || se.Kind() != storage.KindInvalidArgument {
		t.Fatalf("expected KindInvalidArgument, got %v", err)
	}

	rangeStep.Store(5)
	if _, err := provRange.GuardedGet(ctx, selR); err == nil {
		t.Fatal("expected 503 SlowDown Throttled")
	} else if se, ok := storage.AsStorageError(err); !ok || se.Kind() != storage.KindThrottled {
		t.Fatalf("expected KindThrottled, got %v", err)
	} else if ra, ok := se.RetryAfter(); !ok || ra != 17*time.Second {
		t.Fatalf("expected RetryAfter=17s, got %v %v", ra, ok)
	}

	// 3. ListDelimited whole-page validation (missing IsTruncated, inconsistent token, collision, out-of-root)
	var listXML atomic.Value
	srvList := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "application/xml")
		w.WriteHeader(http.StatusOK)
		_, _ = w.Write([]byte(listXML.Load().(string)))
	}))
	defer srvList.Close()

	teamRoot := "team"
	provList := mustTestProvider(t, srvList.URL, "list-bucket", &teamRoot)

	badPages := []string{
		// Missing <IsTruncated>
		`<?xml version="1.0" encoding="UTF-8"?><ListBucketResult><Name>list-bucket</Name><Contents><Key>team/a.txt</Key><Size>1</Size></Contents></ListBucketResult>`,
		// Inconsistent IsTruncated=true without NextContinuationToken
		`<?xml version="1.0" encoding="UTF-8"?><ListBucketResult><Name>list-bucket</Name><IsTruncated>true</IsTruncated><Contents><Key>team/a.txt</Key><Size>1</Size></Contents></ListBucketResult>`,
		// Out-of-root sibling collision "team2/a.txt"
		`<?xml version="1.0" encoding="UTF-8"?><ListBucketResult><Name>list-bucket</Name><IsTruncated>false</IsTruncated><Contents><Key>team2/a.txt</Key><Size>1</Size></Contents></ListBucketResult>`,
		// Empty projected common prefix "team/"
		`<?xml version="1.0" encoding="UTF-8"?><ListBucketResult><Name>list-bucket</Name><IsTruncated>false</IsTruncated><CommonPrefixes><Prefix>team/</Prefix></CommonPrefixes></ListBucketResult>`,
		// Collision between object and common prefix
		`<?xml version="1.0" encoding="UTF-8"?><ListBucketResult><Name>list-bucket</Name><IsTruncated>false</IsTruncated><Contents><Key>team/docs/</Key><Size>0</Size></Contents><CommonPrefixes><Prefix>team/docs/</Prefix></CommonPrefixes></ListBucketResult>`,
	}
	for i, xmlBody := range badPages {
		listXML.Store(xmlBody)
		_, err := provList.ListDelimited(ctx, storage.DelimiterListRequest{Delimiter: "/"})
		if se, ok := storage.AsStorageError(err); !ok || se.Kind() != storage.KindOther {
			t.Fatalf("bad page %d: expected KindOther whole-page failure, got %v", i, err)
		}
		assertNoSDKTypesOrSecretsInError(t, err, "team2/a.txt", "team/")
	}

	// Valid mixed page succeeds and strips "team/" once.
	listXML.Store(`<?xml version="1.0" encoding="UTF-8"?><ListBucketResult><Name>list-bucket</Name><IsTruncated>true</IsTruncated><NextContinuationToken>tok-1</NextContinuationToken><Contents><Key>team/root.txt</Key><Size>7</Size></Contents><CommonPrefixes><Prefix>team/docs/</Prefix></CommonPrefixes></ListBucketResult>`)
	dlRes, err := provList.ListDelimited(ctx, storage.DelimiterListRequest{Delimiter: "/"})
	if err != nil {
		t.Fatalf("valid ListDelimited failed: %v", err)
	}
	if !dlRes.IsTruncated || *dlRes.ContinuationToken != "tok-1" || len(dlRes.Objects) != 1 || dlRes.Objects[0].Path != "root.txt" || len(dlRes.CommonPrefixes) != 1 || dlRes.CommonPrefixes[0] != "docs/" {
		t.Fatalf("unexpected ListDelimited result: %+v", dlRes)
	}
}

func TestStreamBodySanitizationNonEmptyPutThrottleRetryDropAndMalformedXML(t *testing.T) {
	ctx := context.Background()

	// 1. Non-empty Provider.Put receiving 503 SlowDown + Retry-After: 17 maps to KindThrottled in 1 attempt (never clobbered by unseekable rewind).
	var putAttempts atomic.Int32
	srvSlow := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		putAttempts.Add(1)
		_, _ = io.ReadAll(r.Body)
		w.Header().Set("Content-Type", "application/xml")
		w.Header().Set("Retry-After", "17")
		w.WriteHeader(http.StatusServiceUnavailable)
		_, _ = w.Write([]byte(`<?xml version="1.0" encoding="UTF-8"?><Error><Code>SlowDown</Code><Message>slow-down-detail-sentinel</Message></Error>`))
	}))
	defer srvSlow.Close()

	provSlow := mustTestProvider(t, srvSlow.URL, "slow-bucket", nil)
	sz := uint64(5)
	_, slowErr := provSlow.Put(ctx, "item.bin", bytes.NewReader([]byte("hello")), storage.PutOptions{ContentLength: &sz})
	if got := putAttempts.Load(); got != 1 {
		t.Fatalf("non-empty Put attempts=%d, want 1", got)
	}
	seSlow, ok := storage.AsStorageError(slowErr)
	if !ok || seSlow.Kind() != storage.KindThrottled {
		t.Fatalf("expected KindThrottled on non-empty Put 503 SlowDown, got %v", slowErr)
	}
	if ra, hasRA := seSlow.RetryAfter(); !hasRA || ra != 17*time.Second {
		t.Fatalf("expected RetryAfter=17s, got %v (%v)", ra, hasRA)
	}
	assertNoSDKTypesOrSecretsInError(t, slowErr, "slow-down-detail-sentinel")

	// 2. Retrying Head: Attempt 1 returns 500 InternalError, Attempt 2 drops TCP -> terminal error must be KindProviderUnavailable (no stale capture).
	lnDrop, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	defer func() { _ = lnDrop.Close() }()
	go func() {
		// Attempt 1: 500 InternalError
		c1, err := lnDrop.Accept()
		if err != nil {
			return
		}
		var b1 [1024]byte
		_, _ = c1.Read(b1[:])
		_, _ = c1.Write([]byte("HTTP/1.1 500 Internal Server Error\r\nContent-Type: application/xml\r\nContent-Length: 74\r\nConnection: close\r\n\r\n<?xml version=\"1.0\" encoding=\"UTF-8\"?><Error><Code>InternalError</Code></Error>"))
		_ = c1.Close()

		// Remaining attempts: immediate TCP close before HTTP response.
		for range 4 {
			cn, aErr := lnDrop.Accept()
			if aErr != nil {
				return
			}
			_ = cn.Close()
		}
	}()
	provDrop := mustTestProvider(t, "http://"+lnDrop.Addr().String(), "drop-bucket", nil)
	_, dropErr := provDrop.Head(ctx, "k.bin")
	if seDrop, ok := storage.AsStorageError(dropErr); !ok || seDrop.Kind() != storage.KindProviderUnavailable {
		t.Fatalf("expected KindProviderUnavailable after retry TCP drop, got %v", dropErr)
	}
	assertNoSDKTypesOrSecretsInError(t, dropErr, lnDrop.Addr().String())

	// 3. 200 OK with truncated/malformed XML on List -> KindProviderUnavailable ("S3 response transport failed").
	srvBadXML := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "application/xml")
		w.WriteHeader(http.StatusOK)
		_, _ = w.Write([]byte(`<?xml version="1.0"?><ListBucketResult><Contents><Key>truncated`))
	}))
	defer srvBadXML.Close()
	provBadXML := mustTestProvider(t, srvBadXML.URL, "xml-bucket", nil)
	_, xmlErr := provBadXML.List(ctx, storage.ListOptions{})
	if seXML, ok := storage.AsStorageError(xmlErr); !ok || seXML.Kind() != storage.KindProviderUnavailable {
		t.Fatalf("expected KindProviderUnavailable on truncated 200 OK XML, got %v", xmlErr)
	}
	assertNoSDKTypesOrSecretsInError(t, xmlErr, "truncated")

	// 4. Provider.Get / GetRange mid-stream truncation sanitizes SDK/socket errors and strips endpoint hostnames.
	lnTrunc, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	defer func() { _ = lnTrunc.Close() }()
	go func() {
		for range 2 {
			c, aErr := lnTrunc.Accept()
			if aErr != nil {
				return
			}
			var buf [1024]byte
			_, _ = c.Read(buf[:])
			_, _ = c.Write([]byte("HTTP/1.1 200 OK\r\nContent-Length: 100\r\nConnection: close\r\n\r\nabc"))
			_ = c.Close()
		}
	}()
	provTrunc := mustTestProvider(t, "http://"+lnTrunc.Addr().String(), "trunc-bucket", nil)
	rcGet, err := provTrunc.Get(ctx, "short.bin")
	if err != nil {
		t.Fatalf("Get headers should succeed: %v", err)
	}
	_, readGetErr := io.ReadAll(rcGet)
	_ = rcGet.Close()
	if !errors.Is(readGetErr, io.ErrUnexpectedEOF) {
		t.Fatalf("expected ErrUnexpectedEOF on truncated Get stream, got %v", readGetErr)
	}
	assertNoSDKTypesOrSecretsInError(t, readGetErr, lnTrunc.Addr().String())

	rcRng, err := provTrunc.GetRange(ctx, storage.GetRangeRequest{Key: "short.bin", Offset: 0, Length: 50})
	if err != nil {
		t.Fatalf("GetRange headers should succeed: %v", err)
	}
	_, readRngErr := io.ReadAll(rcRng)
	_ = rcRng.Close()
	if !errors.Is(readRngErr, io.ErrUnexpectedEOF) {
		t.Fatalf("expected ErrUnexpectedEOF on truncated GetRange stream, got %v", readRngErr)
	}
	assertNoSDKTypesOrSecretsInError(t, readRngErr, lnTrunc.Addr().String())
}
