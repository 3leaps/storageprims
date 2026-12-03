// SPDX-License-Identifier: MIT OR Apache-2.0

package rooted

import (
	"crypto/rand"
	"encoding/hex"
	"errors"
	"fmt"
	"runtime"
	"strconv"
	"strings"
	"sync/atomic"

	"github.com/3leaps/storageprims/storage"
)

var nextTempSeq atomic.Uint64

// ParsedPrefix splits a validated literal list prefix into complete directory
// components before the final '/' and the trailing partial segment.
type ParsedPrefix struct {
	DirComponents []string
	BasePath      string
	Partial       string
}

// ValidateKey checks that key is a representable non-reserved root-relative
// UTF-8 key of 1..=1024 bytes.
func ValidateKey(key string, op storage.StorageOperation) *storage.StorageError {
	return ValidateArg(key, "key", op)
}

// ValidateArg checks that key is valid under the specified argument name.
func ValidateArg(key, argument string, op storage.StorageOperation) *storage.StorageError {
	if key == "" ||
		len(key) > MaxKeyBytes ||
		strings.HasPrefix(key, "/") ||
		strings.IndexByte(key, 0) >= 0 {
		return invalidKeyError(argument, op)
	}
	isWin := runtime.GOOS == "windows"
	for part := range strings.SplitSeq(key, "/") {
		if part == "" ||
			part == "." ||
			part == ".." ||
			IsReservedSegment(part) ||
			(isWin && WindowsInvalid(part)) {
			return invalidKeyError(argument, op)
		}
	}
	return nil
}

func invalidKeyError(argument string, op storage.StorageOperation) *storage.StorageError {
	return storage.NewInvalidArgumentError(
		&op,
		argument,
		"requires a representable non-reserved root-relative key of 1..=1024 UTF-8 bytes",
	)
}

// IsReservedSegment reports whether part falls inside the provider-reserved
// `.storageprims-tmp` namespace under supported native volume name equality
// (ASCII and Unicode simple case folding plus trailing dot/space trimming).
func IsReservedSegment(part string) bool {
	trimmed := strings.TrimRight(part, ". ")
	idx := 0
	for _, want := range ReservedTempPrefix {
		if idx >= len(trimmed) {
			return false
		}
		var r rune
		var width int
		if trimmed[idx] < 0x80 {
			r = rune(trimmed[idx])
			width = 1
		} else {
			for _, decoded := range trimmed[idx:] {
				r = decoded
				width = len(string(decoded))
				break
			}
		}
		if foldNativeRune(r) != want {
			return false
		}
		idx += width
	}
	return true
}

func foldNativeRune(r rune) rune {
	switch {
	case r >= 'A' && r <= 'Z':
		return r + ('a' - 'A')
	case r == '\u017f': // Latin small letter long s (APFS / Unicode simple fold)
		return 's'
	case r == '\u212a': // Kelvin sign (Unicode simple fold)
		return 'k'
	case r == '\u0130' || r == '\u0131': // Dotted / dotless I
		return 'i'
	default:
		return r
	}
}

// IsRepresentableSegment reports whether a native directory entry segment is
// representable on the active OS.
func IsRepresentableSegment(part string) bool {
	if part == "" || part == "." || part == ".." ||
		strings.IndexByte(part, 0) >= 0 ||
		strings.IndexByte(part, '/') >= 0 {
		return false
	}
	if runtime.GOOS == "windows" && WindowsInvalid(part) {
		return false
	}
	return true
}

// ParseListPrefix validates and decomposes an optional list prefix.
func ParseListPrefix(prefix *string) (ParsedPrefix, *storage.StorageError) {
	raw := ""
	if prefix != nil {
		raw = *prefix
	}
	if raw == "" {
		return ParsedPrefix{}, nil
	}
	if len(raw) > MaxKeyBytes || strings.IndexByte(raw, 0) >= 0 || strings.HasPrefix(raw, "/") {
		return ParsedPrefix{}, invalidPrefixError()
	}
	isWin := runtime.GOOS == "windows"
	if lastSlash := strings.LastIndexByte(raw, '/'); lastSlash >= 0 {
		dirChain := raw[:lastSlash]
		partial := raw[lastSlash+1:]
		if dirChain == "" {
			return ParsedPrefix{}, invalidPrefixError()
		}
		comps := strings.Split(dirChain, "/")
		for _, comp := range comps {
			if comp == "" ||
				comp == "." ||
				comp == ".." ||
				IsReservedSegment(comp) ||
				(isWin && WindowsInvalid(comp)) {
				return ParsedPrefix{}, invalidPrefixError()
			}
		}
		if isWin && partial != "" && hasWindowsForbiddenChars(partial) {
			return ParsedPrefix{}, invalidPrefixError()
		}
		return ParsedPrefix{
			DirComponents: comps,
			BasePath:      dirChain + "/",
			Partial:       partial,
		}, nil
	}
	if isWin && hasWindowsForbiddenChars(raw) {
		return ParsedPrefix{}, invalidPrefixError()
	}
	return ParsedPrefix{
		BasePath: "",
		Partial:  raw,
	}, nil
}

func invalidPrefixError() *storage.StorageError {
	op := storage.OpList
	return storage.NewInvalidArgumentError(
		&op,
		"prefix",
		"list prefix must be a valid root-relative literal prefix of at most 1024 UTF-8 bytes",
	)
}

// GenerateTempName returns an unpredictable `.storageprims-tmp-<rand>-<seq>`
// staging filename.
func GenerateTempName(op storage.StorageOperation) (string, *storage.StorageError) {
	var random [16]byte
	if _, err := rand.Read(random[:]); err != nil {
		return "", storage.NewIOError(&op, errors.New("system random source unavailable"))
	}
	seq := nextTempSeq.Add(1) - 1
	var b strings.Builder
	b.Grow(len(ReservedTempPrefix) + 1 + 32 + 1 + 16)
	b.WriteString(ReservedTempPrefix)
	b.WriteByte('-')
	b.WriteString(hex.EncodeToString(random[:]))
	b.WriteByte('-')
	b.WriteString(strconv.FormatUint(seq, 16))
	return b.String(), nil
}

// FormatRFC3339UTC formats unixSecs as `YYYY-MM-DDTHH:MM:SSZ` for years 0000..9999.
func FormatRFC3339UTC(unixSecs int64, _ uint32) *string {
	if unixSecs < -62_167_219_200 || unixSecs > 253_402_300_799 {
		return nil
	}
	days := divEuclid(unixSecs, 86_400)
	secsOfDay := remEuclid(unixSecs, 86_400)
	hour := secsOfDay / 3_600
	minute := (secsOfDay % 3_600) / 60
	second := secsOfDay % 60

	z := days + 719_468
	var era int64
	if z >= 0 {
		era = z / 146_097
	} else {
		era = (z - 146_096) / 146_097
	}
	doe := z - era*146_097
	yoe := (doe - doe/1_460 + doe/36_524 - doe/146_096) / 365
	year := yoe + era*400
	doy := doe - (365*yoe + yoe/4 - yoe/100)
	mp := (5*doy + 2) / 153
	day := doy - (153*mp+2)/5 + 1
	var month int64
	if mp < 10 {
		month = mp + 3
	} else {
		month = mp - 9
	}
	if month <= 2 {
		year++
	}
	if year < 0 || year > 9999 {
		return nil
	}
	formatted := fmt.Sprintf("%04d-%02d-%02dT%02d:%02d:%02dZ", year, month, day, hour, minute, second)
	return &formatted
}

// FormatWindowsFiletime converts a 100ns Win32 FILETIME since 1601-01-01 UTC
// into an RFC3339 UTC timestamp string.
func FormatWindowsFiletime(filetime100ns int64) *string {
	const epochDiff100ns int64 = 116_444_736_000_000_000
	if filetime100ns <= 0 {
		return nil
	}
	unix100ns := filetime100ns - epochDiff100ns
	unixSecs := divEuclid(unix100ns, 10_000_000)
	rem := remEuclid(unix100ns, 10_000_000) * 100
	if rem < 0 || rem >= 1_000_000_000 {
		return nil
	}
	nanos := uint32(rem)
	return FormatRFC3339UTC(unixSecs, nanos)
}

func divEuclid(a, b int64) int64 {
	q := a / b
	r := a % b
	if r < 0 {
		q--
	}
	return q
}

func remEuclid(a, b int64) int64 {
	r := a % b
	if r < 0 {
		r += b
	}
	return r
}

func hasWindowsForbiddenChars(s string) bool {
	for _, r := range s {
		if r < ' ' || strings.ContainsRune(`\:<>|?*"`, r) {
			return true
		}
	}
	return false
}

// WindowsInvalid reports whether a path segment violates Windows filename or
// reserved DOS device-name rules (DDR-0012).
func WindowsInvalid(part string) bool {
	if strings.HasSuffix(part, ".") || strings.HasSuffix(part, " ") || hasWindowsForbiddenChars(part) {
		return true
	}
	base, _, _ := strings.Cut(part, ".")
	base = strings.ToUpper(strings.TrimRight(base, " "))
	switch base {
	case "CON", "PRN", "AUX", "NUL", "CONIN$", "CONOUT$":
		return true
	}
	for _, pfx := range []string{"COM", "LPT"} {
		if suffix, ok := strings.CutPrefix(base, pfx); ok {
			switch suffix {
			case "1", "2", "3", "4", "5", "6", "7", "8", "9", "¹", "²", "³":
				return true
			}
		}
	}
	return false
}
