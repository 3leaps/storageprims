// SPDX-License-Identifier: MIT OR Apache-2.0

package local

import (
	"crypto/rand"
	"crypto/subtle"
	"encoding/binary"
	"encoding/hex"
	"errors"
	"sync"

	"github.com/3leaps/storageprims/internal/rooted"
	"github.com/3leaps/storageprims/storage"
)

const (
	tokenVersionV1          byte = 1
	tokenModeFlat           byte = 1
	tokenModeDelimitedSlash byte = 2
	maxTokenBytes                = 8192
)

var (
	secretOnce  sync.Once
	secretBytes [32]byte
	secretErr   error
)

func processTokenSecret() ([32]byte, *storage.StorageError) {
	secretOnce.Do(func() {
		if _, err := rand.Read(secretBytes[:]); err != nil {
			secretErr = err
		}
	})
	if secretErr != nil {
		op := storage.OpList
		return [32]byte{}, storage.NewIOError(&op, errors.New("system random source unavailable"))
	}
	return secretBytes, nil
}

func invalidContinuationTokenError() *storage.StorageError {
	op := storage.OpList
	return storage.NewInvalidArgumentError(
		&op,
		"continuation_token",
		"invalid, tampered, or out-of-scope continuation token",
	)
}

func encodeToken(
	rootID rooted.RootID,
	mode byte,
	prefix, delimiter string,
	resolvedMaxKeys uint32,
	cursor string,
) (string, *storage.StorageError) {
	secret, stErr := processTokenSecret()
	if stErr != nil {
		return "", stErr
	}
	tag := computeTokenTag(secret, rootID, mode, prefix, delimiter, resolvedMaxKeys, []byte(cursor))
	raw := make([]byte, 0, 2+16+len(cursor))
	raw = append(raw, tokenVersionV1, mode)
	raw = append(raw, tag[:]...)
	raw = append(raw, cursor...)
	return hex.EncodeToString(raw), nil
}

func decodeToken(
	token string,
	rootID rooted.RootID,
	expectedMode byte,
	prefix, delimiter string,
	resolvedMaxKeys uint32,
) (string, *storage.StorageError) {
	if token == "" || len(token) > maxTokenBytes || len(token)%2 != 0 {
		return "", invalidContinuationTokenError()
	}
	for i := 0; i < len(token); i++ {
		b := token[i]
		if (b < '0' || b > '9') && (b < 'a' || b > 'f') {
			return "", invalidContinuationTokenError()
		}
	}
	raw, err := hex.DecodeString(token)
	if err != nil || len(raw) <= 18 || raw[0] != tokenVersionV1 || raw[1] != expectedMode {
		return "", invalidContinuationTokenError()
	}
	secret, stErr := processTokenSecret()
	if stErr != nil {
		return "", stErr
	}
	providedTag := raw[2:18]
	cursorBytes := raw[18:]
	expectedTag := computeTokenTag(secret, rootID, expectedMode, prefix, delimiter, resolvedMaxKeys, cursorBytes)
	if subtle.ConstantTimeCompare(providedTag, expectedTag[:]) != 1 {
		return "", invalidContinuationTokenError()
	}
	return string(cursorBytes), nil
}

func boundedTokenFieldLen(n int) uint32 {
	if n <= 0 {
		return 0
	}
	if uint64(n) > 1_048_576 {
		panic("local: token field exceeds bounded maximum")
	}
	return uint32(n)
}

func computeTokenTag(
	secret [32]byte,
	rootID rooted.RootID,
	mode byte,
	prefix, delimiter string,
	resolvedMaxKeys uint32,
	cursorBytes []byte,
) [16]byte {
	msg := make([]byte, 0, 1+16+1+4+4+len(prefix)+4+len(delimiter)+4+len(cursorBytes))
	msg = append(msg, tokenVersionV1)
	idBytes := rootID.BytesLE()
	msg = append(msg, idBytes[:]...)
	msg = append(msg, mode)
	msg = binary.LittleEndian.AppendUint32(msg, resolvedMaxKeys)
	msg = binary.LittleEndian.AppendUint32(msg, boundedTokenFieldLen(len(prefix)))
	msg = append(msg, prefix...)
	msg = binary.LittleEndian.AppendUint32(msg, boundedTokenFieldLen(len(delimiter)))
	msg = append(msg, delimiter...)
	msg = binary.LittleEndian.AppendUint32(msg, boundedTokenFieldLen(len(cursorBytes)))
	msg = append(msg, cursorBytes...)

	k0a := binary.LittleEndian.Uint64(secret[0:8])
	k1a := binary.LittleEndian.Uint64(secret[8:16])
	k0b := binary.LittleEndian.Uint64(secret[16:24])
	k1b := binary.LittleEndian.Uint64(secret[24:32])

	lo := siphash24(k0a, k1a, msg)
	hi := siphash24(k0b, k1b, msg)
	var out [16]byte
	binary.LittleEndian.PutUint64(out[0:8], lo)
	binary.LittleEndian.PutUint64(out[8:16], hi)
	return out
}

func siphash24(k0, k1 uint64, data []byte) uint64 {
	v0 := k0 ^ 0x736f6d6570736575
	v1 := k1 ^ 0x646f72616e646f6d
	v2 := k0 ^ 0x6c7967656e657261
	v3 := k1 ^ 0x7465646279746573

	full := len(data) &^ 7
	for i := 0; i < full; i += 8 {
		m := binary.LittleEndian.Uint64(data[i : i+8])
		v3 ^= m
		v0, v1, v2, v3 = sipRound(v0, v1, v2, v3)
		v0, v1, v2, v3 = sipRound(v0, v1, v2, v3)
		v0 ^= m
	}

	last := uint64(len(data)&0xff) << 56
	rem := data[full:]
	for idx, b := range rem {
		last |= uint64(b) << (idx * 8)
	}
	v3 ^= last
	v0, v1, v2, v3 = sipRound(v0, v1, v2, v3)
	v0, v1, v2, v3 = sipRound(v0, v1, v2, v3)
	v0 ^= last

	v2 ^= 0xff
	for range 4 {
		v0, v1, v2, v3 = sipRound(v0, v1, v2, v3)
	}
	return v0 ^ v1 ^ v2 ^ v3
}

func sipRound(v0, v1, v2, v3 uint64) (uint64, uint64, uint64, uint64) {
	v0 += v1
	v1 = (v1 << 13) | (v1 >> (64 - 13))
	v1 ^= v0
	v0 = (v0 << 32) | (v0 >> 32)
	v2 += v3
	v3 = (v3 << 16) | (v3 >> (64 - 16))
	v3 ^= v2
	v0 += v3
	v3 = (v3 << 21) | (v3 >> (64 - 21))
	v3 ^= v0
	v2 += v1
	v1 = (v1 << 17) | (v1 >> (64 - 17))
	v1 ^= v2
	v2 = (v2 << 32) | (v2 >> 32)
	return v0, v1, v2, v3
}
