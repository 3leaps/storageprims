// SPDX-License-Identifier: MIT OR Apache-2.0

package main

import (
	"go/ast"
	"go/parser"
	"go/token"
	"go/types"
	"strings"
	"testing"
)

var fakes = [][2]string{
	{"github.com/aws/aws-sdk-go-v2/service/s3", `package s3
type Client struct{ Region string }
type Options struct{}
type PutObjectOutput struct{ ETag *string }
type AliasBasic = string
type Fn = func(int) error
type G[P any] = []P
type C interface{ ~int }
func New() *Client { return &Client{} }`},
	{"github.com/aws/smithy-go", `package smithy
type APIError interface{ ErrorCode() string }`},
	{"golang.org/x/sys/unix", `package unix
type Stat_t struct{ Ino uint64 }`},
	{module + "/internal/rooted", `package rooted
type Root struct{ id uint64 }`},
	{module + "/internal/wrap", `package wrap
import "github.com/aws/aws-sdk-go-v2/service/s3"
type Alias = s3.Client
type Wrap struct{ Inner *s3.Client }
type Hidden struct{ inner *s3.Client }
type Embeds struct{ s3.Options }`},
}

type mapImporter map[string]*types.Package

func (m mapImporter) Import(path string) (*types.Package, error) { return m[path], nil }

func typeCheckSrc(t *testing.T, imp mapImporter, fset *token.FileSet, path, src string) *types.Package {
	t.Helper()
	f, err := parser.ParseFile(fset, path+".go", src, 0)
	if err != nil {
		t.Fatal(err)
	}
	pkg, err := (&types.Config{Importer: imp}).Check(path, fset, []*ast.File{f}, nil)
	if err != nil {
		t.Fatalf("%s: %v", path, err)
	}
	return pkg
}

func scanBody(t *testing.T, body string) []string {
	t.Helper()
	fset := token.NewFileSet()
	imp := mapImporter{}
	for _, f := range fakes {
		imp[f[0]] = typeCheckSrc(t, imp, fset, f[0], f[1])
	}
	src := `package sample
import (
	s3sdk "github.com/aws/aws-sdk-go-v2/service/s3"
	smithy "github.com/aws/smithy-go"
	"golang.org/x/sys/unix"
	"` + module + `/internal/rooted"
	"` + module + `/internal/wrap"
)
var (
	_ = s3sdk.New
	_ smithy.APIError
	_ unix.Stat_t
	_ rooted.Root
	_ wrap.Hidden
)
` + body
	return scan(typeCheckSrc(t, imp, fset, module+"/s3", src))
}

func TestDetectsExportedSDKXSysAndInternalLeaks(t *testing.T) {
	cases := map[string]struct {
		body   string
		needle string
	}{
		"aws return":             {`func Client() *s3sdk.Client { return nil }`, "aws-sdk-go-v2"},
		"aws alias basic":        {`func F() s3sdk.AliasBasic { return "" }`, "aws-sdk-go-v2"},
		"aws exported field":     {`type Provider struct{ Raw *s3sdk.Client }`, "aws-sdk-go-v2"},
		"aws method param":       {`type Provider struct{}; func (*Provider) Do(s3sdk.Options) {}`, "aws-sdk-go-v2"},
		"aws interface":          {`type Reader interface{ Err() smithy.APIError }`, "smithy-go"},
		"aws generic constraint": {`type Box[P s3sdk.C] struct{}`, "aws-sdk-go-v2"},
		"aws generic alias":      {`func F() s3sdk.G[int] { return nil }`, "aws-sdk-go-v2"},
		"aws copied struct":      {`type Opts s3sdk.PutObjectOutput`, "aws-sdk-go-v2"},
		"aws via internal":       {`func F() wrap.Wrap { return wrap.Wrap{} }`, "internal/wrap"},
		"aws embedded":           {`func F() wrap.Embeds { return wrap.Embeds{} }`, "internal/wrap"},
		"xsys leak":              {`var Stat unix.Stat_t`, "golang.org/x/sys"},
		"internal rooted leak":   {`func RootHandle() *rooted.Root { return nil }`, "internal/rooted"},
	}
	for name, tc := range cases {
		hits := scanBody(t, tc.body)
		if len(hits) == 0 {
			t.Errorf("%s: expected leak report, got none", name)
			continue
		}
		if !strings.Contains(hits[0], tc.needle) {
			t.Errorf("%s: got %q, want substring %q", name, hits[0], tc.needle)
		}
	}
}

func TestAllowsPrivateFieldsAndStdlibTypes(t *testing.T) {
	for name, body := range map[string]string{
		"private aws field":   `type Provider struct{ client *s3sdk.Client }`,
		"private rooted":      `type Local struct{ root *rooted.Root }`,
		"unexported helper":   `func buildClient() *s3sdk.Client { return nil }`,
		"unexported method":   `type Provider struct{}; func (*Provider) raw() smithy.APIError { return nil }`,
		"stdlib signature":    `func Put(key string) error { return nil }`,
		"basic from sdk expr": `func Region() string { var c s3sdk.Client; return c.Region }`,
	} {
		if hits := scanBody(t, body); len(hits) != 0 {
			t.Errorf("%s: unexpected leak report: %v", name, hits)
		}
	}
}
