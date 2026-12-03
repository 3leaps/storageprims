// SPDX-License-Identifier: MIT OR Apache-2.0

package storage

import (
	"fmt"
	"sync"
	"sync/atomic"
	"time"
)

type cancellationState struct {
	cancelled atomic.Bool
	once      sync.Once
	ch        chan struct{}
}

// Cancellation is a shared monotonic cancellation latch.
// Copies of a Cancellation created via NewCancellation share the same latch,
// and Done() never loses a cancellation notification racing registration.
type Cancellation struct {
	state *cancellationState
}

// NewCancellation constructs an uncanceled monotonic latch.
func NewCancellation() Cancellation {
	return Cancellation{
		state: &cancellationState{
			ch: make(chan struct{}),
		},
	}
}

// Cancel permanently trips the latch. Repeated calls are idempotent.
// Calling Cancel on a zero-value Cancellation panics; construct via NewCancellation.
func (c Cancellation) Cancel() {
	if c.state == nil {
		panic("storage: Cancel called on uninitialized zero-value Cancellation; use storage.NewCancellation()")
	}
	c.state.cancelled.Store(true)
	c.state.once.Do(func() {
		close(c.state.ch)
	})
}

// IsCancelled reports whether Cancel has been called.
func (c Cancellation) IsCancelled() bool {
	if c.state == nil {
		return false
	}
	return c.state.cancelled.Load()
}

// Done returns a channel that is closed when Cancel is called.
func (c Cancellation) Done() <-chan struct{} {
	if c.state == nil {
		return nil
	}
	return c.state.ch
}

func (c Cancellation) String() string {
	return fmt.Sprintf("Cancellation{cancelled:%t}", c.IsCancelled())
}

func (c Cancellation) GoString() string { return c.String() }

// OperationControl pairs one absolute deadline (retaining Go's monotonic clock
// reading when constructed from time.Now().Add(...)) with one monotonic
// Cancellation latch shared across all steps of an operation.
type OperationControl struct {
	deadline     time.Time
	cancellation Cancellation
}

// NewOperationControl constructs an OperationControl with an explicit absolute
// deadline and shared Cancellation latch. If cancellation is uninitialized, a
// fresh latch is allocated.
func NewOperationControl(deadline time.Time, cancellation Cancellation) OperationControl {
	if cancellation.state == nil {
		cancellation = NewCancellation()
	}
	return OperationControl{
		deadline:     deadline,
		cancellation: cancellation,
	}
}

// Deadline returns the operation's absolute deadline.
func (o OperationControl) Deadline() time.Time { return o.deadline }

// Cancellation returns the shared monotonic cancellation latch.
func (o OperationControl) Cancellation() Cancellation { return o.cancellation }

// Check inspects whether cancellation has been tripped or the deadline has
// passed, returning (ExtErrCancelled, true), (ExtErrDeadline, true), or ("", false).
func (o OperationControl) Check() (ExtensionErrorKind, bool) {
	if o.cancellation.IsCancelled() {
		return ExtErrCancelled, true
	}
	if o.deadline.IsZero() || !time.Now().Before(o.deadline) {
		return ExtErrDeadline, true
	}
	return "", false
}

func (o OperationControl) String() string {
	return fmt.Sprintf("OperationControl{cancelled:%t}", o.cancellation.IsCancelled())
}

func (o OperationControl) GoString() string { return o.String() }
