// Package scrapepath implements the pg-go-vet "scrapepath" rule: a whole-module
// check that nothing a metrics scrape runs can block.
//
// It loads a module with go/packages, builds SSA plus a VTA call graph, finds
// metrics roots (R1-R4), and reports slow sinks reachable from them (SP1). It
// also requires each package that holds a root to carry an untagged scrapetest
// test (SP2), and honors the //scrapepath:offpath directive. The retired
// //scrapepath:bounded directive is reported as invalid and suppresses
// nothing.
//
// # Choices the design leaves open
//
// The three details below are this package's own and are stated here so its
// consumers read them from the landed code.
//
//   - The command's main package is cmd/pg-go-vet (a mkGoApp build uses
//     subPackages = [ "cmd/pg-go-vet" ]).
//   - A text diagnostic starts with a "file:line:col: " position (the file
//     relative to the directory the command runs in, slash separated) and then
//     "scrapepath: ...". With -json the same data is a JSON array of
//     objects with the fields file, line, col, kind ("sp1", "sp2" or
//     "directive"), message, and, for sp1, root, path (the function names from
//     root to sink) and sink.
//   - When a path crosses a function value handed to a dependency without a
//     body (sync.Once.Do, sort.Slice, ...), the function value counts as
//     called and the path leaves static code at the module-local call
//     expression that passes the value to the dependency; that call is where
//     the diagnostic is reported.
//
// # Directives
//
// A comment on the reported line or the line above:
//
//	//scrapepath:offpath test=<TestName> <reason>
//
// is valid only with a non-empty reason and a <TestName> defined in an
// untagged _test.go file in the same directory. Invalid or unused directives
// are themselves reported.
package scrapepath
