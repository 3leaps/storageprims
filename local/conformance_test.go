// SPDX-License-Identifier: MIT OR Apache-2.0

package local_test

import (
	"bytes"
	"context"
	"encoding/json"
	"io"
	"math"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"testing"
	"time"

	"github.com/3leaps/storageprims/local"
	"github.com/3leaps/storageprims/storage"
)

type localConformanceDoc struct {
	SchemaVersion int `json:"schema_version"`
	KeyValidation []struct {
		ID          string `json:"id"`
		Key         string `json:"key"`
		RepeatStr   string `json:"repeat_str"`
		RepeatCount int    `json:"repeat_count"`
		Suffix      string `json:"suffix"`
		OK          bool   `json:"ok"`
	} `json:"key_validation"`
	Scenarios []struct {
		ID         string            `json:"id"`
		PlantDirs  []string          `json:"plant_dirs"`
		PlantFiles map[string]string `json:"plant_files"`
		Steps      []scenarioStep    `json:"steps"`
	} `json:"scenarios"`
}

type scenarioStep struct {
	Op                 string   `json:"op"`
	Key                string   `json:"key"`
	Source             string   `json:"source"`
	Destination        string   `json:"destination"`
	BodyUTF8           string   `json:"body_utf8"`
	ContentLength      *uint64  `json:"content_length"`
	ContentType        *string  `json:"content_type"`
	Precondition       string   `json:"precondition"`
	MatchToken         string   `json:"match_token"`
	Offset             uint64   `json:"offset"`
	Length             uint64   `json:"length"`
	Prefix             *string  `json:"prefix"`
	Delimiter          string   `json:"delimiter"`
	MaxKeys            *uint32  `json:"max_keys"`
	PreCancelled       bool     `json:"pre_cancelled"`
	ExpectSize         *uint64  `json:"expect_size"`
	ExpectBytes        *uint64  `json:"expect_bytes"`
	ExpectBodyUTF8     *string  `json:"expect_body_utf8"`
	ExpectErrKind      *string  `json:"expect_err_kind"`
	ExpectErrArg       *string  `json:"expect_err_arg"`
	ExpectConflictKind *string  `json:"expect_conflict_kind"`
	ExpectExtKind      *string  `json:"expect_ext_kind"`
	ExpectCommit       *string  `json:"expect_commit"`
	ExpectCauseKind    *string  `json:"expect_cause_kind"`
	ExpectEnforcement  *string  `json:"expect_enforcement"`
	ExpectKeys         []string `json:"expect_keys"`
	ExpectObjects      []string `json:"expect_objects"`
	ExpectPrefixes     []string `json:"expect_prefixes"`
}

type localResultLine struct {
	Scenario     string   `json:"scenario"`
	Step         int      `json:"step"`
	Op           string   `json:"op"`
	Status       string   `json:"status"`
	Size         *uint64  `json:"size,omitempty"`
	BodyUTF8     *string  `json:"body_utf8,omitempty"`
	Capabilities []string `json:"capabilities,omitempty"`
	Items        []string `json:"items,omitempty"`
	Prefixes     []string `json:"prefixes,omitempty"`
	Enforcement  *string  `json:"enforcement,omitempty"`
	Commit       *string  `json:"commit,omitempty"`
	ExtKind      *string  `json:"ext_kind,omitempty"`
	ErrKind      *string  `json:"err_kind,omitempty"`
	ErrArg       *string  `json:"err_arg,omitempty"`
	ConflictKind *string  `json:"conflict_kind,omitempty"`
}

func localConformanceDir() string {
	if dir := os.Getenv("STORAGEPRIMS_CONFORMANCE_DIR"); dir != "" {
		return dir
	}
	return filepath.Join("..", "conformance")
}

func TestLocalConformanceVectors(t *testing.T) {
	ctx := context.Background()
	vecPath := filepath.Join(localConformanceDir(), "local", "v1", "scenarios.json")
	raw, err := os.ReadFile(vecPath)
	if err != nil {
		t.Fatalf("read %s: %v", vecPath, err)
	}
	var doc localConformanceDoc
	if err := json.Unmarshal(raw, &doc); err != nil {
		t.Fatalf("parse %s: %v", vecPath, err)
	}

	var lines []string
	emit := func(line localResultLine) {
		b, err := json.Marshal(line)
		if err != nil {
			t.Fatal(err)
		}
		lines = append(lines, string(b))
	}

	kvRoot := t.TempDir()
	kvProv, err := local.New(kvRoot)
	if err != nil {
		t.Fatal(err)
	}
	defer func() { _ = kvProv.Close() }()

	for idx, tc := range doc.KeyValidation {
		key := tc.Key
		if tc.RepeatCount > 0 {
			key = strings.Repeat(tc.RepeatStr, tc.RepeatCount) + tc.Suffix
		}
		_, putErr := kvProv.Put(ctx, key, bytes.NewReader([]byte("x")), storage.PutOptions{})
		if putErr == nil {
			emit(localResultLine{
				Scenario: "key_validation:" + tc.ID,
				Step:     idx,
				Op:       "validate_key",
				Status:   "ok",
			})
			if !tc.OK {
				t.Errorf("%s: expected key rejection for %q", tc.ID, key)
			}
		} else {
			se, ok := storage.AsStorageError(putErr)
			if !ok {
				t.Fatalf("%s: non-StorageError %v", tc.ID, putErr)
			}
			k := string(se.Kind())
			arg := se.Argument()
			emit(localResultLine{
				Scenario: "key_validation:" + tc.ID,
				Step:     idx,
				Op:       "validate_key",
				Status:   "err",
				ErrKind:  &k,
				ErrArg:   &arg,
			})
			if tc.OK || k != "invalid_argument" || arg != "key" {
				t.Errorf("%s: got (%s, %s), expected ok=%t", tc.ID, k, arg, tc.OK)
			}
		}
	}

	for _, sc := range doc.Scenarios {
		func() {
			fx := t.TempDir()
			for _, d := range sc.PlantDirs {
				if err := os.MkdirAll(filepath.Join(fx, filepath.FromSlash(d)), 0o755); err != nil {
					t.Fatal(err)
				}
			}
			for rel, content := range sc.PlantFiles {
				full := filepath.Join(fx, filepath.FromSlash(rel))
				if err := os.MkdirAll(filepath.Dir(full), 0o755); err != nil {
					t.Fatal(err)
				}
				if err := os.WriteFile(full, []byte(content), 0o644); err != nil {
					t.Fatal(err)
				}
			}
			prov, err := local.New(fx)
			if err != nil {
				t.Fatal(err)
			}
			defer func() { _ = prov.Close() }()

			for stepIdx, st := range sc.Steps {
				runScenarioStep(t, ctx, prov, sc.ID, stepIdx, st, emit)
			}
		}()
	}

	if outPath := os.Getenv("STORAGEPRIMS_CONFORMANCE_OUT"); outPath != "" {
		if err := os.WriteFile(outPath, []byte(strings.Join(lines, "\n")+"\n"), 0o600); err != nil {
			t.Fatalf("write %s: %v", outPath, err)
		}
	}
}

func makePrecondition(mode, token string) storage.PutPrecondition {
	switch mode {
	case "", "none":
		return storage.PreconditionNone()
	case "must_not_exist":
		return storage.PreconditionMustNotExist()
	case "match":
		return storage.PreconditionMatch(token)
	default:
		panic("unknown precondition: " + mode)
	}
}

func runScenarioStep(
	t *testing.T,
	ctx context.Context,
	prov *local.Provider,
	scID string,
	stepIdx int,
	st scenarioStep,
	emit func(localResultLine),
) {
	t.Helper()
	switch st.Op {
	case "check_surface":
		probe, err := prov.Probe(ctx)
		if err != nil {
			t.Fatalf("%s[%d]: Probe: %v", scID, stepIdx, err)
		}
		if probe.Provider != storage.ProviderLocal || probe.Endpoint != nil ||
			probe.CredentialSource != storage.CredentialKindNone() ||
			probe.Scope != storage.ProbeScopeConfiguredContainer ||
			!prov.SupportsDelimiter("/") || prov.SupportsDelimiter("-") ||
			prov.PutSupport().MaxContentLength() != math.MaxUint64 ||
			!prov.ReadSupport().Current() || prov.ReadSupport().NativeVersion() || prov.ReadSupport().ValidatorMatch() {
			t.Fatalf("%s[%d]: surface mismatch", scID, stepIdx)
		}
		var caps []string
		for _, c := range prov.Capabilities() {
			caps = append(caps, string(c))
		}
		emit(localResultLine{
			Scenario:     scID,
			Step:         stepIdx,
			Op:           st.Op,
			Status:       "ok",
			Capabilities: caps,
		})

	case "put":
		opts := storage.PutOptions{
			ContentLength: st.ContentLength,
			ContentType:   st.ContentType,
			Precondition:  makePrecondition(st.Precondition, st.MatchToken),
		}
		res, err := prov.Put(ctx, st.Key, bytes.NewReader([]byte(st.BodyUTF8)), opts)
		if err == nil {
			emit(localResultLine{
				Scenario: scID,
				Step:     stepIdx,
				Op:       st.Op,
				Status:   "ok",
				Size:     res.Size,
			})
			if st.ExpectErrKind != nil {
				t.Errorf("%s[%d]: expected err %s, got ok", scID, stepIdx, *st.ExpectErrKind)
			}
			if st.ExpectSize != nil && (res.Size == nil || *res.Size != *st.ExpectSize) {
				t.Errorf("%s[%d]: size %v != %d", scID, stepIdx, res.Size, *st.ExpectSize)
			}
		} else {
			recordStorageErr(t, scID, stepIdx, st, err, emit)
		}

	case "head":
		meta, err := prov.Head(ctx, st.Key)
		if err == nil {
			sz := meta.Size
			emit(localResultLine{
				Scenario: scID,
				Step:     stepIdx,
				Op:       st.Op,
				Status:   "ok",
				Size:     &sz,
			})
			if st.ExpectErrKind != nil || (st.ExpectSize != nil && sz != *st.ExpectSize) {
				t.Errorf("%s[%d]: head got size=%d", scID, stepIdx, sz)
			}
		} else {
			recordStorageErr(t, scID, stepIdx, st, err, emit)
		}

	case "get":
		rc, err := prov.Get(ctx, st.Key)
		if err == nil {
			data, rErr := io.ReadAll(rc)
			_ = rc.Close()
			if rErr != nil {
				t.Fatalf("%s[%d]: ReadAll: %v", scID, stepIdx, rErr)
			}
			body := string(data)
			emit(localResultLine{
				Scenario: scID,
				Step:     stepIdx,
				Op:       st.Op,
				Status:   "ok",
				BodyUTF8: &body,
			})
			if st.ExpectBodyUTF8 != nil && body != *st.ExpectBodyUTF8 {
				t.Errorf("%s[%d]: body %q != %q", scID, stepIdx, body, *st.ExpectBodyUTF8)
			}
		} else {
			recordStorageErr(t, scID, stepIdx, st, err, emit)
		}

	case "get_range":
		rc, err := prov.GetRange(ctx, storage.GetRangeRequest{Key: st.Key, Offset: st.Offset, Length: st.Length})
		if err == nil {
			data, rErr := io.ReadAll(rc)
			_ = rc.Close()
			if rErr != nil {
				t.Fatalf("%s[%d]: ReadAll: %v", scID, stepIdx, rErr)
			}
			body := string(data)
			emit(localResultLine{
				Scenario: scID,
				Step:     stepIdx,
				Op:       st.Op,
				Status:   "ok",
				BodyUTF8: &body,
			})
			if st.ExpectErrKind != nil || (st.ExpectBodyUTF8 != nil && body != *st.ExpectBodyUTF8) {
				t.Errorf("%s[%d]: get_range got %q", scID, stepIdx, body)
			}
		} else {
			recordStorageErr(t, scID, stepIdx, st, err, emit)
		}

	case "copy":
		res, err := prov.Copy(ctx, storage.CopyRequest{Source: st.Source, Destination: st.Destination})
		if err != nil {
			t.Fatalf("%s[%d]: copy failed: %v", scID, stepIdx, err)
		}
		emit(localResultLine{
			Scenario: scID,
			Step:     stepIdx,
			Op:       st.Op,
			Status:   "ok",
			Size:     res.BytesCopied,
		})
		if st.ExpectBytes != nil && (res.BytesCopied == nil || *res.BytesCopied != *st.ExpectBytes) {
			t.Errorf("%s[%d]: bytes_copied %v != %d", scID, stepIdx, res.BytesCopied, *st.ExpectBytes)
		}

	case "delete":
		if err := prov.Delete(ctx, st.Key); err != nil {
			t.Fatalf("%s[%d]: delete failed: %v", scID, stepIdx, err)
		}
		emit(localResultLine{
			Scenario: scID,
			Step:     stepIdx,
			Op:       st.Op,
			Status:   "ok",
		})

	case "admit_reject":
		opts := storage.PutOptions{
			ContentLength: st.ContentLength,
			ContentType:   st.ContentType,
			Precondition:  makePrecondition(st.Precondition, st.MatchToken),
		}
		_, extErr := prov.AdmitPut(st.Key, opts, storage.WriteModeSinglePart)
		if extErr == nil {
			t.Fatalf("%s[%d]: expected AdmitPut rejection", scID, stepIdx)
		}
		ek := string(extErr.Kind())
		emit(localResultLine{
			Scenario: scID,
			Step:     stepIdx,
			Op:       st.Op,
			Status:   "err",
			ExtKind:  &ek,
		})
		if st.ExpectExtKind != nil && ek != *st.ExpectExtKind {
			t.Errorf("%s[%d]: ext_kind %s != %s", scID, stepIdx, ek, *st.ExpectExtKind)
		}

	case "admit_execute":
		opts := storage.PutOptions{
			ContentLength: st.ContentLength,
			Precondition:  makePrecondition(st.Precondition, st.MatchToken),
		}
		prep, extErr := prov.AdmitPut(st.Key, opts, storage.WriteModeSinglePart)
		if extErr != nil {
			t.Fatalf("%s[%d]: unexpected AdmitPut error: %v", scID, stepIdx, extErr)
		}
		latch := storage.NewCancellation()
		if st.PreCancelled {
			latch.Cancel()
		}
		ctrl := storage.NewOperationControl(time.Now().Add(5*time.Second), latch)
		res, fail := prep.Execute(bytes.NewReader([]byte(st.BodyUTF8)), ctrl)
		if fail == nil {
			commit := storage.CommitCommitted.String()
			emit(localResultLine{
				Scenario: scID,
				Step:     stepIdx,
				Op:       st.Op,
				Status:   "ok",
				Size:     res.Size,
				Commit:   &commit,
			})
			if st.ExpectCommit != nil || (st.ExpectSize != nil && (res.Size == nil || *res.Size != *st.ExpectSize)) {
				t.Errorf("%s[%d]: unexpected admit_execute ok %+v", scID, stepIdx, res)
			}
		} else {
			commit := fail.Commit().String()
			ek := string(fail.Err().Kind())
			var causeKind, conflictKind *string
			if cause := fail.Err().Cause(); cause != nil {
				ck := string(cause.Kind())
				causeKind = &ck
				if cause.Kind() == storage.KindConflict {
					cf := string(cause.ConflictKind())
					conflictKind = &cf
				}
			}
			emit(localResultLine{
				Scenario:     scID,
				Step:         stepIdx,
				Op:           st.Op,
				Status:       "err",
				Commit:       &commit,
				ExtKind:      &ek,
				ErrKind:      causeKind,
				ConflictKind: conflictKind,
			})
			if st.ExpectCommit != nil && commit != *st.ExpectCommit {
				t.Errorf("%s[%d]: commit %s != %s", scID, stepIdx, commit, *st.ExpectCommit)
			}
			if st.ExpectExtKind != nil && ek != *st.ExpectExtKind {
				t.Errorf("%s[%d]: ext_kind %s != %s", scID, stepIdx, ek, *st.ExpectExtKind)
			}
			if st.ExpectCauseKind != nil && (causeKind == nil || *causeKind != *st.ExpectCauseKind) {
				t.Errorf("%s[%d]: cause_kind %v != %s", scID, stepIdx, causeKind, *st.ExpectCauseKind)
			}
			if st.ExpectConflictKind != nil && (conflictKind == nil || *conflictKind != *st.ExpectConflictKind) {
				t.Errorf("%s[%d]: conflict_kind %v != %s", scID, stepIdx, conflictKind, *st.ExpectConflictKind)
			}
		}

	case "read_response":
		ctrl := storage.NewOperationControl(time.Now().Add(5*time.Second), storage.NewCancellation())
		resp, extErr := prov.ReadResponse(storage.ReadCurrent(st.Key), ctrl)
		if extErr != nil {
			t.Fatalf("%s[%d]: ReadResponse: %v", scID, stepIdx, extErr)
		}
		rc, receipt, enf, meta := resp.IntoParts()
		data, err := io.ReadAll(rc)
		_ = rc.Close()
		if err != nil {
			t.Fatal(err)
		}
		if ctVal, ok := meta.ContentType().Value(); !ok || ctVal != nil {
			t.Fatalf("%s[%d]: expected Available(nil) content_type", scID, stepIdx)
		}
		if mdVal, ok := meta.UserMetadata().Value(); !ok || len(mdVal) != 0 {
			t.Fatalf("%s[%d]: expected Available(empty) user_metadata", scID, stepIdx)
		}
		body := string(data)
		enfStr := string(enf)
		emit(localResultLine{
			Scenario:    scID,
			Step:        stepIdx,
			Op:          st.Op,
			Status:      "ok",
			Size:        receipt.TotalSize,
			BodyUTF8:    &body,
			Enforcement: &enfStr,
		})
		if st.ExpectBodyUTF8 != nil && body != *st.ExpectBodyUTF8 {
			t.Errorf("%s[%d]: body %q != %q", scID, stepIdx, body, *st.ExpectBodyUTF8)
		}
		if st.ExpectEnforcement != nil && enfStr != *st.ExpectEnforcement {
			t.Errorf("%s[%d]: enforcement %s != %s", scID, stepIdx, enfStr, *st.ExpectEnforcement)
		}

	case "list_all":
		items := make([]string, 0)
		var tok *string
		for {
			page, err := prov.List(ctx, storage.ListOptions{
				Prefix:            st.Prefix,
				ContinuationToken: tok,
				MaxKeys:           st.MaxKeys,
			})
			if err != nil {
				t.Fatalf("%s[%d]: List: %v", scID, stepIdx, err)
			}
			for _, o := range page.Objects {
				items = append(items, o.Path)
			}
			if !page.IsTruncated {
				break
			}
			tok = page.ContinuationToken
		}
		emit(localResultLine{
			Scenario: scID,
			Step:     stepIdx,
			Op:       st.Op,
			Status:   "ok",
			Items:    nonNilSlice(items),
		})
		if !slices.Equal(items, st.ExpectKeys) {
			t.Errorf("%s[%d]: list_all %v != %v", scID, stepIdx, items, st.ExpectKeys)
		}

	case "list_delimited_all":
		objs := make([]string, 0)
		pfxs := make([]string, 0)
		var tok *string
		for {
			page, err := prov.ListDelimited(ctx, storage.DelimiterListRequest{
				Prefix:            st.Prefix,
				Delimiter:         st.Delimiter,
				ContinuationToken: tok,
				MaxKeys:           st.MaxKeys,
			})
			if err != nil {
				t.Fatalf("%s[%d]: ListDelimited: %v", scID, stepIdx, err)
			}
			for _, o := range page.Objects {
				objs = append(objs, o.Path)
			}
			pfxs = append(pfxs, page.CommonPrefixes...)
			if !page.IsTruncated {
				break
			}
			tok = page.ContinuationToken
		}
		emit(localResultLine{
			Scenario: scID,
			Step:     stepIdx,
			Op:       st.Op,
			Status:   "ok",
			Items:    nonNilSlice(objs),
			Prefixes: nonNilSlice(pfxs),
		})
		if !slices.Equal(objs, st.ExpectObjects) || !slices.Equal(pfxs, st.ExpectPrefixes) {
			t.Errorf("%s[%d]: list_delimited_all (%v, %v) != (%v, %v)", scID, stepIdx, objs, pfxs, st.ExpectObjects, st.ExpectPrefixes)
		}

	case "list_delimited_err":
		_, err := prov.ListDelimited(ctx, storage.DelimiterListRequest{Prefix: st.Prefix, Delimiter: st.Delimiter, MaxKeys: st.MaxKeys})
		recordStorageErr(t, scID, stepIdx, st, err, emit)

	case "list_err":
		_, err := prov.List(ctx, storage.ListOptions{Prefix: st.Prefix, MaxKeys: st.MaxKeys})
		recordStorageErr(t, scID, stepIdx, st, err, emit)

	default:
		t.Fatalf("%s[%d]: unknown op %q", scID, stepIdx, st.Op)
	}
}

func nonNilSlice(in []string) []string {
	if len(in) == 0 {
		// Ensure `omitempty` skips empty slices identically in Go and Rust, or wait:
		// in Go `omitempty` omits both nil and len==0 slices! Let's return nil when empty
		// so both Go and Rust (`skip_serializing_if = "Vec::is_empty"`) omit empty arrays!
		return nil
	}
	return in
}

func recordStorageErr(
	t *testing.T,
	scID string,
	stepIdx int,
	st scenarioStep,
	err error,
	emit func(localResultLine),
) {
	t.Helper()
	se, ok := storage.AsStorageError(err)
	if !ok {
		t.Fatalf("%s[%d]: expected *StorageError, got %v", scID, stepIdx, err)
	}
	kind := string(se.Kind())
	var argPtr, conflictPtr *string
	if se.Kind() == storage.KindInvalidArgument {
		a := se.Argument()
		argPtr = &a
	}
	if se.Kind() == storage.KindConflict {
		c := string(se.ConflictKind())
		conflictPtr = &c
	}
	emit(localResultLine{
		Scenario:     scID,
		Step:         stepIdx,
		Op:           st.Op,
		Status:       "err",
		ErrKind:      &kind,
		ErrArg:       argPtr,
		ConflictKind: conflictPtr,
	})
	if st.ExpectErrKind != nil && kind != *st.ExpectErrKind {
		t.Errorf("%s[%d]: err_kind %s != %s", scID, stepIdx, kind, *st.ExpectErrKind)
	}
	if st.ExpectErrArg != nil && (argPtr == nil || *argPtr != *st.ExpectErrArg) {
		t.Errorf("%s[%d]: err_arg %v != %s", scID, stepIdx, argPtr, *st.ExpectErrArg)
	}
	if st.ExpectConflictKind != nil && (conflictPtr == nil || *conflictPtr != *st.ExpectConflictKind) {
		t.Errorf("%s[%d]: conflict_kind %v != %s", scID, stepIdx, conflictPtr, *st.ExpectConflictKind)
	}
}
