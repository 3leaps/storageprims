// SPDX-License-Identifier: MIT OR Apache-2.0

package storage

import (
	"bytes"
	"encoding/json"
	"errors"
	"fmt"
	"io"
)

func isJSONNull(raw []byte) bool {
	return bytes.Equal(bytes.TrimSpace(raw), []byte("null"))
}

func decodeUniqueJSONObject(data []byte) (map[string]json.RawMessage, error) {
	if isJSONNull(data) {
		return nil, errors.New("storage: expected JSON object, got null")
	}
	dec := json.NewDecoder(bytes.NewReader(data))
	tok, err := dec.Token()
	if err != nil {
		return nil, err
	}
	delim, ok := tok.(json.Delim)
	if !ok || delim != '{' {
		return nil, fmt.Errorf("storage: expected JSON object, got %v", tok)
	}
	out := make(map[string]json.RawMessage)
	for dec.More() {
		keyTok, kErr := dec.Token()
		if kErr != nil {
			return nil, kErr
		}
		key, ok := keyTok.(string)
		if !ok {
			return nil, fmt.Errorf("storage: expected string object key, got %v", keyTok)
		}
		if _, dup := out[key]; dup {
			return nil, fmt.Errorf("storage: duplicate JSON field %q", key)
		}
		var val json.RawMessage
		if vErr := dec.Decode(&val); vErr != nil {
			return nil, vErr
		}
		out[key] = val
	}
	endTok, endErr := dec.Token()
	if endErr != nil {
		return nil, endErr
	}
	if endDelim, ok := endTok.(json.Delim); !ok || endDelim != '}' {
		return nil, fmt.Errorf("storage: expected closing '}', got %v", endTok)
	}
	if extra, extraErr := dec.Token(); extraErr != io.EOF {
		if extraErr != nil {
			return nil, extraErr
		}
		return nil, fmt.Errorf("storage: unexpected trailing JSON token %v", extra)
	}
	return out, nil
}

func decodeNonNullString(raw []byte, field string) (string, error) {
	if isJSONNull(raw) {
		return "", fmt.Errorf("storage: field %q must not be null", field)
	}
	dec := json.NewDecoder(bytes.NewReader(raw))
	var s string
	if err := dec.Decode(&s); err != nil {
		return "", err
	}
	if _, err := dec.Token(); err != io.EOF {
		return "", fmt.Errorf("storage: unexpected trailing token in field %q", field)
	}
	return s, nil
}

func decodeRequiredString(fields map[string]json.RawMessage, name string) (string, error) {
	raw, ok := fields[name]
	if !ok {
		return "", fmt.Errorf("storage: missing required field %q", name)
	}
	return decodeNonNullString(raw, name)
}

func decodeOptionalStringPtr(fields map[string]json.RawMessage, name string) (*string, error) {
	raw, ok := fields[name]
	if !ok || isJSONNull(raw) {
		return nil, nil
	}
	s, err := decodeNonNullString(raw, name)
	if err != nil {
		return nil, err
	}
	return &s, nil
}

func decodeOptionalBoolPtr(fields map[string]json.RawMessage, name string) (*bool, error) {
	raw, ok := fields[name]
	if !ok || isJSONNull(raw) {
		return nil, nil
	}
	dec := json.NewDecoder(bytes.NewReader(raw))
	var b bool
	if err := dec.Decode(&b); err != nil {
		return nil, err
	}
	if _, err := dec.Token(); err != io.EOF {
		return nil, fmt.Errorf("storage: unexpected trailing token in field %q", name)
	}
	return &b, nil
}

func decodeOptionalUint64Ptr(fields map[string]json.RawMessage, name string) (*uint64, error) {
	raw, ok := fields[name]
	if !ok || isJSONNull(raw) {
		return nil, nil
	}
	dec := json.NewDecoder(bytes.NewReader(raw))
	var v uint64
	if err := dec.Decode(&v); err != nil {
		return nil, err
	}
	if _, err := dec.Token(); err != io.EOF {
		return nil, fmt.Errorf("storage: unexpected trailing token in field %q", name)
	}
	return &v, nil
}

func decodeStringSliceNoNulls(raw []byte, field string) ([]string, error) {
	if isJSONNull(raw) {
		return nil, fmt.Errorf("storage: field %q must not be null", field)
	}
	dec := json.NewDecoder(bytes.NewReader(raw))
	tok, err := dec.Token()
	if err != nil {
		return nil, err
	}
	delim, ok := tok.(json.Delim)
	if !ok || delim != '[' {
		return nil, fmt.Errorf("storage: field %q must be a JSON array", field)
	}
	out := make([]string, 0)
	for dec.More() {
		var elem json.RawMessage
		if err := dec.Decode(&elem); err != nil {
			return nil, err
		}
		s, err := decodeNonNullString(elem, field)
		if err != nil {
			return nil, err
		}
		out = append(out, s)
	}
	endTok, err := dec.Token()
	if err != nil {
		return nil, err
	}
	if endDelim, ok := endTok.(json.Delim); !ok || endDelim != ']' {
		return nil, fmt.Errorf("storage: expected closing ']' in field %q", field)
	}
	if _, err := dec.Token(); err != io.EOF {
		return nil, fmt.Errorf("storage: unexpected trailing token in field %q", field)
	}
	return out, nil
}

func decodeStringMapNoNulls(raw []byte, field string) (map[string]string, error) {
	obj, err := decodeUniqueJSONObject(raw)
	if err != nil {
		return nil, fmt.Errorf("storage: invalid map field %q: %w", field, err)
	}
	out := make(map[string]string, len(obj))
	for k, vRaw := range obj {
		s, err := decodeNonNullString(vRaw, field+"."+k)
		if err != nil {
			return nil, err
		}
		out[k] = s
	}
	return out, nil
}
