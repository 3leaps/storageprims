// SPDX-License-Identifier: MIT OR Apache-2.0

package local

import (
	"context"
	"errors"
	"io"
	"math"
	"os"
	"runtime"
	"sync"
	"sync/atomic"
	"time"

	"github.com/3leaps/storageprims/internal/rooted"
	"github.com/3leaps/storageprims/storage"
)

const ioChunkBytes = 64 * 1024

type syncFault uint8

const (
	syncFaultNone syncFault = iota
	syncFaultBeforePublish
	syncFaultAfterPublish
	syncFaultCancelAfterPublish
)

type rootHolder struct {
	mu     sync.RWMutex
	closed bool
	root   *rooted.Root
}

func (h *rootHolder) close() error {
	h.mu.Lock()
	defer h.mu.Unlock()
	if h.closed || h.root == nil {
		return nil
	}
	h.closed = true
	err := h.root.Close()
	h.root = nil
	return err
}

func (h *rootHolder) acquire(op storage.StorageOperation) (*rooted.Root, func(), *storage.StorageError) {
	h.mu.RLock()
	if h.closed || h.root == nil {
		h.mu.RUnlock()
		return nil, nil, storage.NewProviderUnavailableError(
			storage.ProviderLocal,
			op,
			"local provider handle has been closed",
		)
	}
	return h.root, h.mu.RUnlock, nil
}

// Provider is a root-contained local filesystem storage provider (DDR-0012).
// Its formatting and error chains never disclose the configured root path.
type Provider struct {
	holder    *rootHolder
	cleanup   runtime.Cleanup
	syncFault atomic.Uint32
}

// LocalProvider aliases Provider for naming parity with Rust storageprims-local.
type LocalProvider = Provider

// New opens rootPath as a confined local storage provider without following a
// symlink or reparse point at the final root component.
func New(rootPath string) (*Provider, error) {
	r, stErr := rooted.Open(rootPath)
	if stErr != nil {
		return nil, stErr
	}
	holder := &rootHolder{root: r}
	p := &Provider{holder: holder}
	p.cleanup = runtime.AddCleanup(p, func(h *rootHolder) {
		_ = h.close()
	}, holder)
	return p, nil
}

// NewProvider aliases New.
func NewProvider(rootPath string) (*Provider, error) {
	return New(rootPath)
}

// Close releases the retained OS root directory handles.
func (p *Provider) Close() error {
	if p == nil || p.holder == nil {
		return nil
	}
	p.cleanup.Stop()
	return p.holder.close()
}

func (p *Provider) setSyncFault(fault syncFault) {
	p.syncFault.Store(uint32(fault))
}

func (p *Provider) currentSyncFault() syncFault {
	return syncFault(p.syncFault.Load())
}

func (p *Provider) String() string   { return "LocalProvider{}" }
func (p *Provider) GoString() string { return "local.Provider{}" }

func (p *Provider) ProviderKind() storage.ProviderKind { return storage.ProviderLocal }

func (p *Provider) Capabilities() []storage.Capability {
	caps := []storage.Capability{storage.CapDelimiterListing, storage.CapCredentialProbe}
	if rooted.SupportsCreateOnly() {
		caps = append(caps, storage.CapConditionalPut)
	}
	return caps
}

func (p *Provider) ReadResponses() storage.ReadResponseProvider      { return p }
func (p *Provider) AdmittedPuts() storage.AdmittedPutProvider        { return p }
func (p *Provider) GuardedReads() storage.GuardedReadProvider        { return nil }
func (p *Provider) DelimiterLists() storage.DelimiterListingProvider { return p }
func (p *Provider) SupportsDelimiter(delimiter string) bool          { return delimiter == "/" }

func checkContext(ctx context.Context, op storage.StorageOperation) *storage.StorageError {
	if ctx == nil {
		return nil
	}
	if err := ctx.Err(); err != nil {
		return storage.NewIOError(&op, err)
	}
	return nil
}

func (p *Provider) List(ctx context.Context, options storage.ListOptions) (storage.ListResult, error) {
	if stErr := checkContext(ctx, storage.OpList); stErr != nil {
		return storage.ListResult{}, stErr
	}
	root, release, stErr := p.holder.acquire(storage.OpList)
	if stErr != nil {
		return storage.ListResult{}, stErr
	}
	defer release()

	res, _, err := listFlat(ctx, root, options, defaultListLimits())
	return res, err
}

func (p *Provider) ListDelimited(ctx context.Context, request storage.DelimiterListRequest) (storage.DelimiterListResult, error) {
	if stErr := checkContext(ctx, storage.OpList); stErr != nil {
		return storage.DelimiterListResult{}, stErr
	}
	if request.Delimiter != "/" {
		op := storage.OpList
		return storage.DelimiterListResult{}, storage.NewInvalidArgumentError(
			&op,
			"delimiter",
			"local delimiter listing supports only '/'",
		)
	}
	root, release, stErr := p.holder.acquire(storage.OpList)
	if stErr != nil {
		return storage.DelimiterListResult{}, stErr
	}
	defer release()

	res, _, err := listDelimited(ctx, root, request, defaultListLimits())
	return res, err
}

func (p *Provider) Head(ctx context.Context, key string) (storage.ObjectMetadata, error) {
	if stErr := checkContext(ctx, storage.OpHead); stErr != nil {
		return storage.ObjectMetadata{}, stErr
	}
	root, release, stErr := p.holder.acquire(storage.OpHead)
	if stErr != nil {
		return storage.ObjectMetadata{}, stErr
	}
	defer release()

	meta, headErr := root.HeadMetadata(key)
	if headErr != nil {
		return storage.ObjectMetadata{}, headErr
	}
	return meta, nil
}

func (p *Provider) Get(ctx context.Context, key string) (io.ReadCloser, error) {
	if stErr := checkContext(ctx, storage.OpGet); stErr != nil {
		return nil, stErr
	}
	root, release, stErr := p.holder.acquire(storage.OpGet)
	if stErr != nil {
		return nil, stErr
	}
	defer release()

	f, _, openErr := root.OpenRead(key, storage.OpGet)
	if openErr != nil {
		return nil, openErr
	}
	return &sanitizedFileReadCloser{f: f, key: key, op: storage.OpGet}, nil
}

func (p *Provider) GetRange(ctx context.Context, request storage.GetRangeRequest) (io.ReadCloser, error) {
	if stErr := checkContext(ctx, storage.OpGetRange); stErr != nil {
		return nil, stErr
	}
	op := storage.OpGetRange
	if request.Length == 0 {
		return nil, storage.NewInvalidArgumentError(&op, "length", "range length must be greater than zero")
	}
	if request.Offset > math.MaxUint64-(request.Length-1) {
		return nil, storage.NewInvalidArgumentError(&op, "length", "range offset and length overflow byte range")
	}
	if request.Offset > math.MaxInt64 {
		return nil, storage.NewInvalidArgumentError(&op, "offset", "range offset exceeds supported file offset")
	}

	root, release, stErr := p.holder.acquire(storage.OpGetRange)
	if stErr != nil {
		return nil, stErr
	}
	defer release()

	f, meta, openErr := root.OpenRead(request.Key, storage.OpGetRange)
	if openErr != nil {
		return nil, openErr
	}
	if request.Offset >= meta.Size {
		_ = f.Close()
		return nil, storage.NewInvalidArgumentError(&op, "offset", "range offset is at or beyond object size")
	}
	if _, err := f.Seek(int64(request.Offset), io.SeekStart); err != nil {
		_ = f.Close()
		return nil, rooted.OSErrorKey(err, storage.OpGetRange, &request.Key)
	}
	clampedLen := min(request.Length, meta.Size-request.Offset)
	return &boundedFileReadCloser{
		f:         f,
		remaining: clampedLen,
		key:       request.Key,
		op:        storage.OpGetRange,
	}, nil
}

func (p *Provider) Put(ctx context.Context, key string, body io.Reader, options storage.PutOptions) (storage.PutResult, error) {
	if stErr := checkContext(ctx, storage.OpPut); stErr != nil {
		return storage.PutResult{}, stErr
	}
	if stErr := rooted.ValidateKey(key, storage.OpPut); stErr != nil {
		return storage.PutResult{}, stErr
	}
	createOnly, optErr := validatePutOptions(options)
	if optErr != nil {
		return storage.PutResult{}, optErr
	}
	if body == nil {
		op := storage.OpPut
		return storage.PutResult{}, storage.NewInvalidArgumentError(&op, "body", "put body reader must not be nil")
	}

	root, release, stErr := p.holder.acquire(storage.OpPut)
	if stErr != nil {
		return storage.PutResult{}, stErr
	}
	defer release()

	staged, stageErr := root.CreateStagedPut(key, storage.OpPut)
	if stageErr != nil {
		return storage.PutResult{}, stageErr
	}
	defer staged.CleanupNow()

	buf := make([]byte, ioChunkBytes)
	var written uint64
	for {
		if stErr := checkContext(ctx, storage.OpPut); stErr != nil {
			return storage.PutResult{}, stErr
		}
		n, readErr := body.Read(buf)
		if n > 0 {
			if written > math.MaxUint64-uint64(n) {
				op := storage.OpPut
				return storage.PutResult{}, storage.NewInvalidArgumentError(&op, "content_length", "payload size overflowed u64")
			}
			nextWritten := written + uint64(n)
			if options.ContentLength != nil && nextWritten > *options.ContentLength {
				op := storage.OpPut
				return storage.PutResult{}, storage.NewInvalidArgumentError(&op, "content_length", "stream exceeded declared content_length")
			}
			if _, wErr := staged.File().Write(buf[:n]); wErr != nil {
				return storage.PutResult{}, rooted.OSErrorKey(wErr, storage.OpPut, &key)
			}
			written = nextWritten
		}
		if readErr != nil {
			if errors.Is(readErr, io.EOF) {
				break
			}
			return storage.PutResult{}, rooted.OSErrorKey(readErr, storage.OpPut, &key)
		}
	}

	if options.ContentLength != nil && written != *options.ContentLength {
		op := storage.OpPut
		return storage.PutResult{}, storage.NewInvalidArgumentError(&op, "content_length", "stream ended short of declared content_length")
	}
	if syncErr := staged.SyncTemp(key, storage.OpPut); syncErr != nil {
		return storage.PutResult{}, syncErr
	}
	if _, pubErr := staged.Publish(key, createOnly, storage.OpPut); pubErr != nil {
		return storage.PutResult{}, pubErr
	}
	if syncParentErr := staged.SyncParent(key, storage.OpPut); syncParentErr != nil {
		return storage.PutResult{}, syncParentErr
	}
	return storage.PutResult{
		Path: key,
		Size: &written,
	}, nil
}

func (p *Provider) Delete(ctx context.Context, key string) error {
	if stErr := checkContext(ctx, storage.OpDelete); stErr != nil {
		return stErr
	}
	root, release, stErr := p.holder.acquire(storage.OpDelete)
	if stErr != nil {
		return stErr
	}
	defer release()

	if delErr := root.DeleteObject(key); delErr != nil {
		return delErr
	}
	return nil
}

func (p *Provider) Copy(ctx context.Context, request storage.CopyRequest) (storage.CopyResult, error) {
	if stErr := checkContext(ctx, storage.OpCopy); stErr != nil {
		return storage.CopyResult{}, stErr
	}
	if stErr := rooted.ValidateArg(request.Source, "source", storage.OpCopy); stErr != nil {
		return storage.CopyResult{}, stErr
	}
	if stErr := rooted.ValidateArg(request.Destination, "destination", storage.OpCopy); stErr != nil {
		return storage.CopyResult{}, stErr
	}

	root, release, stErr := p.holder.acquire(storage.OpCopy)
	if stErr != nil {
		return storage.CopyResult{}, stErr
	}
	defer release()

	srcFile, _, openErr := root.OpenRead(request.Source, storage.OpCopy)
	if openErr != nil {
		return storage.CopyResult{}, openErr
	}
	staged, stageErr := root.CreateStagedPut(request.Destination, storage.OpCopy)
	if stageErr != nil {
		_ = srcFile.Close()
		return storage.CopyResult{}, stageErr
	}
	defer staged.CleanupNow()

	buf := make([]byte, ioChunkBytes)
	var copied uint64
	for {
		if stErr := checkContext(ctx, storage.OpCopy); stErr != nil {
			_ = srcFile.Close()
			return storage.CopyResult{}, stErr
		}
		n, readErr := srcFile.Read(buf)
		if n > 0 {
			if _, wErr := staged.File().Write(buf[:n]); wErr != nil {
				_ = srcFile.Close()
				return storage.CopyResult{}, rooted.OSErrorKey(wErr, storage.OpCopy, &request.Destination)
			}
			copied += uint64(n)
		}
		if readErr != nil {
			if errors.Is(readErr, io.EOF) {
				break
			}
			_ = srcFile.Close()
			return storage.CopyResult{}, rooted.OSErrorKey(readErr, storage.OpCopy, &request.Source)
		}
	}
	// Close source before atomic destination publication so self-copy and
	// Windows replacement never contend with an open reader.
	_ = srcFile.Close()

	if syncErr := staged.SyncTemp(request.Destination, storage.OpCopy); syncErr != nil {
		return storage.CopyResult{}, syncErr
	}
	if _, pubErr := staged.Publish(request.Destination, false, storage.OpCopy); pubErr != nil {
		return storage.CopyResult{}, pubErr
	}
	if syncParentErr := staged.SyncParent(request.Destination, storage.OpCopy); syncParentErr != nil {
		return storage.CopyResult{}, syncParentErr
	}
	return storage.CopyResult{
		Source:      request.Source,
		Destination: request.Destination,
		Strategy:    storage.CopyStrategyNative,
		BytesCopied: &copied,
	}, nil
}

func (p *Provider) Probe(ctx context.Context) (storage.ProbeResult, error) {
	if stErr := checkContext(ctx, storage.OpProbe); stErr != nil {
		return storage.ProbeResult{}, stErr
	}
	started := time.Now()
	root, release, stErr := p.holder.acquire(storage.OpProbe)
	if stErr != nil {
		return storage.ProbeResult{}, stErr
	}
	defer release()

	if probeErr := root.Probe(); probeErr != nil {
		return storage.ProbeResult{}, probeErr
	}
	return storage.ProbeResult{
		Provider:         storage.ProviderLocal,
		Endpoint:         nil,
		CredentialSource: storage.CredentialKindNone(),
		Scope:            storage.ProbeScopeConfiguredContainer,
		ProbeMethod:      "local:RootHandleStat",
		LatencyMs:        uint64(time.Since(started) / time.Millisecond),
		Capabilities:     p.Capabilities(),
	}, nil
}

func (p *Provider) ReadSupport() storage.ReadSupport {
	return storage.NewReadSupport(true, false, false)
}

func (p *Provider) ReadResponse(request storage.ReadRequest, control storage.OperationControl) (*storage.ReadResponse, *storage.ExtensionError) {
	key, ok := request.CurrentKey()
	if !ok {
		return nil, storage.NewExtensionError(storage.ExtErrUnsupportedReadSelection, nil)
	}
	if kind, tripped := control.Check(); tripped {
		return nil, storage.NewExtensionError(kind, nil)
	}
	if stErr := rooted.ValidateKey(key, storage.OpGet); stErr != nil {
		return nil, storage.NewExtensionError(storage.ExtErrInvalidRequest, stErr)
	}

	root, release, stErr := p.holder.acquire(storage.OpGet)
	if stErr != nil {
		return nil, storage.NewExtensionError(storage.ExtErrProvider, stErr)
	}
	defer release()

	f, meta, openErr := root.OpenRead(key, storage.OpGet)
	if openErr != nil {
		kind := storage.ExtErrProvider
		if cKind, tripped := control.Check(); tripped {
			kind = cKind
		}
		return nil, storage.NewExtensionError(kind, openErr)
	}
	if kind, tripped := control.Check(); tripped {
		_ = f.Close()
		return nil, storage.NewExtensionError(kind, nil)
	}

	size := meta.Size
	receipt := storage.SourceReceipt{
		Path:      key,
		TotalSize: &size,
	}
	metadata := storage.NewReadMetadata(
		storage.Available[*string](nil),
		storage.Available(map[string]string{}),
	)
	reader := &sanitizedFileReadCloser{f: f, key: key, op: storage.OpGet}
	return storage.NewReadResponse(reader, receipt, storage.ReadEnforcementUnguarded, metadata), nil
}

func (p *Provider) PutSupport() storage.PutSupport {
	return storage.NewPutSupport(
		storage.WriteModeSinglePart,
		true,
		rooted.SupportsCreateOnly(),
		false,
		false,
		false,
		math.MaxUint64,
	)
}

func (p *Provider) AdmitPut(key string, options storage.PutOptions, mode storage.WriteMode) (storage.PreparedPut, *storage.ExtensionError) {
	if mode != storage.WriteModeSinglePart {
		return nil, storage.NewExtensionError(storage.ExtErrUnsupportedWriteMode, nil)
	}
	if stErr := rooted.ValidateKey(key, storage.OpPut); stErr != nil {
		return nil, storage.NewExtensionError(storage.ExtErrInvalidRequest, stErr)
	}

	createOnly := false
	switch options.Precondition.Mode() {
	case storage.PreconditionModeNone:
		createOnly = false
	case storage.PreconditionModeMustNotExist:
		if !rooted.SupportsCreateOnly() {
			return nil, storage.NewExtensionError(
				storage.ExtErrUnsupportedPredicate,
				storage.NewUnsupportedCapabilityError(storage.ProviderLocal, storage.OpPut, storage.CapConditionalPut),
			)
		}
		createOnly = true
	case storage.PreconditionModeMatch:
		op := storage.OpPut
		return nil, storage.NewExtensionError(
			storage.ExtErrUnsupportedPredicate,
			storage.NewInvalidArgumentError(&op, "precondition", "local provider does not support validator-match preconditions"),
		)
	default:
		return nil, storage.NewExtensionError(storage.ExtErrUnsupportedPredicate, nil)
	}

	if options.ContentType != nil || len(options.Metadata) > 0 {
		arg := "metadata"
		if options.ContentType != nil {
			arg = "content_type"
		}
		op := storage.OpPut
		return nil, storage.NewExtensionError(
			storage.ExtErrUnsupportedMetadata,
			storage.NewInvalidArgumentError(&op, arg, "local provider does not persist object metadata"),
		)
	}

	if options.ContentLength == nil {
		op := storage.OpPut
		return nil, storage.NewExtensionError(
			storage.ExtErrLengthRequired,
			storage.NewInvalidArgumentError(&op, "content_length", "admitted local write requires an explicit content_length"),
		)
	}

	return &localPreparedPut{
		holder:         p.holder,
		key:            key,
		expectedLength: *options.ContentLength,
		createOnly:     createOnly,
		syncFault:      p.currentSyncFault(),
	}, nil
}

type localPreparedPut struct {
	used           atomic.Bool
	holder         *rootHolder
	key            string
	expectedLength uint64
	createOnly     bool
	syncFault      syncFault
}

type chunkReadResult struct {
	data []byte
	err  error
}

func readBodyChunkControlled(body io.Reader, control storage.OperationControl) ([]byte, storage.ExtensionErrorKind, bool, error) {
	if kind, tripped := control.Check(); tripped {
		return nil, kind, true, nil
	}
	waitDur := time.Until(control.Deadline())
	if waitDur <= 0 {
		return nil, storage.ExtErrDeadline, true, nil
	}

	ch := make(chan chunkReadResult, 1)
	go func() {
		buf := make([]byte, ioChunkBytes)
		n, err := body.Read(buf)
		var chunk []byte
		if n > 0 {
			chunk = buf[:n]
		}
		ch <- chunkReadResult{data: chunk, err: err}
	}()

	timer := time.NewTimer(waitDur)
	defer timer.Stop()

	select {
	case <-control.Cancellation().Done():
		return nil, storage.ExtErrCancelled, true, nil
	case <-timer.C:
		return nil, storage.ExtErrDeadline, true, nil
	case res := <-ch:
		return res.data, "", false, res.err
	}
}

func (lp *localPreparedPut) Execute(body io.Reader, control storage.OperationControl) (storage.PutResult, *storage.PutFailure) {
	if !lp.used.CompareAndSwap(false, true) {
		op := storage.OpPut
		return storage.PutResult{}, storage.NewPutFailure(
			storage.CommitNotStarted,
			storage.NewExtensionError(
				storage.ExtErrInvalidRequest,
				storage.NewInvalidArgumentError(&op, "prepared_put", "PreparedPut is single-use and has already been executed"),
			),
		)
	}
	if kind, tripped := control.Check(); tripped {
		return storage.PutResult{}, storage.NewPutFailure(
			storage.CommitNotStarted,
			storage.NewExtensionError(kind, nil),
		)
	}
	if body == nil {
		op := storage.OpPut
		return storage.PutResult{}, storage.NewPutFailure(
			storage.CommitNotStarted,
			storage.NewExtensionError(
				storage.ExtErrInvalidRequest,
				storage.NewInvalidArgumentError(&op, "body", "admitted write body must not be nil"),
			),
		)
	}

	root, release, acqErr := lp.holder.acquire(storage.OpPut)
	if acqErr != nil {
		return storage.PutResult{}, storage.NewPutFailure(
			storage.CommitNotStarted,
			storage.NewExtensionError(storage.ExtErrProvider, acqErr),
		)
	}
	defer release()

	staged, stageErr := root.CreateStagedPut(lp.key, storage.OpPut)
	if stageErr != nil {
		kind := storage.ExtErrProvider
		if cKind, tripped := control.Check(); tripped {
			kind = cKind
		}
		return storage.PutResult{}, storage.NewPutFailure(
			storage.CommitNotCommitted,
			storage.NewExtensionError(kind, stageErr),
		)
	}
	defer staged.CleanupNow()

	var written uint64
	for {
		chunk, ctrlKind, tripped, readErr := readBodyChunkControlled(body, control)
		if tripped {
			staged.CleanupNow()
			return storage.PutResult{}, storage.NewPutFailure(
				storage.CommitNotCommitted,
				storage.NewExtensionError(ctrlKind, nil),
			)
		}
		if len(chunk) > 0 {
			if written > math.MaxUint64-uint64(len(chunk)) {
				staged.CleanupNow()
				op := storage.OpPut
				return storage.PutResult{}, storage.NewPutFailure(
					storage.CommitNotCommitted,
					storage.NewExtensionError(
						storage.ExtErrInvalidRequest,
						storage.NewInvalidArgumentError(&op, "content_length", "stream overflowed u64"),
					),
				)
			}
			nextWritten := written + uint64(len(chunk))
			if nextWritten > lp.expectedLength {
				staged.CleanupNow()
				op := storage.OpPut
				return storage.PutResult{}, storage.NewPutFailure(
					storage.CommitNotCommitted,
					storage.NewExtensionError(
						storage.ExtErrInvalidRequest,
						storage.NewInvalidArgumentError(&op, "content_length", "stream exceeded admitted content_length"),
					),
				)
			}
			if _, wErr := staged.File().Write(chunk); wErr != nil {
				staged.CleanupNow()
				kind := storage.ExtErrProvider
				if cKind, tripped := control.Check(); tripped {
					kind = cKind
				}
				return storage.PutResult{}, storage.NewPutFailure(
					storage.CommitNotCommitted,
					storage.NewExtensionError(kind, rooted.OSErrorKey(wErr, storage.OpPut, &lp.key)),
				)
			}
			written = nextWritten
		}
		if readErr != nil {
			if errors.Is(readErr, io.EOF) {
				break
			}
			staged.CleanupNow()
			kind := storage.ExtErrProvider
			if cKind, tripped := control.Check(); tripped {
				kind = cKind
			}
			return storage.PutResult{}, storage.NewPutFailure(
				storage.CommitNotCommitted,
				storage.NewExtensionError(kind, rooted.OSErrorKey(readErr, storage.OpPut, &lp.key)),
			)
		}
	}

	if written != lp.expectedLength {
		staged.CleanupNow()
		op := storage.OpPut
		return storage.PutResult{}, storage.NewPutFailure(
			storage.CommitNotCommitted,
			storage.NewExtensionError(
				storage.ExtErrInvalidRequest,
				storage.NewInvalidArgumentError(&op, "content_length", "stream ended short of admitted content_length"),
			),
		)
	}

	if kind, tripped := control.Check(); tripped {
		staged.CleanupNow()
		return storage.PutResult{}, storage.NewPutFailure(
			storage.CommitNotCommitted,
			storage.NewExtensionError(kind, nil),
		)
	}

	if lp.syncFault == syncFaultBeforePublish {
		staged.CleanupNow()
		op := storage.OpPut
		return storage.PutResult{}, storage.NewPutFailure(
			storage.CommitNotCommitted,
			storage.NewExtensionError(
				storage.ExtErrProvider,
				storage.NewIOError(&op, errors.New("injected pre-publish sync failure")),
			),
		)
	}

	if syncErr := staged.SyncTemp(lp.key, storage.OpPut); syncErr != nil {
		staged.CleanupNow()
		kind := storage.ExtErrProvider
		if cKind, tripped := control.Check(); tripped {
			kind = cKind
		}
		return storage.PutResult{}, storage.NewPutFailure(
			storage.CommitNotCommitted,
			storage.NewExtensionError(kind, syncErr),
		)
	}

	if kind, tripped := control.Check(); tripped {
		staged.CleanupNow()
		return storage.PutResult{}, storage.NewPutFailure(
			storage.CommitNotCommitted,
			storage.NewExtensionError(kind, nil),
		)
	}

	if commit, pubErr := staged.Publish(lp.key, lp.createOnly, storage.OpPut); pubErr != nil {
		return storage.PutResult{}, storage.NewPutFailure(
			commit,
			storage.NewExtensionError(storage.ExtErrProvider, pubErr),
		)
	}

	// Publication succeeded atomically: any subsequent failure or control expiry
	// MUST report CommitCommitted and never delete the published destination.
	switch lp.syncFault {
	case syncFaultAfterPublish:
		op := storage.OpPut
		return storage.PutResult{}, storage.NewPutFailure(
			storage.CommitCommitted,
			storage.NewExtensionError(
				storage.ExtErrProvider,
				storage.NewIOError(&op, errors.New("injected post-publish parent sync failure")),
			),
		)
	case syncFaultCancelAfterPublish:
		control.Cancellation().Cancel()
	}

	if syncParentErr := staged.SyncParent(lp.key, storage.OpPut); syncParentErr != nil {
		return storage.PutResult{}, storage.NewPutFailure(
			storage.CommitCommitted,
			storage.NewExtensionError(storage.ExtErrProvider, syncParentErr),
		)
	}

	if kind, tripped := control.Check(); tripped {
		return storage.PutResult{}, storage.NewPutFailure(
			storage.CommitCommitted,
			storage.NewExtensionError(kind, nil),
		)
	}

	return storage.PutResult{
		Path: lp.key,
		Size: &written,
	}, nil
}

func validatePutOptions(options storage.PutOptions) (bool, *storage.StorageError) {
	op := storage.OpPut
	if options.ContentType != nil {
		return false, storage.NewInvalidArgumentError(&op, "content_type", "local provider does not persist content_type")
	}
	if len(options.Metadata) > 0 {
		return false, storage.NewInvalidArgumentError(&op, "metadata", "local provider does not persist user metadata")
	}
	switch options.Precondition.Mode() {
	case storage.PreconditionModeNone:
		return false, nil
	case storage.PreconditionModeMustNotExist:
		if !rooted.SupportsCreateOnly() {
			return false, storage.NewUnsupportedCapabilityError(storage.ProviderLocal, storage.OpPut, storage.CapConditionalPut)
		}
		return true, nil
	case storage.PreconditionModeMatch:
		return false, storage.NewInvalidArgumentError(&op, "precondition", "local provider does not support validator-match preconditions")
	default:
		return false, storage.NewInvalidArgumentError(&op, "precondition", "unsupported put precondition")
	}
}

type sanitizedFileReadCloser struct {
	f   *os.File
	key string
	op  storage.StorageOperation
}

func (r *sanitizedFileReadCloser) Read(p []byte) (int, error) {
	n, err := r.f.Read(p)
	if err != nil && !errors.Is(err, io.EOF) {
		return n, rooted.OSErrorKey(err, r.op, &r.key)
	}
	return n, err
}

func (r *sanitizedFileReadCloser) Close() error {
	if err := r.f.Close(); err != nil {
		return rooted.OSErrorKey(err, r.op, &r.key)
	}
	return nil
}

type boundedFileReadCloser struct {
	f         *os.File
	remaining uint64
	key       string
	op        storage.StorageOperation
}

func (r *boundedFileReadCloser) Read(p []byte) (int, error) {
	if r.remaining == 0 {
		return 0, io.EOF
	}
	if uint64(len(p)) > r.remaining {
		p = p[:r.remaining]
	}
	n, err := r.f.Read(p)
	r.remaining -= uint64(n)
	if err != nil && !errors.Is(err, io.EOF) {
		return n, rooted.OSErrorKey(err, r.op, &r.key)
	}
	return n, err
}

func (r *boundedFileReadCloser) Close() error {
	if err := r.f.Close(); err != nil {
		return rooted.OSErrorKey(err, r.op, &r.key)
	}
	return nil
}
