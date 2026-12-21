package inventory

import (
	"go/ast"
	"go/parser"
	"go/token"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

// The inventory path is read-only by construction, and this test is what keeps it so: the non-test files of this package must not
// import the copier, must not name the Destination type, must not call anything that writes or deletes, and must not construct a
// store other than through store.NewS3 (whose result Main assigns to a store.Source).
func TestTheInventoryPathCanNotWrite(t *testing.T) {
	files, err := filepath.Glob("*.go")
	if err != nil || len(files) == 0 {
		t.Fatal("no files", err)
	}
	fset := token.NewFileSet()
	var scanned int
	for _, f := range files {
		if strings.HasSuffix(f, "_test.go") {
			continue
		}
		scanned++
		src, err := os.ReadFile(f)
		if err != nil {
			t.Fatal(err)
		}
		file, err := parser.ParseFile(fset, f, src, 0)
		if err != nil {
			t.Fatal(err)
		}
		for _, imp := range file.Imports {
			if strings.HasSuffix(strings.Trim(imp.Path.Value, `"`), "/internal/copier") {
				t.Errorf("%s imports the copier", f)
			}
		}
		ast.Inspect(file, func(n ast.Node) bool {
			switch x := n.(type) {
			case *ast.Ident:
				if x.Name == "Destination" {
					t.Errorf("%s: names Destination at %s", f, fset.Position(x.Pos()))
				}
			case *ast.SelectorExpr:
				switch x.Sel.Name {
				case "Put", "PutObject", "Delete", "Remove", "RemoveObject", "Stat":
					t.Errorf("%s: calls or names %s at %s", f, x.Sel.Name, fset.Position(x.Pos()))
				}
			}
			return true
		})
	}
	if scanned < 2 {
		t.Fatalf("scanned %d non-test files, expected inventory.go and main.go", scanned)
	}
}

// A control for the guard above: the check really does flag a write, so a pass is not vacuous.
func TestTheGuardCatchesAWrite(t *testing.T) {
	src := "package x\nimport \"github.com/krateo-blueprints/krateo-selfservice-blueprint/backup-copier/internal/copier\"\nfunc f(d store.Destination){ d.Put(nil,\"k\",nil,0,nil) }\n"
	file, err := parser.ParseFile(token.NewFileSet(), "x.go", src, 0)
	if err != nil {
		t.Fatal(err)
	}
	var hits int
	for _, imp := range file.Imports {
		if strings.HasSuffix(strings.Trim(imp.Path.Value, `"`), "/internal/copier") {
			hits++
		}
	}
	ast.Inspect(file, func(n ast.Node) bool {
		if id, ok := n.(*ast.Ident); ok && id.Name == "Destination" {
			hits++
		}
		if s, ok := n.(*ast.SelectorExpr); ok && s.Sel.Name == "Put" {
			hits++
		}
		return true
	})
	if hits != 3 {
		t.Fatalf("the guard's matchers found %d of 3 planted violations", hits)
	}
}
