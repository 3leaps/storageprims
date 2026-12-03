// SPDX-License-Identifier: MIT OR Apache-2.0

package ops

import (
	"errors"
	"io"
	"sync"

	"github.com/3leaps/storageprims/storage"
)

var errRelaySourceValidationFailed = errors.New("relay source validation failed")

type relayProgress struct {
	mu        sync.Mutex
	consumed  uint64
	delivered uint64
	validated bool
	failure   *TransferFailureKind
}

func (p *relayProgress) snapshot() (consumed, delivered uint64, validated bool, failure *TransferFailureKind) {
	p.mu.Lock()
	defer p.mu.Unlock()
	var fk *TransferFailureKind
	if p.failure != nil {
		v := *p.failure
		fk = &v
	}
	return p.consumed, p.delivered, p.validated, fk
}

type validatingReader struct {
	source   io.Reader
	expected uint64
	buffer   []byte
	start    int
	end      int
	progress *relayProgress
	control  storage.OperationControl
}

func newValidatingReader(
	source io.Reader,
	expected uint64,
	bufferBytes int,
	progress *relayProgress,
	control storage.OperationControl,
) *validatingReader {
	return &validatingReader{
		source:   source,
		expected: expected,
		buffer:   make([]byte, bufferBytes),
		progress: progress,
		control:  control,
	}
}

func (r *validatingReader) fail(kind TransferFailureKind) (int, error) {
	r.progress.mu.Lock()
	if r.progress.failure == nil {
		k := kind
		r.progress.failure = &k
	}
	r.progress.mu.Unlock()
	return 0, errRelaySourceValidationFailed
}

func (r *validatingReader) Read(out []byte) (int, error) {
	if len(out) == 0 {
		return 0, nil
	}
	if kind, ok := stoppedControl(r.control); ok {
		return r.fail(kind)
	}

	r.progress.mu.Lock()
	consumed := r.progress.consumed
	validated := r.progress.validated
	alreadyFailed := r.progress.failure != nil
	r.progress.mu.Unlock()

	if alreadyFailed {
		return r.fail(FailureSourceBody)
	}

	if r.start == r.end && consumed < r.expected {
		rem := r.expected - consumed
		limit := len(r.buffer)
		if rem < uint64(limit) {
			limit = int(rem) // #nosec G115 -- rem < len(r.buffer) <= MaxInt
		}

		var n int
		var err error
		for {
			if kind, ok := stoppedControl(r.control); ok {
				return r.fail(kind)
			}
			n, err = r.source.Read(r.buffer[:limit])
			if n < 0 {
				return r.fail(FailureSourceBody)
			}
			if n > 0 || err != nil {
				break
			}
		}

		if err != nil && !errors.Is(err, io.EOF) {
			if n > 0 {
				r.progress.mu.Lock()
				r.progress.consumed += uint64(n)
				r.progress.mu.Unlock()
			}
			if kind, ok := stoppedControl(r.control); ok {
				return r.fail(kind)
			}
			return r.fail(FailureSourceBody)
		}

		if n == 0 && errors.Is(err, io.EOF) {
			if kind, ok := stoppedControl(r.control); ok {
				return r.fail(kind)
			}
			return r.fail(FailureLengthMismatch)
		}

		newConsumed := consumed + uint64(n) // #nosec G115 -- n > 0 verified above
		r.progress.mu.Lock()
		r.progress.consumed = newConsumed
		r.progress.mu.Unlock()
		consumed = newConsumed

		if kind, ok := stoppedControl(r.control); ok {
			return r.fail(kind)
		}

		if errors.Is(err, io.EOF) && consumed < r.expected {
			return r.fail(FailureLengthMismatch)
		}

		r.start = 0
		r.end = n
	}

	if consumed == r.expected && !validated {
		var probe [1]byte
		var pn int
		var perr error
		for {
			if kind, ok := stoppedControl(r.control); ok {
				return r.fail(kind)
			}
			pn, perr = r.source.Read(probe[:])
			if pn > 0 || perr != nil {
				break
			}
		}

		if pn > 0 {
			r.progress.mu.Lock()
			r.progress.consumed = consumed + 1
			r.progress.mu.Unlock()
			if kind, ok := stoppedControl(r.control); ok {
				return r.fail(kind)
			}
			return r.fail(FailureLengthMismatch)
		}

		if perr != nil && !errors.Is(perr, io.EOF) {
			if kind, ok := stoppedControl(r.control); ok {
				return r.fail(kind)
			}
			return r.fail(FailureSourceBody)
		}

		r.progress.mu.Lock()
		r.progress.validated = true
		r.progress.mu.Unlock()
	}

	if kind, ok := stoppedControl(r.control); ok {
		return r.fail(kind)
	}

	if r.start == r.end {
		return 0, io.EOF
	}

	avail := r.end - r.start
	count := len(out)
	if avail < count {
		count = avail
	}
	copy(out[:count], r.buffer[r.start:r.start+count])
	r.start += count

	r.progress.mu.Lock()
	r.progress.delivered += uint64(count)
	r.progress.mu.Unlock()

	return count, nil
}
