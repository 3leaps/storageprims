// SPDX-License-Identifier: MIT OR Apache-2.0

package storage_test

import (
	"bytes"
	"encoding/json"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"github.com/3leaps/storageprims/storage"
)

type coreConformanceDoc struct {
	SchemaVersion int `json:"schema_version"`
	ParseURI      []struct {
		ID    string `json:"id"`
		Input string `json:"input"`
		OK    *struct {
			Provider  string  `json:"provider"`
			Authority *string `json:"authority"`
			Container *string `json:"container"`
			Path      string  `json:"path"`
		} `json:"ok"`
		Err *struct {
			Kind string `json:"kind"`
			Code string `json:"code"`
		} `json:"err"`
	} `json:"parse_uri"`
	SanitizeEndpoint []struct {
		ID       string `json:"id"`
		Input    string `json:"input"`
		Expected string `json:"expected"`
	} `json:"sanitize_endpoint"`
	ValidateSelector []struct {
		ID       string `json:"id"`
		Kind     string `json:"kind"`
		Token    string `json:"token"`
		OK       bool   `json:"ok"`
		Argument string `json:"argument"`
	} `json:"validate_selector"`
}

type jsonWireCase struct {
	ID            string  `json:"id"`
	RawJSON       string  `json:"raw_json"`
	OK            bool    `json:"ok"`
	CanonicalJSON *string `json:"canonical_json"`
}

type wireAndConfigDoc struct {
	SchemaVersion   int            `json:"schema_version"`
	ProviderConfig  []jsonWireCase `json:"provider_config"`
	PutOptions      []jsonWireCase `json:"put_options"`
	PutPrecondition []jsonWireCase `json:"put_precondition"`
}

type coreResultLine struct {
	ID            string  `json:"id"`
	Status        string  `json:"status"`
	Provider      *string `json:"provider,omitempty"`
	Authority     *string `json:"authority,omitempty"`
	Container     *string `json:"container,omitempty"`
	Path          *string `json:"path,omitempty"`
	Sanitized     *string `json:"sanitized,omitempty"`
	ErrKind       *string `json:"err_kind,omitempty"`
	ErrCode       *string `json:"err_code,omitempty"`
	ErrArg        *string `json:"err_arg,omitempty"`
	CanonicalJSON *string `json:"canonical_json,omitempty"`
}

func conformanceDir(t *testing.T) string {
	t.Helper()
	if dir := os.Getenv("STORAGEPRIMS_CONFORMANCE_DIR"); dir != "" {
		return dir
	}
	return filepath.Join("..", "conformance")
}

func marshalNoHTMLEscape(v any) ([]byte, error) {
	var buf bytes.Buffer
	enc := json.NewEncoder(&buf)
	enc.SetEscapeHTML(false)
	if err := enc.Encode(v); err != nil {
		return nil, err
	}
	return bytes.TrimSuffix(buf.Bytes(), []byte("\n")), nil
}

func canonicalizeEncodedJSON(t *testing.T, encoded []byte) string {
	t.Helper()
	var generic any
	dec := json.NewDecoder(bytes.NewReader(encoded))
	dec.UseNumber()
	if err := dec.Decode(&generic); err != nil {
		t.Fatalf("re-parse encoded JSON %s: %v", encoded, err)
	}
	canon, err := marshalNoHTMLEscape(generic)
	if err != nil {
		t.Fatalf("canonicalize JSON: %v", err)
	}
	return string(canon)
}

func gradeWireCases[T any](t *testing.T, cases []jsonWireCase, emit func(coreResultLine)) {
	t.Helper()
	for _, tc := range cases {
		var decoded T
		err := json.Unmarshal([]byte(tc.RawJSON), &decoded)
		if err == nil {
			if !tc.OK {
				t.Errorf("%s: expected JSON decode error for %s, got %+v", tc.ID, tc.RawJSON, decoded)
				continue
			}
			encoded, mErr := marshalNoHTMLEscape(decoded)
			if mErr != nil {
				t.Fatalf("%s: marshal failed: %v", tc.ID, mErr)
			}
			canon := canonicalizeEncodedJSON(t, encoded)
			if tc.CanonicalJSON != nil && canon != *tc.CanonicalJSON {
				t.Errorf("%s: canonical JSON = %s, want %s", tc.ID, canon, *tc.CanonicalJSON)
			}
			emit(coreResultLine{
				ID:            tc.ID,
				Status:        "ok",
				CanonicalJSON: &canon,
			})
		} else {
			if tc.OK {
				t.Errorf("%s: unexpected JSON decode error for %s: %v", tc.ID, tc.RawJSON, err)
				continue
			}
			emit(coreResultLine{
				ID:     tc.ID,
				Status: "err",
			})
		}
	}
}

func TestCoreConformanceVectors(t *testing.T) {
	dir := conformanceDir(t)
	vecPath := filepath.Join(dir, "core", "v1", "uri-and-selectors.json")
	raw, err := os.ReadFile(vecPath)
	if err != nil {
		t.Fatalf("read %s: %v", vecPath, err)
	}
	var doc coreConformanceDoc
	if err := json.Unmarshal(raw, &doc); err != nil {
		t.Fatalf("parse %s: %v", vecPath, err)
	}

	var lines []string
	emit := func(line coreResultLine) {
		b, err := marshalNoHTMLEscape(line)
		if err != nil {
			t.Fatal(err)
		}
		lines = append(lines, string(b))
	}

	for _, tc := range doc.ParseURI {
		parsed, err := storage.ParseURI(tc.Input)
		if err == nil {
			prov := string(parsed.Provider)
			path := parsed.Path
			emit(coreResultLine{
				ID:        tc.ID,
				Status:    "ok",
				Provider:  &prov,
				Authority: parsed.Authority,
				Container: parsed.Container,
				Path:      &path,
			})
			if tc.OK == nil {
				t.Errorf("%s: expected error, got %+v", tc.ID, parsed)
				continue
			}
			if prov != tc.OK.Provider || !strPtrEq(parsed.Authority, tc.OK.Authority) ||
				!strPtrEq(parsed.Container, tc.OK.Container) || parsed.Path != tc.OK.Path {
				t.Errorf("%s: parsed %+v != expected %+v", tc.ID, parsed, *tc.OK)
			}
		} else {
			se, ok := storage.AsStorageError(err)
			if !ok {
				t.Fatalf("%s: non-StorageError %v", tc.ID, err)
			}
			kind := string(se.Kind())
			code := string(se.Code())
			emit(coreResultLine{
				ID:      tc.ID,
				Status:  "err",
				ErrKind: &kind,
				ErrCode: &code,
			})
			if tc.Err == nil {
				t.Errorf("%s: unexpected error %v", tc.ID, err)
				continue
			}
			if kind != tc.Err.Kind || code != tc.Err.Code {
				t.Errorf("%s: err (%s, %s) != expected (%s, %s)", tc.ID, kind, code, tc.Err.Kind, tc.Err.Code)
			}
		}
	}

	for _, tc := range doc.SanitizeEndpoint {
		got := storage.SanitizeEndpoint(tc.Input)
		emit(coreResultLine{
			ID:        tc.ID,
			Status:    "ok",
			Sanitized: &got,
		})
		if got != tc.Expected {
			t.Errorf("%s: SanitizeEndpoint = %q, want %q", tc.ID, got, tc.Expected)
		}
	}

	for _, tc := range doc.ValidateSelector {
		var sel storage.SourceSelector
		switch tc.Kind {
		case "native_version":
			sel = storage.NativeVersionSelector(tc.Token)
		case "validator_match":
			sel = storage.ValidatorMatchSelector(tc.Token)
		default:
			t.Fatalf("%s: unknown selector kind %q", tc.ID, tc.Kind)
		}
		err := sel.Validate()
		if err == nil {
			emit(coreResultLine{ID: tc.ID, Status: "ok"})
			if !tc.OK {
				t.Errorf("%s: expected selector failure", tc.ID)
			}
		} else {
			se, ok := storage.AsStorageError(err)
			if !ok {
				t.Fatalf("%s: non-StorageError %v", tc.ID, err)
			}
			kind := string(se.Kind())
			code := string(se.Code())
			arg := se.Argument()
			emit(coreResultLine{
				ID:      tc.ID,
				Status:  "err",
				ErrKind: &kind,
				ErrCode: &code,
				ErrArg:  &arg,
			})
			if tc.OK || kind != "invalid_argument" || arg != tc.Argument {
				t.Errorf("%s: got (%s, %s), expected ok=%t arg=%q", tc.ID, kind, arg, tc.OK, tc.Argument)
			}
		}
	}

	wirePath := filepath.Join(dir, "core", "v1", "wire-and-config.json")
	wireRaw, err := os.ReadFile(wirePath)
	if err != nil {
		t.Fatalf("read %s: %v", wirePath, err)
	}
	var wireDoc wireAndConfigDoc
	if err := json.Unmarshal(wireRaw, &wireDoc); err != nil {
		t.Fatalf("parse %s: %v", wirePath, err)
	}

	gradeWireCases[storage.ProviderConfig](t, wireDoc.ProviderConfig, emit)
	gradeWireCases[storage.PutOptions](t, wireDoc.PutOptions, emit)
	gradeWireCases[storage.PutPrecondition](t, wireDoc.PutPrecondition, emit)

	if outPath := os.Getenv("STORAGEPRIMS_CONFORMANCE_OUT"); outPath != "" {
		if err := os.WriteFile(outPath, []byte(strings.Join(lines, "\n")+"\n"), 0o600); err != nil {
			t.Fatalf("write %s: %v", outPath, err)
		}
	}
}

func strPtrEq(a, b *string) bool {
	if a == nil || b == nil {
		return a == b
	}
	return *a == *b
}
