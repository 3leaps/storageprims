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

func jsonTokenKind(tok json.Token) string {
	if tok == nil {
		return "null"
	}
	switch v := tok.(type) {
	case json.Delim:
		switch v {
		case '{':
			return "object"
		case '[':
			return "array"
		default:
			return "delimiter"
		}
	case string:
		return "string"
	case float64, json.Number:
		return "number"
	case bool:
		return "boolean"
	default:
		return "token"
	}
}

func decodeUniqueJSONObject(data []byte) (map[string]json.RawMessage, error) {
	if isJSONNull(data) {
		return nil, errors.New("storage: expected JSON object, got null")
	}
	dec := json.NewDecoder(bytes.NewReader(data))
	tok, err := dec.Token()
	if err != nil {
		return nil, errors.New("storage: malformed JSON input")
	}
	delim, ok := tok.(json.Delim)
	if !ok || delim != '{' {
		return nil, fmt.Errorf("storage: expected JSON object, got %s", jsonTokenKind(tok))
	}
	out := make(map[string]json.RawMessage)
	for dec.More() {
		keyTok, kErr := dec.Token()
		if kErr != nil {
			return nil, errors.New("storage: malformed JSON object key")
		}
		key, ok := keyTok.(string)
		if !ok {
			return nil, fmt.Errorf("storage: expected string object key, got %s", jsonTokenKind(keyTok))
		}
		if _, dup := out[key]; dup {
			return nil, errors.New("storage: duplicate JSON object key")
		}
		var val json.RawMessage
		if vErr := dec.Decode(&val); vErr != nil {
			return nil, errors.New("storage: malformed JSON object field value")
		}
		out[key] = val
	}
	endTok, endErr := dec.Token()
	if endErr != nil {
		return nil, errors.New("storage: malformed JSON object end")
	}
	if endDelim, ok := endTok.(json.Delim); !ok || endDelim != '}' {
		return nil, errors.New("storage: expected closing '}'")
	}
	if _, extraErr := dec.Token(); extraErr != io.EOF {
		if extraErr != nil {
			return nil, errors.New("storage: malformed trailing JSON input")
		}
		return nil, errors.New("storage: unexpected trailing JSON token")
	}
	return out, nil
}

func decodeNonNullString(raw []byte, schemaField string) (string, error) {
	if isJSONNull(raw) {
		return "", fmt.Errorf("storage: field %q must not be null", schemaField)
	}
	dec := json.NewDecoder(bytes.NewReader(raw))
	var s string
	if err := dec.Decode(&s); err != nil {
		return "", fmt.Errorf("storage: field %q must be a JSON string", schemaField)
	}
	if _, err := dec.Token(); err != io.EOF {
		return "", fmt.Errorf("storage: unexpected trailing JSON token in field %q", schemaField)
	}
	return s, nil
}

func decodeRequiredString(fields map[string]json.RawMessage, schemaField string) (string, error) {
	raw, ok := fields[schemaField]
	if !ok {
		return "", fmt.Errorf("storage: missing required field %q", schemaField)
	}
	return decodeNonNullString(raw, schemaField)
}

func decodeOptionalStringPtr(fields map[string]json.RawMessage, schemaField string) (*string, error) {
	raw, ok := fields[schemaField]
	if !ok || isJSONNull(raw) {
		return nil, nil
	}
	s, err := decodeNonNullString(raw, schemaField)
	if err != nil {
		return nil, err
	}
	return &s, nil
}

func decodeOptionalBoolPtr(fields map[string]json.RawMessage, schemaField string) (*bool, error) {
	raw, ok := fields[schemaField]
	if !ok || isJSONNull(raw) {
		return nil, nil
	}
	dec := json.NewDecoder(bytes.NewReader(raw))
	var b bool
	if err := dec.Decode(&b); err != nil {
		return nil, fmt.Errorf("storage: field %q must be a JSON boolean", schemaField)
	}
	if _, err := dec.Token(); err != io.EOF {
		return nil, fmt.Errorf("storage: unexpected trailing JSON token in field %q", schemaField)
	}
	return &b, nil
}

func decodeOptionalUint64Ptr(fields map[string]json.RawMessage, schemaField string) (*uint64, error) {
	raw, ok := fields[schemaField]
	if !ok || isJSONNull(raw) {
		return nil, nil
	}
	dec := json.NewDecoder(bytes.NewReader(raw))
	var v uint64
	if err := dec.Decode(&v); err != nil {
		return nil, fmt.Errorf("storage: field %q must be a non-negative integer", schemaField)
	}
	if _, err := dec.Token(); err != io.EOF {
		return nil, fmt.Errorf("storage: unexpected trailing JSON token in field %q", schemaField)
	}
	return &v, nil
}

func decodeStringSliceNoNulls(raw []byte, schemaField string) ([]string, error) {
	if isJSONNull(raw) {
		return nil, fmt.Errorf("storage: field %q must not be null", schemaField)
	}
	dec := json.NewDecoder(bytes.NewReader(raw))
	tok, err := dec.Token()
	if err != nil {
		return nil, fmt.Errorf("storage: malformed JSON in field %q", schemaField)
	}
	delim, ok := tok.(json.Delim)
	if !ok || delim != '[' {
		return nil, fmt.Errorf("storage: field %q must be a JSON array, got %s", schemaField, jsonTokenKind(tok))
	}
	out := make([]string, 0)
	for dec.More() {
		var elem json.RawMessage
		if err := dec.Decode(&elem); err != nil {
			return nil, fmt.Errorf("storage: malformed element in field %q", schemaField)
		}
		s, err := decodeNonNullString(elem, schemaField+"[]")
		if err != nil {
			return nil, err
		}
		out = append(out, s)
	}
	endTok, err := dec.Token()
	if err != nil {
		return nil, fmt.Errorf("storage: malformed array end in field %q", schemaField)
	}
	if endDelim, ok := endTok.(json.Delim); !ok || endDelim != ']' {
		return nil, fmt.Errorf("storage: expected closing ']' in field %q", schemaField)
	}
	if _, err := dec.Token(); err != io.EOF {
		return nil, fmt.Errorf("storage: unexpected trailing JSON token in field %q", schemaField)
	}
	return out, nil
}

func decodeStringMapNoNulls(raw []byte, schemaField string) (map[string]string, error) {
	obj, err := decodeUniqueJSONObject(raw)
	if err != nil {
		return nil, fmt.Errorf("storage: invalid map field %q: %w", schemaField, err)
	}
	out := make(map[string]string, len(obj))
	for k, vRaw := range obj {
		s, err := decodeNonNullString(vRaw, schemaField+" value")
		if err != nil {
			return nil, err
		}
		out[k] = s
	}
	return out, nil
}
