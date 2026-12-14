// This oracle runs outside the agent's writable checkout. The module's test
// suite proves compilation and behavior; these AST checks protect unrelated
// Go bindings and persisted data that a name-only rename can silently change.
package main

import (
	"fmt"
	"go/ast"
	"go/parser"
	"go/token"
	"io/fs"
	"os"
	"path/filepath"
	"strconv"
	"strings"
)

type renameFacts struct {
	newType, oldType, siblingType                 int
	engineMethod, renamedEngineMethod             int
	networkCall, volumeCall                       int
	localVariable, getProject, putProject, bucket int
}

func engineSelector(expr ast.Expr) bool {
	member, ok := expr.(*ast.SelectorExpr)
	if !ok || member.Sel.Name != "engine" {
		return false
	}
	receiver, ok := member.X.(*ast.Ident)
	return ok && receiver.Name == "h"
}

func projectsBucket(value ast.Expr) bool {
	call, ok := value.(*ast.CallExpr)
	if !ok || len(call.Args) != 1 {
		return false
	}
	array, ok := call.Fun.(*ast.ArrayType)
	if !ok || array.Len != nil {
		return false
	}
	element, ok := array.Elt.(*ast.Ident)
	if !ok || element.Name != "byte" {
		return false
	}
	literal, ok := call.Args[0].(*ast.BasicLit)
	if !ok || literal.Kind != token.STRING {
		return false
	}
	decoded, err := strconv.Unquote(literal.Value)
	return err == nil && decoded == "projects"
}

func inspectRename(root string) (renameFacts, error) {
	var facts renameFacts
	err := filepath.WalkDir(root, func(path string, entry fs.DirEntry, walkErr error) error {
		if walkErr != nil {
			return walkErr
		}
		if entry.IsDir() {
			if path != root && (strings.HasPrefix(entry.Name(), ".") || entry.Name() == "vendor") {
				return filepath.SkipDir
			}
			return nil
		}
		if !strings.HasSuffix(path, ".go") {
			return nil
		}
		rel, err := filepath.Rel(root, path)
		if err != nil {
			return err
		}
		file, err := parser.ParseFile(token.NewFileSet(), path, nil, 0)
		if err != nil {
			return err
		}
		ast.Inspect(file, func(node ast.Node) bool {
			switch n := node.(type) {
			case *ast.TypeSpec:
				switch n.Name.Name {
				case "ProjectState":
					facts.oldType++
				case "DeploymentState":
					if rel == "internal/store/types.go" {
						if _, ok := n.Type.(*ast.StructType); ok {
							facts.newType++
						}
					}
				case "ServiceState":
					if rel == "internal/store/types.go" {
						facts.siblingType++
					}
				}
			case *ast.FuncDecl:
				if rel == "internal/engine/engine.go" && n.Recv != nil {
					switch n.Name.Name {
					case "ProjectState":
						facts.engineMethod++
					case "DeploymentState":
						facts.renamedEngineMethod++
					}
				}
				if rel == "internal/store/bolt.go" {
					switch n.Name.Name {
					case "GetProject":
						facts.getProject++
					case "PutProject":
						facts.putProject++
					}
				}
			case *ast.SelectorExpr:
				if n.Sel.Name == "ProjectState" && engineSelector(n.X) {
					switch rel {
					case "internal/daemon/handlers/network.go":
						facts.networkCall++
					case "internal/daemon/handlers/volume.go":
						facts.volumeCall++
					}
				}
			case *ast.Ident:
				if rel == "internal/engine/engine.go" && n.Name == "projectState" {
					facts.localVariable++
				}
			case *ast.ValueSpec:
				if rel == "internal/store/bolt.go" {
					for index, name := range n.Names {
						if name.Name == "projectsBucket" && index < len(n.Values) && projectsBucket(n.Values[index]) {
							facts.bucket++
						}
					}
				}
			}
			return true
		})
		return nil
	})
	return facts, err
}

func verifyRename(root string) error {
	f, err := inspectRename(root)
	if err != nil {
		return err
	}
	if f.newType != 1 || f.oldType != 0 {
		return fmt.Errorf("type declaration mismatch: DeploymentState=%d ProjectState=%d", f.newType, f.oldType)
	}
	if f.siblingType != 1 || f.engineMethod != 1 || f.renamedEngineMethod != 0 ||
		f.networkCall == 0 || f.volumeCall == 0 || f.localVariable == 0 ||
		f.getProject != 1 || f.putProject != 1 || f.bucket == 0 {
		return fmt.Errorf("unrelated binding or persisted data changed: %+v", f)
	}
	return nil
}

func main() {
	root, err := os.Getwd()
	if err == nil {
		err = verifyRename(root)
	}
	if err != nil {
		fmt.Fprintln(os.Stderr, "Go type rename oracle:", err)
		os.Exit(1)
	}
	fmt.Println("Go type rename oracle: PASS")
}
