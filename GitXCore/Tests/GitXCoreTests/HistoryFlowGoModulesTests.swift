import GitXCore
import XCTest

final class HistoryFlowGoModulesTests: XCTestCase {
    func testEveryFolderAboveAGoFileCouldHoldItsModule() {
        XCTAssertEqual(
            HistoryFlowGoModules.manifestCandidates(for: ["cmd/tool/main.go", "cmd/lib.go", "root.go"]),
            ["cmd/go.mod", "cmd/tool/go.mod", "go.mod"]
        )
        XCTAssertEqual(HistoryFlowGoModules.manifestCandidates(for: []), [])
    }

    func testTheNearestModuleOwnsAFile() {
        let present: Set = ["go.mod", "tools/go.mod"]
        XCTAssertEqual(HistoryFlowGoModules.nearestManifest(for: "tools/gen/main.go", among: present), "tools/go.mod")
        XCTAssertEqual(HistoryFlowGoModules.nearestManifest(for: "tools/main.go", among: present), "tools/go.mod")
        XCTAssertEqual(HistoryFlowGoModules.nearestManifest(for: "pkg/a.go", among: present), "go.mod")
        XCTAssertEqual(HistoryFlowGoModules.nearestManifest(for: "a.go", among: present), "go.mod")
        XCTAssertNil(HistoryFlowGoModules.nearestManifest(for: "pkg/a.go", among: ["tools/go.mod"]))
    }

    /// A file is outside every module only when Git or the working tree says no folder above it holds a go.mod:
    /// one whose presence could not be learned might own it.
    func testAFileIsOutsideEveryModuleOnlyWhenNoFolderAboveItMayHoldAGoMod() {
        XCTAssertTrue(HistoryFlowGoModules.isOutsideEveryModule("legacy/sub/app.go", present: ["tools/go.mod"], undetermined: []))
        XCTAssertTrue(HistoryFlowGoModules.isOutsideEveryModule("app.go", present: [], undetermined: ["tools/go.mod"]))
        XCTAssertFalse(HistoryFlowGoModules.isOutsideEveryModule("legacy/sub/app.go", present: ["go.mod"], undetermined: []))
        XCTAssertFalse(HistoryFlowGoModules.isOutsideEveryModule("legacy/sub/app.go", present: ["legacy/sub/go.mod"], undetermined: []))
        XCTAssertFalse(HistoryFlowGoModules.isOutsideEveryModule("legacy/sub/app.go", present: [], undetermined: ["legacy/go.mod"]))
        XCTAssertFalse(HistoryFlowGoModules.isOutsideEveryModule("app.go", present: [], undetermined: ["go.mod"]))
    }

    func testTheModuleLineNamesTheModule() {
        XCTAssertEqual(HistoryFlowGoModules.moduleName(in: "// comment\nmodule example.com/m\n\ngo 1.22\n"), "example.com/m")
        XCTAssertEqual(HistoryFlowGoModules.moduleName(in: "module \"example.com/quoted\"\n"), "example.com/quoted")
        XCTAssertEqual(HistoryFlowGoModules.moduleName(in: "module example.com/crlf\r\n"), "example.com/crlf")
        XCTAssertNil(HistoryFlowGoModules.moduleName(in: "go 1.22\nrequire example.com/x v1.0.0\n"))
        XCTAssertNil(HistoryFlowGoModules.moduleName(in: "module \"\"\n"))
        XCTAssertNil(HistoryFlowGoModules.moduleName(in: ""))
    }

    /// The Go command reads go.mod with its own lexer, and these forms all
    /// declare a module it accepts.
    func testTheModuleDirectiveIsReadAsGoReadsIt() {
        XCTAssertEqual(HistoryFlowGoModules.moduleName(in: "module (\n\texample.com/block\n)\n"), "example.com/block")
        XCTAssertEqual(HistoryFlowGoModules.moduleName(in: "module(\n\t\"example.com/block\" // the module\n)\n"), "example.com/block")
        XCTAssertEqual(HistoryFlowGoModules.moduleName(in: "module (\n\n// first\n\texample.com/later\n)\n"), "example.com/later")
        XCTAssertEqual(HistoryFlowGoModules.moduleName(in: "module example.com/m// trailing\n"), "example.com/m")
        XCTAssertEqual(HistoryFlowGoModules.moduleName(in: "module \"example.com/m\"//trailing\n"), "example.com/m")
        XCTAssertEqual(HistoryFlowGoModules.moduleName(in: "module \"example.com/\\u006d\\x2fq\"\n"), "example.com/m/q")
        XCTAssertEqual(HistoryFlowGoModules.moduleName(in: "go 1.22 // module example.com/no\nmodule example.com/yes\n"), "example.com/yes")
        XCTAssertNil(HistoryFlowGoModules.moduleName(in: "// module example.com/commented\n"))
        XCTAssertNil(HistoryFlowGoModules.moduleName(in: "module (\n)\n"))
        XCTAssertNil(HistoryFlowGoModules.moduleName(in: "module \"example.com/unterminated\n"))
        XCTAssertNil(HistoryFlowGoModules.moduleName(in: "module \"bad\\qescape\"\n"))
        XCTAssertNil(HistoryFlowGoModules.moduleName(in: "module example.com/a example.com/b\n"))
        XCTAssertNil(HistoryFlowGoModules.moduleName(in: "modulex example.com/m\n"))
    }

    /// The go command checks a module path as an import path before it
    /// loads the module (`module.CheckImportPath`); these were checked with
    /// `go list -m` (Go 1.27).
    func testAModulePathGoRefusesDeclaresNoModule() {
        let accepted = ["example.com/m", "a/b", "x", ".x/y", "example.com/.hidden", "example.com/a+b", "example.com/a~b",
                        "example.com/a~1b", "example.com/com0", "example.com/lpt0", "example.com/x.con", "example.com/com10"]
        for path in accepted {
            XCTAssertEqual(HistoryFlowGoModules.moduleName(in: "module \"\(path)\"\n"), path)
        }
        let refused = [
            #"example.com/m/\"q\""#, "example.com/a~1", "example.com/~1", "example.com/con", "example.com/con.x",
            "example.com/AUX", "example.com/x.", "-lead/x", "example.com/./x", "example.com/...", "example.com//x",
            "example.com/x/", "/x", "example.com/ü", "example.com/a:b", "example.com/a b", "example.com/a\\tb",
        ]
        for path in refused {
            XCTAssertNil(HistoryFlowGoModules.moduleName(in: "module \"\(path)\"\n"), path)
        }
    }

    /// Each numeric escape reads only its own digits, so a token of many
    /// escapes decodes in one pass rather than rescanning its remainder.
    func testManyNumericEscapesDecodeInOnePass() {
        let count = 40000
        let manifest = "module \"" + String(repeating: #"\x61"#, count: count) + "\"\n"
        let start = Date()
        XCTAssertEqual(HistoryFlowGoModules.moduleName(in: manifest), String(repeating: "a", count: count))
        XCTAssertLessThan(Date().timeIntervalSince(start), 2)
    }

    /// The Go command refuses these go.mod files, so they declare no module.
    func testAModuleDirectiveGoRefusesDeclaresNoModule() {
        XCTAssertNil(HistoryFlowGoModules.moduleName(in: "module `example.com/raw`\n"), "Go reserves backquotes")
        XCTAssertNil(HistoryFlowGoModules.moduleName(in: "module exa'mple\n"), "Only a double-quoted path may hold a quote")
        XCTAssertNil(HistoryFlowGoModules.moduleName(in: "module\nmodule example.com/late\n"), "A module directive needs a path")
        XCTAssertNil(HistoryFlowGoModules.moduleName(in: "module example.com/m\nmodule example.com/n\n"), "Repeated")
        XCTAssertNil(HistoryFlowGoModules.moduleName(in: "module (\n\texample.com/a\n\texample.com/b\n)\n"), "Repeated in a block")
        XCTAssertNil(HistoryFlowGoModules.moduleName(in: "module /*c*/ x\n"), "go.mod has only // comments")
        XCTAssertNil(HistoryFlowGoModules.moduleName(in: "module (\n\texample.com/m\n"), "An unclosed block")
    }

    /// A double-quoted path is unquoted as Go's `strconv.Unquote` does, and
    /// one it cannot unquote declares no module. Other directives, blocks and
    /// punctuation around the module directive are read past.
    func testGoStringEscapesAndOtherDirectivesAreReadAsGoReadsThem() {
        XCTAssertEqual(HistoryFlowGoModules.moduleName(in: #"module "a\101\U00000062\x2e\u0063""#), "aAb.c")
        XCTAssertNil(HistoryFlowGoModules.moduleName(in: #"module "a\101\U0001F600\tb""#), "Decodes to a path Go refuses")
        XCTAssertNil(HistoryFlowGoModules.moduleName(in: #"module "a\u+062""#), "Escape digits take no sign")
        XCTAssertNil(HistoryFlowGoModules.moduleName(in: #"module "a\x+6""#), "Escape digits take no sign")
        XCTAssertNil(HistoryFlowGoModules.moduleName(in: #"module "\777""#), "An octal escape is one byte")
        XCTAssertNil(HistoryFlowGoModules.moduleName(in: #"module "\uD800""#), "A surrogate is not a character")
        XCTAssertNil(HistoryFlowGoModules.moduleName(in: #"module "\x4""#), "A short hex escape")
        XCTAssertNil(HistoryFlowGoModules.moduleName(in: #"module "\'""#), "Go has no \\' in double quotes")
        XCTAssertNil(HistoryFlowGoModules.moduleName(in: "module \"no end"))
        XCTAssertNil(HistoryFlowGoModules.moduleName(in: "module \"trailing\\"))
        XCTAssertNil(HistoryFlowGoModules.moduleName(in: "module \u{7}bell\n"), "Go's lexer refuses an unprintable character")
        XCTAssertEqual(
            HistoryFlowGoModules.moduleName(in: "require (\n\tmodule v1.0.0\n)\nmodule example.com/m\nretract [v1.0.0, v1.0.5]\n"),
            "example.com/m"
        )
    }

    /// The manifest lookup runs `git ls-tree` with every candidate as an
    /// argument; batches keep each command's arguments within `maximumBytes`,
    /// counting each argument's terminating NUL, and keep the order.
    func testManifestCandidatesAreBatchedByArgumentBytes() {
        XCTAssertEqual(HistoryFlowGoModules.batches(of: ["a/go.mod", "b/go.mod", "c/go.mod"], maximumBytes: 18), [
            ["a/go.mod", "b/go.mod"], ["c/go.mod"],
        ])
        XCTAssertEqual(HistoryFlowGoModules.batches(of: ["long/path/go.mod", "go.mod"], maximumBytes: 8), [
            ["long/path/go.mod"], ["go.mod"],
        ], "An argument longer than the limit goes alone")
        XCTAssertEqual(HistoryFlowGoModules.batches(of: [], maximumBytes: 8), [])
        let many = (0 ..< 1000).map { "folder\($0)/" + String(repeating: "x", count: 200) + "/go.mod" }
        let batches = HistoryFlowGoModules.batches(of: many, maximumBytes: HistoryFlowGoModules.maximumArgumentBytes)
        XCTAssertEqual(batches.flatMap(\.self), many)
        XCTAssertTrue(batches.allSatisfy { $0.reduce(0) { $0 + $1.utf8.count + 1 } <= HistoryFlowGoModules.maximumArgumentBytes })
        XCTAssertGreaterThan(batches.count, 1)
    }

    func testAPackagesImportPathIsItsFolderBelowTheModule() {
        XCTAssertEqual(HistoryFlowGoModules.importPath(of: "main.go", manifest: "go.mod", module: "example.com/m"), "example.com/m")
        XCTAssertEqual(
            HistoryFlowGoModules.importPath(of: "pkg/util/a.go", manifest: "go.mod", module: "example.com/m"),
            "example.com/m/pkg/util"
        )
        XCTAssertEqual(HistoryFlowGoModules.importPath(of: "tools/a.go", manifest: "tools/go.mod", module: "tools"), "tools")
        XCTAssertEqual(
            HistoryFlowGoModules.importPath(of: "tools/gen/a.go", manifest: "tools/go.mod", module: "example.com/tools"),
            "example.com/tools/gen"
        )
    }
}
