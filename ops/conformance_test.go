// SPDX-License-Identifier: MIT OR Apache-2.0

package ops

import (
	"bytes"
	"context"
	"encoding/hex"
	"encoding/json"
	"os"
	"path/filepath"
	"reflect"
	"testing"
	"time"

	"github.com/3leaps/storageprims/local"
	"github.com/3leaps/storageprims/storage"
)

type opsConformanceDoc struct {
	SchemaVersion int `json:"schema_version"`
	BudgetCases   []struct {
		ID              string `json:"id"`
		MaxPayloadBytes uint64 `json:"max_payload_bytes"`
		BufferBytes     int    `json:"buffer_bytes"`
		TimeoutMs       int64  `json:"timeout_ms"`
		OK              bool   `json:"ok"`
	} `json:"budget_cases"`
	LocalRelayCases []struct {
		ID                 string                  `json:"id"`
		SeedKey            string                  `json:"seed_key"`
		SeedUTF8           string                  `json:"seed_utf8"`
		PreseedDstKey      string                  `json:"preseed_dst_key"`
		PreseedDstUTF8     string                  `json:"preseed_dst_utf8"`
		SourceKey          string                  `json:"source_key"`
		DestinationKey     string                  `json:"destination_key"`
		Precondition       storage.PutPrecondition `json:"precondition"`
		MetadataPolicy     MetadataPolicy          `json:"metadata_policy"`
		MaxPayloadBytes    uint64                  `json:"max_payload_bytes"`
		BufferBytes        int                     `json:"buffer_bytes"`
		OK                 bool                    `json:"ok"`
		ExpectConsumed     uint64                  `json:"expect_consumed"`
		ExpectDelivered    uint64                  `json:"expect_delivered"`
		ExpectFailureKind  string                  `json:"expect_failure_kind"`
		ExpectCommit       string                  `json:"expect_commit"`
		ExpectExtKind      string                  `json:"expect_ext_kind"`
		ExpectCauseKind    string                  `json:"expect_cause_kind"`
		ExpectConflictKind string                  `json:"expect_conflict_kind"`
	} `json:"local_relay_cases"`
	LineCases []struct {
		ID                   string   `json:"id"`
		Provider             string   `json:"provider"`
		Op                   string   `json:"op"`
		Key                  string   `json:"key"`
		PayloadHex           string   `json:"payload_hex"`
		N                    int      `json:"n"`
		ProbeSize            int      `json:"probe_size"`
		ForceStream          bool     `json:"force_stream"`
		OK                   bool     `json:"ok"`
		ExpectLines          []string `json:"expect_lines"`
		ExpectEnding         string   `json:"expect_ending"`
		ExpectStrategy       string   `json:"expect_strategy"`
		ExpectCount          uint64   `json:"expect_count"`
		ExpectErrKind        string   `json:"expect_err_kind"`
		ExpectInspectionKind string   `json:"expect_inspection_kind"`
	} `json:"line_cases"`
}

type opsBudgetOut struct {
	ID      string  `json:"id"`
	Kind    string  `json:"kind"`
	OK      bool    `json:"ok"`
	ErrKind *string `json:"err_kind"`
	ErrArg  *string `json:"err_arg"`
}

type opsRelayOut struct {
	ID           string  `json:"id"`
	Kind         string  `json:"kind"`
	OK           bool    `json:"ok"`
	Consumed     *uint64 `json:"consumed"`
	Delivered    *uint64 `json:"delivered"`
	FailureKind  *string `json:"failure_kind"`
	Commit       *string `json:"commit"`
	ExtKind      *string `json:"ext_kind"`
	CauseKind    *string `json:"cause_kind"`
	ConflictKind *string `json:"conflict_kind"`
}

type opsLineOut struct {
	ID             string    `json:"id"`
	Kind           string    `json:"kind"`
	Op             string    `json:"op"`
	OK             bool      `json:"ok"`
	Lines          *[]string `json:"lines"`
	Ending         *string   `json:"ending"`
	Strategy       *string   `json:"strategy"`
	Count          *uint64   `json:"count"`
	ErrKind        *string   `json:"err_kind"`
	InspectionKind *string   `json:"inspection_kind"`
}

func TestOpsConformanceVectors(t *testing.T) {
	raw, err := os.ReadFile(filepath.Join("..", "conformance", "ops", "v1", "scenarios.json"))
	if err != nil {
		t.Fatal(err)
	}
	var doc opsConformanceDoc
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

	for _, tc := range doc.BudgetCases {
		_, err := NewTransferBudget(tc.MaxPayloadBytes, tc.BufferBytes, time.Duration(tc.TimeoutMs)*time.Millisecond)
		rec := opsBudgetOut{
			ID:   tc.ID,
			Kind: "budget",
			OK:   err == nil,
		}
		if err != nil {
			if se, ok := storage.AsStorageError(err); ok {
				k := string(se.Kind())
				a := se.Argument()
				rec.ErrKind = &k
				rec.ErrArg = &a
			}
		}
		if rec.OK != tc.OK {
			t.Fatalf("%s: ok=%v, want %v (err=%v)", tc.ID, rec.OK, tc.OK, err)
		}
		emit(rec)
	}

	for _, tc := range doc.LocalRelayCases {
		src, err := local.New(t.TempDir())
		if err != nil {
			t.Fatal(err)
		}
		dst, err := local.New(t.TempDir())
		if err != nil {
			_ = src.Close()
			t.Fatal(err)
		}

		seedBytes := []byte(tc.SeedUTF8)
		seedLen := uint64(len(seedBytes))
		if _, err := src.Put(ctx, tc.SeedKey, bytes.NewReader(seedBytes), storage.PutOptions{
			ContentLength: &seedLen,
		}); err != nil {
			_ = src.Close()
			_ = dst.Close()
			t.Fatalf("%s: seed Put failed: %v", tc.ID, err)
		}

		if tc.PreseedDstKey != "" {
			dstBytes := []byte(tc.PreseedDstUTF8)
			dstLen := uint64(len(dstBytes))
			if _, err := dst.Put(ctx, tc.PreseedDstKey, bytes.NewReader(dstBytes), storage.PutOptions{
				ContentLength: &dstLen,
			}); err != nil {
				_ = src.Close()
				_ = dst.Close()
				t.Fatalf("%s: preseed dst Put failed: %v", tc.ID, err)
			}
		}

		budget, err := NewTransferBudget(tc.MaxPayloadBytes, tc.BufferBytes, 5*time.Second)
		if err != nil {
			_ = src.Close()
			_ = dst.Close()
			t.Fatalf("%s: NewTransferBudget failed: %v", tc.ID, err)
		}

		req := NewRelayRequest(
			storage.ReadCurrent(tc.SourceKey),
			tc.DestinationKey,
			tc.Precondition,
			tc.MetadataPolicy,
			budget,
		)
		rcpt, tf := RelayCopy(src, dst, req, storage.NewCancellation())
		_ = src.Close()
		_ = dst.Close()

		rec := opsRelayOut{
			ID:   tc.ID,
			Kind: "local_relay",
			OK:   tf == nil,
		}
		if tf == nil {
			c := rcpt.SourceBytesConsumed()
			d := rcpt.DestinationBytesHandedOff()
			rec.Consumed = &c
			rec.Delivered = &d
		} else {
			fk := string(tf.Kind())
			cm := tf.Commit().String()
			rec.FailureKind = &fk
			rec.Commit = &cm
			if ext := tf.Cause(); ext != nil {
				ek := string(ext.Kind())
				rec.ExtKind = &ek
				if se := ext.Cause(); se != nil {
					ck := string(se.Kind())
					rec.CauseKind = &ck
					if se.Kind() == storage.KindConflict {
						cf := string(se.ConflictKind())
						rec.ConflictKind = &cf
					}
				}
			}
		}

		if rec.OK != tc.OK {
			t.Fatalf("%s: ok=%v, want %v (tf=%v)", tc.ID, rec.OK, tc.OK, tf)
		}
		if tc.OK {
			if *rec.Consumed != tc.ExpectConsumed || *rec.Delivered != tc.ExpectDelivered {
				t.Fatalf("%s: consumed/delivered=(%d,%d), want (%d,%d)",
					tc.ID, *rec.Consumed, *rec.Delivered, tc.ExpectConsumed, tc.ExpectDelivered)
			}
		} else {
			if *rec.FailureKind != tc.ExpectFailureKind || *rec.Commit != tc.ExpectCommit {
				t.Fatalf("%s: failure/commit=(%q,%q), want (%q,%q)",
					tc.ID, *rec.FailureKind, *rec.Commit, tc.ExpectFailureKind, tc.ExpectCommit)
			}
			if tc.ExpectExtKind != "" && (rec.ExtKind == nil || *rec.ExtKind != tc.ExpectExtKind) {
				t.Fatalf("%s: ext_kind=%v, want %q", tc.ID, rec.ExtKind, tc.ExpectExtKind)
			}
			if tc.ExpectCauseKind != "" && (rec.CauseKind == nil || *rec.CauseKind != tc.ExpectCauseKind) {
				t.Fatalf("%s: cause_kind=%v, want %q", tc.ID, rec.CauseKind, tc.ExpectCauseKind)
			}
			if tc.ExpectConflictKind != "" && (rec.ConflictKind == nil || *rec.ConflictKind != tc.ExpectConflictKind) {
				t.Fatalf("%s: conflict_kind=%v, want %q", tc.ID, rec.ConflictKind, tc.ExpectConflictKind)
			}
		}
		emit(rec)
	}

	for _, tc := range doc.LineCases {
		payload, err := hex.DecodeString(tc.PayloadHex)
		if err != nil {
			t.Fatalf("%s: hex decode: %v", tc.ID, err)
		}

		var (
			prov    storage.Provider
			cleanup = func() {}
		)
		if tc.Provider == "local" {
			lp, lErr := local.New(t.TempDir())
			if lErr != nil {
				t.Fatal(lErr)
			}
			sz := uint64(len(payload))
			if _, pErr := lp.Put(ctx, tc.Key, bytes.NewReader(payload), storage.PutOptions{
				ContentLength: &sz,
			}); pErr != nil {
				_ = lp.Close()
				t.Fatal(pErr)
			}
			prov = lp
			cleanup = func() { _ = lp.Close() }
		} else {
			mp := newGuardedMemProvider()
			mp.put(tc.Key, payload, `"vec-etag"`)
			prov = mp
		}

		opts := DefaultLineOptions()
		opts.ProbeSize = tc.ProbeSize
		opts.ForceStream = tc.ForceStream

		rec := opsLineOut{
			ID:   tc.ID,
			Kind: "lines",
			Op:   tc.Op,
		}

		switch tc.Op {
		case "head":
			res, opErr := HeadLinesWithOptions(ctx, prov, tc.Key, tc.N, opts)
			rec.OK = opErr == nil
			if opErr == nil {
				ls := res.Lines
				if ls == nil {
					ls = []string{}
				}
				en := string(res.LineEnding)
				st := string(res.Strategy)
				rec.Lines = &ls
				rec.Ending = &en
				rec.Strategy = &st
			} else if se, ok := storage.AsStorageError(opErr); ok {
				ek := string(se.Kind())
				rec.ErrKind = &ek
				if se.Kind() == storage.KindInspection {
					ik := string(se.InspectionKind())
					rec.InspectionKind = &ik
				}
			}
		case "tail":
			res, opErr := TailLinesWithOptions(ctx, prov, tc.Key, tc.N, opts)
			rec.OK = opErr == nil
			if opErr == nil {
				ls := res.Lines
				if ls == nil {
					ls = []string{}
				}
				en := string(res.LineEnding)
				st := string(res.Strategy)
				rec.Lines = &ls
				rec.Ending = &en
				rec.Strategy = &st
			} else if se, ok := storage.AsStorageError(opErr); ok {
				ek := string(se.Kind())
				rec.ErrKind = &ek
				if se.Kind() == storage.KindInspection {
					ik := string(se.InspectionKind())
					rec.InspectionKind = &ik
				}
			}
		case "mid":
			res, opErr := MidLinesWithOptions(ctx, prov, tc.Key, tc.N, opts)
			rec.OK = opErr == nil
			if opErr == nil {
				ls := res.Lines
				if ls == nil {
					ls = []string{}
				}
				en := string(res.LineEnding)
				st := string(res.Strategy)
				rec.Lines = &ls
				rec.Ending = &en
				rec.Strategy = &st
			} else if se, ok := storage.AsStorageError(opErr); ok {
				ek := string(se.Kind())
				rec.ErrKind = &ek
				if se.Kind() == storage.KindInspection {
					ik := string(se.InspectionKind())
					rec.InspectionKind = &ik
				}
			}
		case "preview":
			res, opErr := PreviewBytes(ctx, prov, tc.Key, uint64(tc.N), DefaultInspectionBudget()) // #nosec G115 -- positive test vector
			rec.OK = opErr == nil
			if opErr == nil {
				ls := []string{string(res.Bytes)}
				rec.Lines = &ls
			} else if se, ok := storage.AsStorageError(opErr); ok {
				ek := string(se.Kind())
				rec.ErrKind = &ek
				if se.Kind() == storage.KindInspection {
					ik := string(se.InspectionKind())
					rec.InspectionKind = &ik
				}
			}
		case "count":
			cnt, opErr := CountLines(ctx, prov, tc.Key)
			rec.OK = opErr == nil
			if opErr == nil {
				rec.Count = &cnt
			} else if se, ok := storage.AsStorageError(opErr); ok {
				ek := string(se.Kind())
				rec.ErrKind = &ek
				if se.Kind() == storage.KindInspection {
					ik := string(se.InspectionKind())
					rec.InspectionKind = &ik
				}
			}
		default:
			cleanup()
			t.Fatalf("%s: unknown op %q", tc.ID, tc.Op)
		}
		cleanup()

		if rec.OK != tc.OK {
			t.Fatalf("%s: ok=%v, want %v", tc.ID, rec.OK, tc.OK)
		}
		if tc.OK {
			if tc.Op == "count" {
				if *rec.Count != tc.ExpectCount {
					t.Fatalf("%s: count=%d, want %d", tc.ID, *rec.Count, tc.ExpectCount)
				}
			} else if tc.Op == "preview" {
				if !reflect.DeepEqual(*rec.Lines, tc.ExpectLines) {
					t.Fatalf("%s: preview=%v, want %v", tc.ID, *rec.Lines, tc.ExpectLines)
				}
			} else {
				if !reflect.DeepEqual(*rec.Lines, tc.ExpectLines) ||
					*rec.Ending != tc.ExpectEnding ||
					*rec.Strategy != tc.ExpectStrategy {
					t.Fatalf("%s: got (%v,%q,%q), want (%v,%q,%q)",
						tc.ID, *rec.Lines, *rec.Ending, *rec.Strategy,
						tc.ExpectLines, tc.ExpectEnding, tc.ExpectStrategy)
				}
			}
		} else {
			if rec.ErrKind == nil || *rec.ErrKind != tc.ExpectErrKind {
				t.Fatalf("%s: err_kind=%v, want %q", tc.ID, rec.ErrKind, tc.ExpectErrKind)
			}
			if tc.ExpectInspectionKind != "" && (rec.InspectionKind == nil || *rec.InspectionKind != tc.ExpectInspectionKind) {
				t.Fatalf("%s: inspection_kind=%v, want %q", tc.ID, rec.InspectionKind, tc.ExpectInspectionKind)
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
