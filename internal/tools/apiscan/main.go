// SPDX-License-Identifier: MIT OR Apache-2.0

// Command apiscan verifies exported Go API isolation (crucible repository-classes
// P7 and ADR-0005 Guardrail 1): no third-party module type (including
// github.com/aws/*, smithy-go, golang.org/x/sys/*, or sibling *prims) and no
// internal package type (github.com/3leaps/storageprims/internal/*) may be
// reachable from any exported declaration of any public package in this module.
package main

import (
	"bytes"
	"encoding/json"
	"fmt"
	"go/ast"
	"go/importer"
	"go/parser"
	"go/token"
	"go/types"
	"io"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
)

const module = "github.com/3leaps/storageprims"

type listed struct {
	ImportPath string
	Dir        string
	GoFiles    []string
}

func main() {
	cmd := exec.Command("go", "list", "-mod=readonly", "-json", "./...")
	cmd.Env = append(os.Environ(), "GOENV=off", "GOWORK=off", "GOFLAGS=")
	cmd.Stderr = os.Stderr
	out, err := cmd.Output()
	if err != nil {
		fmt.Fprintln(os.Stderr, "apiscan: go list:", err)
		os.Exit(2)
	}
	pkgs, err := decodeList(bytes.NewReader(out))
	if err != nil {
		fmt.Fprintln(os.Stderr, "apiscan:", err)
		os.Exit(2)
	}
	fset := token.NewFileSet()
	imp := importer.ForCompiler(fset, "source", nil)
	failed := false
	publicCount := 0
	for _, lp := range pkgs {
		if strings.Contains(lp.ImportPath+"/", "/internal/") {
			continue
		}
		publicCount++
		var files []*ast.File
		for _, name := range lp.GoFiles {
			f, err := parser.ParseFile(fset, filepath.Join(lp.Dir, name), nil, 0)
			if err != nil {
				fmt.Fprintln(os.Stderr, "apiscan:", err)
				os.Exit(2)
			}
			files = append(files, f)
		}
		pkg, err := (&types.Config{Importer: imp}).Check(lp.ImportPath, fset, files, nil)
		if err != nil {
			fmt.Fprintln(os.Stderr, "apiscan:", err)
			os.Exit(2)
		}
		for _, hit := range scan(pkg) {
			fmt.Fprintf(os.Stderr, "api-scan: Go package %s exposes %s\n", lp.ImportPath, hit)
			failed = true
		}
	}
	if publicCount == 0 {
		fmt.Fprintln(os.Stderr, "apiscan: no non-internal Go packages found")
		os.Exit(2)
	}
	if failed {
		os.Exit(1)
	}
}

func decodeList(r io.Reader) ([]listed, error) {
	dec := json.NewDecoder(r)
	var pkgs []listed
	for {
		var lp listed
		err := dec.Decode(&lp)
		if err == io.EOF {
			break
		}
		if err != nil {
			return nil, fmt.Errorf("go list output: %w", err)
		}
		if lp.ImportPath == "" || lp.Dir == "" {
			return nil, fmt.Errorf("go list output: record without import path or directory")
		}
		pkgs = append(pkgs, lp)
	}
	if len(pkgs) == 0 {
		return nil, fmt.Errorf("go list output: no packages")
	}
	return pkgs, nil
}

func scan(pkg *types.Package) []string {
	var hits []string
	scope := pkg.Scope()
	for _, name := range scope.Names() {
		obj := scope.Lookup(name)
		if !obj.Exported() {
			continue
		}
		w := walker{seen: map[types.Type]bool{}}
		w.typ(obj.Type())
		if w.hit != "" {
			hits = append(hits, fmt.Sprintf("forbidden type %s via %s", w.hit, name))
		}
	}
	return hits
}

type walker struct {
	seen map[types.Type]bool
	hit  string
}

func (w *walker) typ(t types.Type) {
	if t == nil || w.hit != "" {
		return
	}
	for {
		a, ok := t.(*types.Alias)
		if !ok {
			break
		}
		if p := a.Obj().Pkg(); p != nil && isForbiddenPkg(p.Path()) {
			w.hit = a.String()
			return
		}
		for i := 0; i < a.TypeArgs().Len(); i++ {
			w.typ(a.TypeArgs().At(i))
		}
		w.constraints(a.Origin().TypeParams())
		if w.hit != "" {
			return
		}
		t = a.Rhs()
	}
	if w.seen[t] {
		return
	}
	w.seen[t] = true
	switch t := t.(type) {
	case *types.Named:
		for i := 0; i < t.TypeArgs().Len(); i++ {
			w.typ(t.TypeArgs().At(i))
		}
		path := ""
		if p := t.Obj().Pkg(); p != nil {
			path = p.Path()
		}
		if isForbiddenPkg(path) {
			w.hit = t.String()
			return
		}
		if path != module && !strings.HasPrefix(path, module+"/") {
			return // standard library
		}
		w.constraints(t.Origin().TypeParams())
		w.typ(t.Underlying())
		for _, recv := range []types.Type{t, types.NewPointer(t)} {
			ms := types.NewMethodSet(recv)
			for i := 0; i < ms.Len(); i++ {
				if ms.At(i).Obj().Exported() {
					w.typ(ms.At(i).Type())
				}
			}
		}
	case *types.Pointer:
		w.typ(t.Elem())
	case *types.Slice:
		w.typ(t.Elem())
	case *types.Array:
		w.typ(t.Elem())
	case *types.Map:
		w.typ(t.Key())
		w.typ(t.Elem())
	case *types.Chan:
		w.typ(t.Elem())
	case *types.Signature:
		w.tuple(t.Params())
		w.tuple(t.Results())
		w.constraints(t.TypeParams())
	case *types.Struct:
		for i := 0; i < t.NumFields(); i++ {
			f := t.Field(i)
			if !f.Exported() && !f.Embedded() {
				continue
			}
			if w.owned(f, t) {
				return
			}
			w.typ(f.Type())
		}
	case *types.Interface:
		for i := 0; i < t.NumEmbeddeds(); i++ {
			w.typ(t.EmbeddedType(i))
		}
		for i := 0; i < t.NumMethods(); i++ {
			m := t.Method(i)
			if !m.Exported() {
				continue
			}
			if w.owned(m, t) {
				return
			}
			w.typ(m.Type())
		}
	case *types.Union:
		for i := 0; i < t.Len(); i++ {
			w.typ(t.Term(i).Type())
		}
	case *types.TypeParam:
		w.typ(t.Constraint())
	}
}

func (w *walker) owned(obj types.Object, t types.Type) bool {
	if p := obj.Pkg(); p != nil && isForbiddenPkg(p.Path()) {
		w.hit = fmt.Sprintf("%s (member %s of %s)", p.Path(), obj.Name(), t)
		return true
	}
	return false
}

// isForbiddenPkg reports whether path is a third-party module (e.g.
// github.com/aws/*, smithy-go, golang.org/x/sys/*, sibling *prims) or an
// internal package of this module (github.com/3leaps/storageprims/internal/*).
func isForbiddenPkg(path string) bool {
	if path == "" {
		return false
	}
	if path == module || strings.HasPrefix(path, module+"/") {
		return strings.Contains(path+"/", "/internal/")
	}
	first, _, _ := strings.Cut(path, "/")
	return strings.Contains(first, ".")
}

func (w *walker) constraints(l *types.TypeParamList) {
	for i := 0; i < l.Len(); i++ {
		w.typ(l.At(i).Constraint())
	}
}

func (w *walker) tuple(t *types.Tuple) {
	for i := 0; i < t.Len(); i++ {
		w.typ(t.At(i).Type())
	}
}
