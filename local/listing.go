// SPDX-License-Identifier: MIT OR Apache-2.0

package local

import (
	"context"
	"slices"
	"strings"
	"sync/atomic"
	"time"
	"unicode/utf8"

	"github.com/3leaps/storageprims/internal/rooted"
	"github.com/3leaps/storageprims/storage"
)

const (
	defaultMaxKeys      uint32 = 1000
	maxLocalKeys        uint32 = 1000
	defaultEntryBudget  uint64 = 100_000
	defaultListDeadline        = 10 * time.Second
)

var testPostResolveDelayMs atomic.Int64

func durationMillisUint64(d time.Duration) uint64 {
	ms := d.Milliseconds()
	if ms <= 0 {
		return 0
	}
	return uint64(ms)
}

type listLimits struct {
	maxEntries  uint64
	maxDuration time.Duration
}

func defaultListLimits() listLimits {
	return listLimits{
		maxEntries:  defaultEntryBudget,
		maxDuration: defaultListDeadline,
	}
}

type listStats struct {
	examined  uint64
	peakSlots int
}

type ledger struct {
	ctx      context.Context
	started  time.Time
	limits   listLimits
	examined uint64
}

func newLedger(ctx context.Context, limits listLimits) *ledger {
	return &ledger{
		ctx:     ctx,
		started: time.Now(),
		limits:  limits,
	}
}

func (l *ledger) CheckDeadline() error {
	if l.ctx != nil {
		if err := l.ctx.Err(); err != nil {
			op := storage.OpList
			return storage.NewIOError(&op, err)
		}
	}
	elapsed := time.Since(l.started)
	if elapsed > l.limits.maxDuration {
		configuredMs := durationMillisUint64(l.limits.maxDuration)
		consumedMs := max(durationMillisUint64(elapsed), configuredMs+1)
		prov := storage.ProviderLocal
		dim := storage.LimitDeadline
		return storage.NewInspectionError(
			&prov,
			storage.OpList,
			storage.InspectionLimitExceeded,
			&dim,
			configuredMs,
			consumedMs,
		)
	}
	return nil
}

func (l *ledger) ChargeEntry() error {
	l.examined++
	if l.examined > l.limits.maxEntries {
		prov := storage.ProviderLocal
		dim := storage.LimitEntries
		return storage.NewInspectionError(
			&prov,
			storage.OpList,
			storage.InspectionLimitExceeded,
			&dim,
			l.limits.maxEntries,
			l.examined,
		)
	}
	return l.CheckDeadline()
}

type windowEntry struct {
	label string
	isDir bool
}

type scanFrame struct {
	compLenBefore int
	pathLenBefore int
	lastLabel     string
	needRescan    bool
}

func resolveMaxKeys(maxKeys *uint32) (uint32, int, *storage.StorageError) {
	if maxKeys == nil || *maxKeys == 0 {
		return defaultMaxKeys, int(defaultMaxKeys), nil
	}
	if *maxKeys <= maxLocalKeys {
		return *maxKeys, int(*maxKeys), nil
	}
	op := storage.OpList
	return 0, 0, storage.NewInvalidArgumentError(&op, "max_keys", "local listing max_keys must be 0 or within 1..=1000")
}

func listingOtherError(detail string) *storage.StorageError {
	prov := storage.ProviderLocal
	op := storage.OpList
	return storage.NewOtherError(&prov, &op, detail, nil)
}

func listFlat(
	ctx context.Context,
	root *rooted.Root,
	options storage.ListOptions,
	limits listLimits,
) (storage.ListResult, listStats, error) {
	ldg := newLedger(ctx, limits)
	kU32, k, stErr := resolveMaxKeys(options.MaxKeys)
	if stErr != nil {
		return storage.ListResult{}, listStats{}, stErr
	}
	rawPrefix := ""
	if options.Prefix != nil {
		rawPrefix = *options.Prefix
	}
	parsed, pErr := rooted.ParseListPrefix(options.Prefix)
	if pErr != nil {
		return storage.ListResult{}, listStats{}, pErr
	}

	after := ""
	if options.ContinuationToken != nil {
		cursor, decErr := decodeToken(
			*options.ContinuationToken,
			root.ID(),
			tokenModeFlat,
			rawPrefix,
			"",
			kU32,
		)
		if decErr != nil {
			return storage.ListResult{}, listStats{}, decErr
		}
		if !utf8.ValidString(cursor) || rooted.ValidateKey(cursor, storage.OpList) != nil || !strings.HasPrefix(cursor, rawPrefix) {
			return storage.ListResult{}, listStats{}, invalidContinuationTokenError()
		}
		after = cursor
	}

	if err := ldg.CheckDeadline(); err != nil {
		return storage.ListResult{}, listStats{}, err
	}
	baseKind, baseDir, resErr := root.ResolveListBase(parsed.DirComponents, ldg)
	if resErr != nil {
		return storage.ListResult{}, listStats{}, resErr
	}
	if delayMs := testPostResolveDelayMs.Load(); delayMs > 0 {
		time.Sleep(time.Duration(delayMs) * time.Millisecond)
	}
	if err := ldg.CheckDeadline(); err != nil {
		if baseDir != nil {
			_ = baseDir.Close()
		}
		return storage.ListResult{}, listStats{}, err
	}
	if baseKind == rooted.BaseDirEmpty || baseDir == nil {
		return storage.ListResult{
			Objects:     []storage.ObjectSummary{},
			IsTruncated: false,
		}, listStats{examined: ldg.examined}, nil
	}
	defer func() { _ = baseDir.Close() }()

	output := make([]storage.ObjectSummary, 0, k+1)
	peakSlots := 0
	var branchComponents []string
	branchPath := parsed.BasePath
	frames := []scanFrame{
		{
			compLenBefore: 0,
			pathLenBefore: len(branchPath),
			lastLabel:     "",
			needRescan:    true,
		},
	}

	for len(frames) > 0 {
		top := &frames[len(frames)-1]
		if !top.needRescan || len(output) >= k+1 {
			popped := frames[len(frames)-1]
			frames = frames[:len(frames)-1]
			branchComponents = branchComponents[:popped.compLenBefore]
			branchPath = branchPath[:popped.pathLenBefore]
			continue
		}

		if err := ldg.CheckDeadline(); err != nil {
			return storage.ListResult{}, listStats{}, err
		}
		activeDir, reopenErr := baseDir.ReopenBranch(branchComponents)
		if reopenErr != nil {
			return storage.ListResult{}, listStats{}, reopenErr
		}
		if activeDir == nil {
			popped := frames[len(frames)-1]
			frames = frames[:len(frames)-1]
			branchComponents = branchComponents[:popped.compLenBefore]
			branchPath = branchPath[:popped.pathLenBefore]
			continue
		}

		capacity := (k + 1) - len(output)
		lastLabelSnapshot := frames[len(frames)-1].lastLabel
		window := make([]windowEntry, 0, capacity)
		later := false

		scanner, scanOpenErr := activeDir.OpenScanner()
		if scanOpenErr != nil {
			_ = activeDir.Close()
			return storage.ListResult{}, listStats{}, scanOpenErr
		}
		for {
			entry, nextErr := scanner.NextEntry()
			if nextErr != nil {
				_ = scanner.Close()
				_ = activeDir.Close()
				return storage.ListResult{}, listStats{}, nextErr
			}
			if entry == nil {
				break
			}
			if err := ldg.ChargeEntry(); err != nil {
				_ = scanner.Close()
				_ = activeDir.Close()
				return storage.ListResult{}, listStats{}, err
			}

			var label string
			var isDir bool
			switch entry.Kind {
			case rooted.ScanExcluded:
				continue
			case rooted.ScanUnsupported:
				_ = scanner.Close()
				_ = activeDir.Close()
				return storage.ListResult{}, listStats{}, listingOtherError(entry.Reason)
			case rooted.ScanFile:
				if len(branchPath)+len(entry.Name) > rooted.MaxKeyBytes {
					_ = scanner.Close()
					_ = activeDir.Close()
					return storage.ListResult{}, listStats{}, listingOtherError("object key exceeds 1024 UTF-8 bytes during listing")
				}
				label = entry.Name
				isDir = false
			case rooted.ScanDirectory:
				if len(branchPath)+len(entry.Name)+1 > rooted.MaxKeyBytes {
					_ = scanner.Close()
					_ = activeDir.Close()
					return storage.ListResult{}, listStats{}, listingOtherError("directory prefix exceeds 1024 UTF-8 bytes during listing")
				}
				label = entry.Name + "/"
				isDir = true
			}

			if label <= lastLabelSnapshot {
				continue
			}
			fullKeyOrPrefix := branchPath + label
			relevant := strings.HasPrefix(fullKeyOrPrefix, rawPrefix) ||
				(isDir && strings.HasPrefix(rawPrefix, fullKeyOrPrefix))
			if !relevant {
				continue
			}
			resumable := after == "" ||
				fullKeyOrPrefix > after ||
				(isDir && strings.HasPrefix(after, fullKeyOrPrefix))
			if !resumable {
				continue
			}

			if len(window) == capacity {
				later = true
				if label >= window[len(window)-1].label {
					continue
				}
				window = window[:len(window)-1]
			}
			insertAt, _ := slices.BinarySearchFunc(window, label, func(item windowEntry, target string) int {
				return strings.Compare(item.label, target)
			})
			window = slices.Insert(window, insertAt, windowEntry{label: label, isDir: isDir})
			peakSlots = max(peakSlots, len(output)+len(window))
		}
		_ = scanner.Close()

		if len(window) == 0 {
			_ = activeDir.Close()
			frames[len(frames)-1].needRescan = false
			continue
		}

		childDescent := ""
		for len(window) > 0 {
			if err := ldg.CheckDeadline(); err != nil {
				_ = activeDir.Close()
				return storage.ListResult{}, listStats{}, err
			}
			item := window[0]
			window = window[1:]
			frames[len(frames)-1].lastLabel = item.label
			if item.isDir {
				moreSiblings := later || len(window) > 0
				frames[len(frames)-1].needRescan = moreSiblings
				childDescent = item.label
				break
			}

			cand, statErr := activeDir.StatCandidateFile(item.label)
			if statErr != nil {
				_ = activeDir.Close()
				return storage.ListResult{}, listStats{}, statErr
			}
			switch cand.Kind {
			case rooted.StatMissing:
				continue
			case rooted.StatNotRegular:
				_ = activeDir.Close()
				return storage.ListResult{}, listStats{}, listingOtherError("directory entry changed to non-regular type during listing")
			case rooted.StatFile:
				output = append(output, storage.ObjectSummary{
					Path:         branchPath + item.label,
					Size:         cand.Size,
					LastModified: cand.LastModified,
				})
				peakSlots = max(peakSlots, len(output)+len(window))
			}
			if len(output) == k+1 {
				break
			}
		}
		_ = activeDir.Close()

		if childDescent != "" {
			compLenBefore := len(branchComponents)
			pathLenBefore := len(branchPath)
			dirName := strings.TrimSuffix(childDescent, "/")
			branchComponents = append(branchComponents, dirName)
			branchPath += childDescent
			frames = append(frames, scanFrame{
				compLenBefore: compLenBefore,
				pathLenBefore: pathLenBefore,
				lastLabel:     "",
				needRescan:    true,
			})
		} else {
			frames[len(frames)-1].needRescan = later && len(output) < k+1
		}
	}

	if err := ldg.CheckDeadline(); err != nil {
		return storage.ListResult{}, listStats{}, err
	}
	isTruncated := len(output) > k
	if isTruncated {
		output = output[:k]
	}
	var contToken *string
	if isTruncated {
		cursorKey := output[len(output)-1].Path
		tok, encErr := encodeToken(root.ID(), tokenModeFlat, rawPrefix, "", kU32, cursorKey)
		if encErr != nil {
			return storage.ListResult{}, listStats{}, encErr
		}
		contToken = &tok
	}
	return storage.ListResult{
		Objects:           output,
		ContinuationToken: contToken,
		IsTruncated:       isTruncated,
	}, listStats{examined: ldg.examined, peakSlots: peakSlots}, nil
}

type delimitedItem struct {
	isPrefix bool
	obj      storage.ObjectSummary
	prefix   string
}

func (d delimitedItem) cursorKey() string {
	if d.isPrefix {
		return d.prefix
	}
	return d.obj.Path
}

func listDelimited(
	ctx context.Context,
	root *rooted.Root,
	request storage.DelimiterListRequest,
	limits listLimits,
) (storage.DelimiterListResult, listStats, error) {
	ldg := newLedger(ctx, limits)
	if request.Delimiter != "/" {
		op := storage.OpList
		return storage.DelimiterListResult{}, listStats{}, storage.NewInvalidArgumentError(
			&op,
			"delimiter",
			"local delimiter listing supports only '/'",
		)
	}
	kU32, k, stErr := resolveMaxKeys(request.MaxKeys)
	if stErr != nil {
		return storage.DelimiterListResult{}, listStats{}, stErr
	}
	rawPrefix := ""
	if request.Prefix != nil {
		rawPrefix = *request.Prefix
	}
	parsed, pErr := rooted.ParseListPrefix(request.Prefix)
	if pErr != nil {
		return storage.DelimiterListResult{}, listStats{}, pErr
	}

	afterLabel := ""
	if request.ContinuationToken != nil {
		cursor, decErr := decodeToken(
			*request.ContinuationToken,
			root.ID(),
			tokenModeDelimitedSlash,
			rawPrefix,
			"/",
			kU32,
		)
		if decErr != nil {
			return storage.DelimiterListResult{}, listStats{}, decErr
		}
		if vErr := validateDelimitedCursor(cursor, rawPrefix, parsed.BasePath); vErr != nil {
			return storage.DelimiterListResult{}, listStats{}, vErr
		}
		afterLabel = cursor[len(parsed.BasePath):]
	}

	if err := ldg.CheckDeadline(); err != nil {
		return storage.DelimiterListResult{}, listStats{}, err
	}
	baseKind, baseDir, resErr := root.ResolveListBase(parsed.DirComponents, ldg)
	if resErr != nil {
		return storage.DelimiterListResult{}, listStats{}, resErr
	}
	if delayMs := testPostResolveDelayMs.Load(); delayMs > 0 {
		time.Sleep(time.Duration(delayMs) * time.Millisecond)
	}
	if err := ldg.CheckDeadline(); err != nil {
		if baseDir != nil {
			_ = baseDir.Close()
		}
		return storage.DelimiterListResult{}, listStats{}, err
	}
	if baseKind == rooted.BaseDirEmpty || baseDir == nil {
		return storage.DelimiterListResult{
			Objects:        []storage.ObjectSummary{},
			CommonPrefixes: []string{},
			IsTruncated:    false,
		}, listStats{examined: ldg.examined}, nil
	}
	defer func() { _ = baseDir.Close() }()

	emitted := make([]delimitedItem, 0, k+1)
	peakSlots := 0
	lastLabel := afterLabel

	for len(emitted) < k+1 {
		if err := ldg.CheckDeadline(); err != nil {
			return storage.DelimiterListResult{}, listStats{}, err
		}
		capacity := (k + 1) - len(emitted)
		window := make([]windowEntry, 0, capacity)
		later := false

		scanner, scanOpenErr := baseDir.OpenScanner()
		if scanOpenErr != nil {
			return storage.DelimiterListResult{}, listStats{}, scanOpenErr
		}
		for {
			entry, nextErr := scanner.NextEntry()
			if nextErr != nil {
				_ = scanner.Close()
				return storage.DelimiterListResult{}, listStats{}, nextErr
			}
			if entry == nil {
				break
			}
			if err := ldg.ChargeEntry(); err != nil {
				_ = scanner.Close()
				return storage.DelimiterListResult{}, listStats{}, err
			}

			var label string
			var isDir bool
			switch entry.Kind {
			case rooted.ScanExcluded:
				continue
			case rooted.ScanUnsupported:
				_ = scanner.Close()
				return storage.DelimiterListResult{}, listStats{}, listingOtherError(entry.Reason)
			case rooted.ScanFile:
				if len(parsed.BasePath)+len(entry.Name) > rooted.MaxKeyBytes {
					_ = scanner.Close()
					return storage.DelimiterListResult{}, listStats{}, listingOtherError("object key exceeds 1024 UTF-8 bytes during delimiter listing")
				}
				label = entry.Name
				isDir = false
			case rooted.ScanDirectory:
				if len(parsed.BasePath)+len(entry.Name)+1 > rooted.MaxKeyBytes {
					_ = scanner.Close()
					return storage.DelimiterListResult{}, listStats{}, listingOtherError("common prefix exceeds 1024 UTF-8 bytes during delimiter listing")
				}
				label = entry.Name + "/"
				isDir = true
			}

			if label <= lastLabel || !strings.HasPrefix(label, parsed.Partial) {
				continue
			}

			if len(window) == capacity {
				later = true
				if label >= window[len(window)-1].label {
					continue
				}
				window = window[:len(window)-1]
			}
			insertAt, _ := slices.BinarySearchFunc(window, label, func(item windowEntry, target string) int {
				return strings.Compare(item.label, target)
			})
			window = slices.Insert(window, insertAt, windowEntry{label: label, isDir: isDir})
			peakSlots = max(peakSlots, len(emitted)+len(window))
		}
		_ = scanner.Close()

		if len(window) == 0 {
			break
		}

		for len(window) > 0 {
			if err := ldg.CheckDeadline(); err != nil {
				return storage.DelimiterListResult{}, listStats{}, err
			}
			item := window[0]
			window = window[1:]
			lastLabel = item.label
			if item.isDir {
				emitted = append(emitted, delimitedItem{
					isPrefix: true,
					prefix:   parsed.BasePath + item.label,
				})
				peakSlots = max(peakSlots, len(emitted)+len(window))
			} else {
				cand, statErr := baseDir.StatCandidateFile(item.label)
				if statErr != nil {
					return storage.DelimiterListResult{}, listStats{}, statErr
				}
				switch cand.Kind {
				case rooted.StatMissing:
					continue
				case rooted.StatNotRegular:
					return storage.DelimiterListResult{}, listStats{}, listingOtherError("directory entry changed to non-regular type during delimiter listing")
				case rooted.StatFile:
					emitted = append(emitted, delimitedItem{
						obj: storage.ObjectSummary{
							Path:         parsed.BasePath + item.label,
							Size:         cand.Size,
							LastModified: cand.LastModified,
						},
					})
					peakSlots = max(peakSlots, len(emitted)+len(window))
				}
			}
			if len(emitted) == k+1 {
				break
			}
		}

		if !later {
			break
		}
	}

	if err := ldg.CheckDeadline(); err != nil {
		return storage.DelimiterListResult{}, listStats{}, err
	}
	isTruncated := len(emitted) > k
	if isTruncated {
		emitted = emitted[:k]
	}
	var contToken *string
	if isTruncated {
		cursor := emitted[len(emitted)-1].cursorKey()
		tok, encErr := encodeToken(root.ID(), tokenModeDelimitedSlash, rawPrefix, "/", kU32, cursor)
		if encErr != nil {
			return storage.DelimiterListResult{}, listStats{}, encErr
		}
		contToken = &tok
	}

	objects := make([]storage.ObjectSummary, 0, len(emitted))
	commonPrefixes := make([]string, 0, len(emitted))
	for _, item := range emitted {
		if item.isPrefix {
			commonPrefixes = append(commonPrefixes, item.prefix)
		} else {
			objects = append(objects, item.obj)
		}
	}
	return storage.DelimiterListResult{
		Objects:           objects,
		CommonPrefixes:    commonPrefixes,
		ContinuationToken: contToken,
		IsTruncated:       isTruncated,
	}, listStats{examined: ldg.examined, peakSlots: peakSlots}, nil
}

func validateDelimitedCursor(cursor, rawPrefix, basePath string) *storage.StorageError {
	if cursor == "" ||
		len(cursor) > rooted.MaxKeyBytes ||
		!utf8.ValidString(cursor) ||
		!strings.HasPrefix(cursor, rawPrefix) ||
		!strings.HasPrefix(cursor, basePath) {
		return invalidContinuationTokenError()
	}
	tail := cursor[len(basePath):]
	if dirName, hasSlash := strings.CutSuffix(tail, "/"); hasSlash {
		if !rooted.IsRepresentableSegment(dirName) || rooted.IsReservedSegment(dirName) {
			return invalidContinuationTokenError()
		}
		return nil
	}
	if strings.IndexByte(tail, '/') >= 0 || rooted.ValidateKey(cursor, storage.OpList) != nil {
		return invalidContinuationTokenError()
	}
	return nil
}
