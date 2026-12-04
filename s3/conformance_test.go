// SPDX-License-Identifier: MIT OR Apache-2.0

package s3_test

import (
	"bytes"
	"context"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"sync/atomic"
	"testing"
	"time"

	"github.com/3leaps/storageprims/s3"
	"github.com/3leaps/storageprims/storage"
)

type s3ConformanceDoc struct {
	SchemaVersion int `json:"schema_version"`
	ConfigCases   []struct {
		ID               string                 `json:"id"`
		URI              string                 `json:"uri"`
		Config           storage.ProviderConfig `json:"config"`
		OK               bool                   `json:"ok"`
		ExpectBucket     string                 `json:"expect_bucket"`
		ExpectRootPrefix string                 `json:"expect_root_prefix"`
		ExpectErrKind    string                 `json:"expect_err_kind"`
		ExpectErrArg     string                 `json:"expect_err_arg"`
	} `json:"config_cases"`
	AdmissionCases []struct {
		ID            string             `json:"id"`
		Key           string             `json:"key"`
		Options       storage.PutOptions `json:"options"`
		OK            bool               `json:"ok"`
		ExpectExtKind string             `json:"expect_ext_kind"`
	} `json:"admission_cases"`
	HTTPPutCases []struct {
		ID                 string                  `json:"id"`
		Key                string                  `json:"key"`
		ContentLength      uint64                  `json:"content_length"`
		BodyUTF8           string                  `json:"body_utf8"`
		Precondition       storage.PutPrecondition `json:"precondition"`
		HTTPStatus         int                     `json:"http_status"`
		ETag               string                  `json:"etag"`
		XMLCode            string                  `json:"xml_code"`
		OK                 bool                    `json:"ok"`
		ExpectAttempts     int                     `json:"expect_attempts"`
		ExpectCommit       string                  `json:"expect_commit"`
		ExpectExtKind      string                  `json:"expect_ext_kind"`
		ExpectCauseKind    string                  `json:"expect_cause_kind"`
		ExpectConflictKind string                  `json:"expect_conflict_kind"`
	} `json:"http_put_cases"`
	HTTPReadCases []struct {
		ID                      string `json:"id"`
		Key                     string `json:"key"`
		GuardedValidator        string `json:"guarded_validator"`
		HTTPStatus              int    `json:"http_status"`
		ETag                    string `json:"etag"`
		VersionID               string `json:"version_id"`
		ContentType             string `json:"content_type"`
		MetaOwner               string `json:"meta_owner"`
		MissingMeta             string `json:"missing_meta"`
		DeleteMarker            string `json:"delete_marker"`
		XMLCode                 string `json:"xml_code"`
		BodyUTF8                string `json:"body_utf8"`
		OK                      bool   `json:"ok"`
		ExpectEnforcement       string `json:"expect_enforcement"`
		ExpectUserMetaAvailable bool   `json:"expect_user_meta_available"`
		ExpectCauseKind         string `json:"expect_cause_kind"`
		ExpectConflictKind      string `json:"expect_conflict_kind"`
	} `json:"http_read_cases"`
}

type s3CfgOut struct {
	ID         string  `json:"id"`
	Kind       string  `json:"kind"`
	OK         bool    `json:"ok"`
	Bucket     *string `json:"bucket"`
	RootPrefix *string `json:"root_prefix"`
	ErrKind    *string `json:"err_kind"`
	ErrArg     *string `json:"err_arg"`
}

type s3AdmitOut struct {
	ID      string  `json:"id"`
	Kind    string  `json:"kind"`
	OK      bool    `json:"ok"`
	ExtKind *string `json:"ext_kind"`
}

type s3PutOut struct {
	ID           string  `json:"id"`
	Kind         string  `json:"kind"`
	OK           bool    `json:"ok"`
	Attempts     int     `json:"attempts"`
	Commit       *string `json:"commit"`
	ExtKind      *string `json:"ext_kind"`
	CauseKind    *string `json:"cause_kind"`
	ConflictKind *string `json:"conflict_kind"`
}

type s3ReadOut struct {
	ID                string  `json:"id"`
	Kind              string  `json:"kind"`
	OK                bool    `json:"ok"`
	Enforcement       *string `json:"enforcement"`
	UserMetaAvailable *bool   `json:"user_meta_available"`
	CauseKind         *string `json:"cause_kind"`
	ConflictKind      *string `json:"conflict_kind"`
}

func TestS3ConformanceVectors(t *testing.T) {
	raw, err := os.ReadFile(filepath.Join("..", "conformance", "s3", "v1", "scenarios.json"))
	if err != nil {
		t.Fatal(err)
	}
	var doc s3ConformanceDoc
	if err := json.Unmarshal(raw, &doc); err != nil {
		t.Fatal(err)
	}

	var lines [][]byte
	emit := func(v any) {
		b, err := json.Marshal(v)
		if err != nil {
			t.Fatal(err)
		}
		lines = append(lines, b)
	}

	ctx := context.Background()

	for _, tc := range doc.ConfigCases {
		var (
			prov *s3.Provider
			err  error
		)
		if tc.URI != "" {
			uri, uErr := storage.ParseURI(tc.URI)
			if uErr != nil {
				t.Fatalf("%s: ParseURI: %v", tc.ID, uErr)
			}
			prov, err = s3.FromURI(ctx, uri, tc.Config)
		} else {
			prov, err = s3.FromConfig(ctx, tc.Config)
		}

		rec := s3CfgOut{ID: tc.ID, Kind: "config", OK: err == nil}
		if err == nil {
			b := prov.Bucket()
			rec.Bucket = &b
			if rp, has := prov.RootPrefix(); has {
				rec.RootPrefix = &rp
			}
		} else if se, ok := storage.AsStorageError(err); ok {
			k := string(se.Kind())
			a := se.Argument()
			rec.ErrKind = &k
			rec.ErrArg = &a
		}
		if rec.OK != tc.OK {
			t.Fatalf("%s: ok=%v, want %v (err=%v)", tc.ID, rec.OK, tc.OK, err)
		}
		if tc.OK {
			if *rec.Bucket != tc.ExpectBucket {
				t.Fatalf("%s: bucket=%q, want %q", tc.ID, *rec.Bucket, tc.ExpectBucket)
			}
			gotRP := ""
			if rec.RootPrefix != nil {
				gotRP = *rec.RootPrefix
			}
			if gotRP != tc.ExpectRootPrefix {
				t.Fatalf("%s: root_prefix=%q, want %q", tc.ID, gotRP, tc.ExpectRootPrefix)
			}
		} else {
			if rec.ErrKind == nil || *rec.ErrKind != tc.ExpectErrKind || rec.ErrArg == nil || *rec.ErrArg != tc.ExpectErrArg {
				t.Fatalf("%s: err=(%v,%v), want (%q,%q)", tc.ID, rec.ErrKind, rec.ErrArg, tc.ExpectErrKind, tc.ExpectErrArg)
			}
		}
		emit(rec)
	}

	baseProv := mustTestProvider(t, "http://127.0.0.1:9", "admit-bucket", nil)
	for _, tc := range doc.AdmissionCases {
		_, extErr := baseProv.AdmitPut(tc.Key, tc.Options, storage.WriteModeSinglePart)
		rec := s3AdmitOut{ID: tc.ID, Kind: "admission", OK: extErr == nil}
		if extErr != nil {
			k := string(extErr.Kind())
			rec.ExtKind = &k
		}
		if rec.OK != tc.OK {
			t.Fatalf("%s: ok=%v, want %v (err=%v)", tc.ID, rec.OK, tc.OK, extErr)
		}
		if !tc.OK && (rec.ExtKind == nil || *rec.ExtKind != tc.ExpectExtKind) {
			t.Fatalf("%s: ext_kind=%v, want %q", tc.ID, rec.ExtKind, tc.ExpectExtKind)
		}
		emit(rec)
	}

	for _, tc := range doc.HTTPPutCases {
		var attempts atomic.Int32
		srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			attempts.Add(1)
			_, _ = io.ReadAll(r.Body)
			if tc.ETag != "" {
				w.Header().Set("ETag", tc.ETag)
			}
			if tc.XMLCode != "" {
				w.Header().Set("Content-Type", "application/xml")
				w.WriteHeader(tc.HTTPStatus)
				_, _ = fmt.Fprintf(w, `<?xml version="1.0" encoding="UTF-8"?><Error><Code>%s</Code></Error>`, tc.XMLCode)
				return
			}
			w.WriteHeader(tc.HTTPStatus)
		}))

		root := "vec-root"
		prov := mustTestProvider(t, srv.URL, "vec-bucket", &root)
		cl := tc.ContentLength
		prep, extErr := prov.AdmitPut(tc.Key, storage.PutOptions{
			ContentLength: &cl,
			Precondition:  tc.Precondition,
		}, storage.WriteModeSinglePart)
		if extErr != nil {
			srv.Close()
			t.Fatalf("%s: AdmitPut failed: %v", tc.ID, extErr)
		}
		_, pf := prep.Execute(
			bytes.NewReader([]byte(tc.BodyUTF8)),
			storage.NewOperationControl(time.Now().Add(5*time.Second), storage.NewCancellation()),
		)
		srv.Close()

		rec := s3PutOut{
			ID:       tc.ID,
			Kind:     "http_put",
			OK:       pf == nil,
			Attempts: int(attempts.Load()),
		}
		if pf != nil {
			cm := pf.Commit().String()
			ek := string(pf.Err().Kind())
			rec.Commit = &cm
			rec.ExtKind = &ek
			if se := pf.Err().Cause(); se != nil {
				ck := string(se.Kind())
				rec.CauseKind = &ck
				if se.Kind() == storage.KindConflict {
					cf := string(se.ConflictKind())
					rec.ConflictKind = &cf
				}
			}
		}
		if rec.OK != tc.OK || rec.Attempts != tc.ExpectAttempts {
			t.Fatalf("%s: ok=%v attempts=%d, want ok=%v attempts=%d (pf=%v)", tc.ID, rec.OK, rec.Attempts, tc.OK, tc.ExpectAttempts, pf)
		}
		if !tc.OK {
			if *rec.Commit != tc.ExpectCommit || *rec.ExtKind != tc.ExpectExtKind {
				t.Fatalf("%s: commit/ext=(%q,%q), want (%q,%q)", tc.ID, *rec.Commit, *rec.ExtKind, tc.ExpectCommit, tc.ExpectExtKind)
			}
			if tc.ExpectCauseKind != "" && (rec.CauseKind == nil || *rec.CauseKind != tc.ExpectCauseKind) {
				t.Fatalf("%s: cause=%v, want %q", tc.ID, rec.CauseKind, tc.ExpectCauseKind)
			}
			if tc.ExpectConflictKind != "" && (rec.ConflictKind == nil || *rec.ConflictKind != tc.ExpectConflictKind) {
				t.Fatalf("%s: conflict=%v, want %q", tc.ID, rec.ConflictKind, tc.ExpectConflictKind)
			}
		}
		emit(rec)
	}

	for _, tc := range doc.HTTPReadCases {
		srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			if tc.ETag != "" {
				w.Header().Set("ETag", tc.ETag)
			}
			if tc.VersionID != "" {
				w.Header().Set("x-amz-version-id", tc.VersionID)
			}
			if tc.ContentType != "" {
				w.Header().Set("Content-Type", tc.ContentType)
			}
			if tc.MetaOwner != "" {
				w.Header().Set("x-amz-meta-owner", tc.MetaOwner)
			}
			if tc.MissingMeta != "" {
				w.Header().Set("x-amz-missing-meta", tc.MissingMeta)
			}
			if tc.DeleteMarker != "" {
				w.Header().Set("x-amz-delete-marker", tc.DeleteMarker)
			}
			if tc.XMLCode != "" {
				w.Header().Set("Content-Type", "application/xml")
				w.WriteHeader(tc.HTTPStatus)
				_, _ = fmt.Fprintf(w, `<?xml version="1.0" encoding="UTF-8"?><Error><Code>%s</Code></Error>`, tc.XMLCode)
				return
			}
			w.Header().Set("Content-Length", itoa(len(tc.BodyUTF8)))
			w.WriteHeader(tc.HTTPStatus)
			_, _ = w.Write([]byte(tc.BodyUTF8))
		}))

		root := "vec-root"
		prov := mustTestProvider(t, srv.URL, "vec-bucket", &root)
		req := storage.ReadCurrent(tc.Key)
		if tc.GuardedValidator != "" {
			sel, err := prov.BindGuardedRead(tc.Key, storage.ValidatorMatchSelector(tc.GuardedValidator))
			if err != nil {
				srv.Close()
				t.Fatal(err)
			}
			req = storage.ReadGuarded(sel)
		}
		resp, extErr := prov.ReadResponse(
			req,
			storage.NewOperationControl(time.Now().Add(5*time.Second), storage.NewCancellation()),
		)
		rec := s3ReadOut{
			ID:   tc.ID,
			Kind: "http_read",
			OK:   extErr == nil,
		}
		if extErr == nil {
			_, _ = io.ReadAll(resp.Reader())
			_ = resp.Reader().Close()
			enf := string(resp.Enforcement())
			uma := resp.Metadata().UserMetadata().IsAvailable()
			rec.Enforcement = &enf
			rec.UserMetaAvailable = &uma
		} else if se := extErr.Cause(); se != nil {
			ck := string(se.Kind())
			rec.CauseKind = &ck
			if se.Kind() == storage.KindConflict {
				cf := string(se.ConflictKind())
				rec.ConflictKind = &cf
			}
		}
		srv.Close()

		if rec.OK != tc.OK {
			t.Fatalf("%s: ok=%v, want %v (err=%v)", tc.ID, rec.OK, tc.OK, extErr)
		}
		if tc.OK {
			if *rec.Enforcement != tc.ExpectEnforcement || *rec.UserMetaAvailable != tc.ExpectUserMetaAvailable {
				t.Fatalf("%s: enforcement/uma mismatch", tc.ID)
			}
		} else {
			if rec.CauseKind == nil || *rec.CauseKind != tc.ExpectCauseKind {
				t.Fatalf("%s: cause=%v, want %q", tc.ID, rec.CauseKind, tc.ExpectCauseKind)
			}
			if tc.ExpectConflictKind != "" && (rec.ConflictKind == nil || *rec.ConflictKind != tc.ExpectConflictKind) {
				t.Fatalf("%s: conflict=%v, want %q", tc.ID, rec.ConflictKind, tc.ExpectConflictKind)
			}
		}
		emit(rec)
	}

	if outPath := os.Getenv("STORAGEPRIMS_CONFORMANCE_OUT"); outPath != "" {
		var buf bytes.Buffer
		for _, l := range lines {
			buf.Write(l)
			buf.WriteByte('\n')
		}
		if err := os.WriteFile(outPath, buf.Bytes(), 0o600); err != nil {
			t.Fatal(err)
		}
	}
}
