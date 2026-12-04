// SPDX-License-Identifier: MIT OR Apache-2.0

package s3

import (
	"context"
	"errors"
	"fmt"
	"io"
	"sync"
	"sync/atomic"

	"github.com/3leaps/storageprims/storage"
)

// controlContext derives a context bounded by control.Deadline() and cancelled
// immediately when control.Cancellation().Done() closes. Calling the returned
// cancel func tears down the cancellation watcher goroutine deterministically.
func controlContext(control storage.OperationControl) (context.Context, context.CancelFunc) {
	base := context.Background()
	var (
		ctx    context.Context
		cancel context.CancelFunc
	)
	if !control.Deadline().IsZero() {
		ctx, cancel = context.WithDeadline(base, control.Deadline())
	} else {
		ctx, cancel = context.WithCancel(base)
	}

	doneCh := control.Cancellation().Done()
	if doneCh == nil {
		return ctx, cancel
	}

	stopWatch := make(chan struct{})
	var stopOnce sync.Once
	go func() {
		select {
		case <-doneCh:
			cancel()
		case <-ctx.Done():
		case <-stopWatch:
		}
	}()

	return ctx, func() {
		stopOnce.Do(func() {
			close(stopWatch)
		})
		cancel()
	}
}

type bodyAbortKind uint8

const (
	bodyAbortNone bodyAbortKind = iota
	bodyAbortControl
	bodyAbortShortStream
	bodyAbortOverlongStream
	bodyAbortReadError
)

type bodyAbortState struct {
	mu          sync.Mutex
	kind        bodyAbortKind
	controlKind storage.ExtensionErrorKind
}

func (s *bodyAbortState) record(kind bodyAbortKind, controlKind storage.ExtensionErrorKind) {
	s.mu.Lock()
	if s.kind == bodyAbortNone {
		s.kind = kind
		s.controlKind = controlKind
	}
	s.mu.Unlock()
}

func (s *bodyAbortState) load() (bodyAbortKind, storage.ExtensionErrorKind) {
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.kind, s.controlKind
}

// putBodyReader enforces exact declared contentLength on ordinary Provider.Put
// without buffering the full payload in memory.
type putBodyReader struct {
	reader          io.Reader
	remaining       uint64
	pendingTail     []byte
	checkedEOF      bool
	transportClosed atomic.Bool
}

func newPutBodyReader(reader io.Reader, contentLength uint64) *putBodyReader {
	return &putBodyReader{
		reader:    reader,
		remaining: contentLength,
	}
}

func (r *putBodyReader) Close() error {
	r.transportClosed.Store(true)
	return nil
}

func (r *putBodyReader) Read(p []byte) (int, error) {
	if len(p) == 0 {
		return 0, nil
	}
	if r.transportClosed.Load() {
		return 0, errors.New("request body closed by transport")
	}
	if len(r.pendingTail) > 0 {
		n := copy(p, r.pendingTail)
		r.pendingTail = r.pendingTail[n:]
		if len(r.pendingTail) == 0 && r.checkedEOF {
			return n, io.EOF
		}
		return n, nil
	}
	if r.checkedEOF {
		return 0, io.EOF
	}
	if r.remaining == 0 {
		var probe [1]byte
		for {
			pn, perr := r.reader.Read(probe[:])
			if pn > 0 {
				return 0, errors.New("stream exceeded declared content_length")
			}
			if errors.Is(perr, io.EOF) {
				r.checkedEOF = true
				return 0, io.EOF
			}
			if perr != nil {
				return 0, errors.New("put body read failed")
			}
		}
	}

	limit := min(uint64(len(p)), uint64(streamReadChunkBytes), r.remaining)
	buf := make([]byte, int(limit)) // #nosec G115 -- capped by streamReadChunkBytes (8 KiB)
	var (
		n   int
		err error
	)
	for {
		n, err = r.reader.Read(buf)
		if n < 0 {
			return 0, errors.New("put body read failed")
		}
		if n > 0 || err != nil {
			break
		}
	}
	if err != nil && !errors.Is(err, io.EOF) {
		return 0, errors.New("put body read failed")
	}
	if n == 0 && errors.Is(err, io.EOF) {
		return 0, fmt.Errorf("%w: stream ended short of declared content_length", io.ErrUnexpectedEOF)
	}
	r.remaining -= uint64(n) // #nosec G115 -- 0 < n <= len(buf) verified above
	if errors.Is(err, io.EOF) && r.remaining > 0 {
		return 0, fmt.Errorf("%w: stream ended short of declared content_length", io.ErrUnexpectedEOF)
	}

	if r.remaining == 0 {
		var probe [1]byte
		for {
			pn, perr := r.reader.Read(probe[:])
			if pn > 0 {
				return 0, errors.New("stream exceeded declared content_length")
			}
			if errors.Is(perr, io.EOF) {
				r.checkedEOF = true
				break
			}
			if perr != nil {
				return 0, errors.New("put body read failed")
			}
		}
	}

	copied := copy(p, buf[:n])
	if copied < n {
		r.pendingTail = append(r.pendingTail[:0], buf[copied:n]...)
		return copied, nil
	}
	if r.checkedEOF {
		return copied, io.EOF
	}
	return copied, nil
}

// trackedPutBodyReader enforces OperationControl, exact contentLength, and
// final-chunk withholding for PreparedPut.Execute (ADR-0005 Guardrail 5).
// When an overlong stream or error occurs at the final chunk, pendingFinal is
// discarded so fewer than contentLength bytes ever reach the TCP socket.
type trackedPutBodyReader struct {
	reader          io.Reader
	remaining       uint64
	pendingFinal    []byte
	checkedEOF      bool
	transportClosed atomic.Bool
	abort           *bodyAbortState
	delivered       *atomic.Uint64
	control         storage.OperationControl
}

func newTrackedPutBodyReader(
	reader io.Reader,
	contentLength uint64,
	abort *bodyAbortState,
	delivered *atomic.Uint64,
	control storage.OperationControl,
) *trackedPutBodyReader {
	return &trackedPutBodyReader{
		reader:    reader,
		remaining: contentLength,
		abort:     abort,
		delivered: delivered,
		control:   control,
	}
}

func (r *trackedPutBodyReader) Close() error {
	r.transportClosed.Store(true)
	return nil
}

func (r *trackedPutBodyReader) Read(p []byte) (int, error) {
	if len(p) == 0 {
		return 0, nil
	}
	if r.transportClosed.Load() {
		return 0, errors.New("request body closed by transport")
	}
	if ck, ok := r.control.Check(); ok {
		r.pendingFinal = nil
		r.abort.record(bodyAbortControl, ck)
		return 0, errors.New("admitted write stopped before completion")
	}

	if len(r.pendingFinal) > 0 {
		n := copy(p, r.pendingFinal)
		r.pendingFinal = r.pendingFinal[n:]
		r.delivered.Add(uint64(n)) // #nosec G115 -- copy returns n >= 0
		if len(r.pendingFinal) == 0 && r.checkedEOF {
			return n, io.EOF
		}
		return n, nil
	}
	if r.checkedEOF {
		return 0, io.EOF
	}

	limit := min(uint64(streamReadChunkBytes), r.remaining)
	buf := make([]byte, int(limit)) // #nosec G115 -- capped by streamReadChunkBytes (8 KiB)
	var (
		n   int
		err error
	)
	for {
		if r.transportClosed.Load() {
			return 0, errors.New("request body closed by transport")
		}
		if ck, ok := r.control.Check(); ok {
			r.pendingFinal = nil
			r.abort.record(bodyAbortControl, ck)
			return 0, errors.New("admitted write stopped before completion")
		}
		n, err = r.reader.Read(buf)
		if n < 0 {
			r.pendingFinal = nil
			r.abort.record(bodyAbortReadError, "")
			return 0, errors.New("admitted write body read failed")
		}
		if n > 0 || err != nil {
			break
		}
	}

	if r.transportClosed.Load() {
		return 0, errors.New("request body closed by transport")
	}
	if ck, ok := r.control.Check(); ok {
		r.pendingFinal = nil
		r.abort.record(bodyAbortControl, ck)
		return 0, errors.New("admitted write stopped before completion")
	}

	if err != nil && !errors.Is(err, io.EOF) {
		r.pendingFinal = nil
		r.abort.record(bodyAbortReadError, "")
		return 0, errors.New("admitted write body read failed")
	}
	if n == 0 && errors.Is(err, io.EOF) {
		r.abort.record(bodyAbortShortStream, "")
		return 0, io.ErrUnexpectedEOF
	}

	r.remaining -= uint64(n) // #nosec G115 -- 0 < n <= len(buf) verified above
	if errors.Is(err, io.EOF) && r.remaining > 0 {
		r.abort.record(bodyAbortShortStream, "")
		return 0, io.ErrUnexpectedEOF
	}

	if r.remaining == 0 {
		// Hold buf[:n] until a 1-byte EOF probe confirms exact length.
		var probe [1]byte
		for {
			if ck, ok := r.control.Check(); ok {
				r.pendingFinal = nil
				r.abort.record(bodyAbortControl, ck)
				return 0, errors.New("admitted write stopped before completion")
			}
			pn, perr := r.reader.Read(probe[:])
			if ck, ok := r.control.Check(); ok {
				r.pendingFinal = nil
				r.abort.record(bodyAbortControl, ck)
				return 0, errors.New("admitted write stopped before completion")
			}
			if pn > 0 {
				r.pendingFinal = nil
				r.abort.record(bodyAbortOverlongStream, "")
				return 0, errors.New("stream exceeded admitted content_length")
			}
			if errors.Is(perr, io.EOF) {
				r.checkedEOF = true
				break
			}
			if perr != nil {
				r.pendingFinal = nil
				r.abort.record(bodyAbortReadError, "")
				return 0, errors.New("admitted write body read failed")
			}
		}
	}

	copied := copy(p, buf[:n])
	r.delivered.Add(uint64(copied)) // #nosec G115 -- copy returns copied >= 0
	if copied < n {
		r.pendingFinal = append(r.pendingFinal[:0], buf[copied:n]...)
		return copied, nil
	}
	if r.checkedEOF {
		return copied, io.EOF
	}
	return copied, nil
}

// declaredLengthReadCloser wraps a response body, enforcing exact Content-Length
// when known (DDR-0008, DDR-0013) and releasing any bound request context on Close.
type declaredLengthReadCloser struct {
	inner      io.ReadCloser
	hasLength  bool
	remaining  uint64
	checkedEnd bool
	onClose    func()
	closeOnce  sync.Once
}

func newDeclaredLengthReadCloser(inner io.ReadCloser, contentLength *uint64, onClose func()) io.ReadCloser {
	d := &declaredLengthReadCloser{
		inner:   inner,
		onClose: onClose,
	}
	if contentLength != nil {
		d.hasLength = true
		d.remaining = *contentLength
	}
	return d
}

func (d *declaredLengthReadCloser) Read(p []byte) (int, error) {
	if len(p) == 0 {
		return 0, nil
	}
	if !d.hasLength {
		n, err := d.inner.Read(p)
		if err != nil && !errors.Is(err, io.EOF) {
			return n, errors.New("S3 response body stream failed")
		}
		return n, err
	}
	if d.checkedEnd {
		return 0, io.EOF
	}
	if d.remaining == 0 {
		var probe [1]byte
		for {
			pn, perr := d.inner.Read(probe[:])
			if pn > 0 {
				return 0, errors.New("stream exceeded declared response length")
			}
			if errors.Is(perr, io.EOF) {
				d.checkedEnd = true
				return 0, io.EOF
			}
			if perr != nil {
				return 0, errors.New("S3 response body stream failed")
			}
		}
	}

	limit := len(p)
	if uint64(limit) > d.remaining {
		limit = int(d.remaining) // #nosec G115 -- d.remaining < len(p) <= MaxInt
	}
	n, err := d.inner.Read(p[:limit])
	if n < 0 {
		return 0, errors.New("S3 response body stream failed")
	}
	if n > 0 {
		d.remaining -= uint64(n)
	}
	if err != nil {
		if errors.Is(err, io.EOF) {
			if d.remaining > 0 {
				return n, fmt.Errorf("%w: stream ended before declared response length", io.ErrUnexpectedEOF)
			}
			d.checkedEnd = true
			return n, io.EOF
		}
		if errors.Is(err, io.ErrUnexpectedEOF) {
			return n, fmt.Errorf("%w: stream ended before declared response length", io.ErrUnexpectedEOF)
		}
		return n, errors.New("S3 response body stream failed")
	}
	return n, nil
}

func (d *declaredLengthReadCloser) Close() error {
	err := d.inner.Close()
	d.closeOnce.Do(func() {
		if d.onClose != nil {
			d.onClose()
		}
	})
	if err != nil {
		return errors.New("failed to close S3 response stream")
	}
	return nil
}
