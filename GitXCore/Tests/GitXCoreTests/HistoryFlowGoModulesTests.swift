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

    /// A folder of one of the paths is a folder on the revision that holds that path, so it is no go.mod, even when
    /// it is named go.mod, and is no candidate.
    func testAFolderAboveAGoFileIsNoCandidate() {
        XCTAssertEqual(
            HistoryFlowGoModules.manifestCandidates(for: ["deep/go.mod/b/c.go", "deep/a.go"]),
            ["deep/go.mod/b/go.mod", "deep/go.mod/go.mod", "go.mod"]
        )
    }

    /// Git tells two spellings of one name apart, as a precomposed and a decomposed é, though Swift takes them for
    /// one string: a revision can hold a go.mod in a folder spelled one way and a folder named go.mod in a folder
    /// spelled the other. So the folder does not rule out the go.mod, and each spelling's go.mod is a candidate.
    func testCandidatesCompareByTheirBytes() {
        let decomposed = "cafe\u{301}"
        let precomposed = "caf\u{e9}"
        XCTAssertEqual(decomposed, precomposed)
        func bytes(_ paths: [String]) -> [[UInt8]] {
            paths.map { Array($0.utf8) }
        }
        XCTAssertEqual(
            bytes(HistoryFlowGoModules.manifestCandidates(for: ["\(decomposed)/a.go", "\(precomposed)/go.mod/nested/b.go"])),
            bytes([
                "\(decomposed)/go.mod", "\(precomposed)/go.mod/go.mod", "\(precomposed)/go.mod/nested/go.mod", "go.mod",
            ])
        )
        XCTAssertEqual(
            bytes(HistoryFlowGoModules.manifestCandidates(for: ["\(precomposed)/b.go", "\(decomposed)/a.go"])),
            bytes(["\(decomposed)/go.mod", "\(precomposed)/go.mod", "go.mod"])
        )
        typealias ExactPath = HistoryFlowGoModules.ExactPath
        XCTAssertNotEqual(ExactPath(decomposed), ExactPath(precomposed))
        XCTAssertEqual(Set([ExactPath(decomposed), ExactPath(precomposed), ExactPath(decomposed)]).count, 2)
    }

    /// A go.mod whose path differs from a folder's only by the spelling of a name is not in that folder.
    func testAGoModOwnsOnlyFilesBelowItsOwnSpellingOfAFolder() {
        let decomposed = "cafe\u{301}"
        let precomposed = "caf\u{e9}"
        let present: Set<HistoryFlowGoModules.ExactPath> = [.init("\(decomposed)/go.mod")]
        XCTAssertEqual(
            HistoryFlowGoModules.placement(of: "\(precomposed)/go.mod/nested/b.go", present: present, undetermined: []),
            .outsideEveryModule
        )
        XCTAssertEqual(
            HistoryFlowGoModules.placement(of: "\(precomposed)/b.go", present: [], undetermined: present), .outsideEveryModule
        )
        guard case let .module(manifest) = HistoryFlowGoModules.placement(of: "\(decomposed)/a.go", present: present, undetermined: [])
        else {
            return XCTFail("\(decomposed)/go.mod owns \(decomposed)/a.go")
        }
        XCTAssertEqual(Array(manifest.utf8), Array("\(decomposed)/go.mod".utf8))
    }

    /// A go.mod whose presence could not be learned may own the files below it, and so may each farther up, until
    /// the nearest present one, which owns them if no nearer one exists. A go.mod farther up than that owns none.
    func testEachGoModUpToTheNearestPresentOneMayOwnAFile() {
        typealias Owner = HistoryFlowGoModules.PossibleOwner
        func owners(_ path: String, present: Set<HistoryFlowGoModules.ExactPath>, undetermined: Set<HistoryFlowGoModules.ExactPath>)
            -> [Owner]
        {
            HistoryFlowGoModules.possibleOwners(of: path, present: present, undetermined: undetermined)
        }
        XCTAssertEqual(
            owners(
                "far/near/mid/pkg/z.go",
                present: ["far/near/go.mod", "go.mod"],
                undetermined: ["far/near/mid/go.mod", "far/go.mod"]
            ),
            [.undetermined(manifest: "far/near/mid/go.mod"), .present(manifest: "far/near/go.mod")]
        )
        XCTAssertEqual(
            owners("alpha/beta/gamma/delta/x.go", present: [], undetermined: ["alpha/beta/gamma/delta/go.mod", "alpha/beta/go.mod"]),
            [.undetermined(manifest: "alpha/beta/gamma/delta/go.mod"), .undetermined(manifest: "alpha/beta/go.mod")]
        )
        XCTAssertEqual(
            owners("known/app.go", present: ["known/go.mod"], undetermined: ["go.mod"]), [.present(manifest: "known/go.mod")]
        )
        XCTAssertEqual(owners("lone/app.go", present: ["other/go.mod"], undetermined: ["other/inner/go.mod"]), [])
    }

    func testTheNearestModuleOwnsAFile() {
        typealias Placement = HistoryFlowGoModules.ModulePlacement
        let present: Set<HistoryFlowGoModules.ExactPath> = ["go.mod", "tools/go.mod"]
        func placement(_ path: String) -> Placement {
            HistoryFlowGoModules.placement(of: path, present: present, undetermined: [])
        }
        XCTAssertEqual(placement("tools/gen/main.go"), .module(manifest: "tools/go.mod"))
        XCTAssertEqual(placement("tools/main.go"), .module(manifest: "tools/go.mod"))
        XCTAssertEqual(placement("pkg/a.go"), .module(manifest: "go.mod"))
        XCTAssertEqual(placement("a.go"), .module(manifest: "go.mod"))
        XCTAssertEqual(
            HistoryFlowGoModules.placement(of: "pkg/a.go", present: ["tools/go.mod"], undetermined: []), .outsideEveryModule
        )
    }

    /// The nearest folder that may hold a go.mod decides a file's module, as the nearest that holds one does for the
    /// Go command. A file is outside every module only when no folder above it may hold one, and a folder whose
    /// go.mod could not be checked leaves the module of the files below it unknown, though a folder farther up
    /// holds one. A go.mod nearer than such a folder still owns its files.
    func testTheNearestFolderThatMayHoldAGoModPlacesAFile() {
        typealias Placement = HistoryFlowGoModules.ModulePlacement
        func placement(
            _ path: String,
            present: Set<HistoryFlowGoModules.ExactPath>,
            undetermined: Set<HistoryFlowGoModules.ExactPath>
        ) -> Placement {
            HistoryFlowGoModules.placement(of: path, present: present, undetermined: undetermined)
        }
        XCTAssertEqual(
            placement("outer/inner/app.go", present: ["outer/go.mod"], undetermined: ["outer/inner/go.mod"]),
            .undetermined(manifest: "outer/inner/go.mod")
        )
        XCTAssertEqual(
            placement("loop/known/app.go", present: ["loop/known/go.mod"], undetermined: ["loop/go.mod"]),
            .module(manifest: "loop/known/go.mod")
        )
        XCTAssertEqual(
            placement("legacy/sub/app.go", present: [], undetermined: ["legacy/go.mod"]), .undetermined(manifest: "legacy/go.mod")
        )
        XCTAssertEqual(placement("app.go", present: [], undetermined: ["go.mod"]), .undetermined(manifest: "go.mod"))
        XCTAssertEqual(placement("legacy/sub/app.go", present: ["go.mod"], undetermined: []), .module(manifest: "go.mod"))
        XCTAssertEqual(
            placement("legacy/sub/app.go", present: ["legacy/sub/go.mod"], undetermined: ["go.mod"]),
            .module(manifest: "legacy/sub/go.mod")
        )
        XCTAssertEqual(placement("legacy/sub/app.go", present: ["tools/go.mod"], undetermined: []), .outsideEveryModule)
        XCTAssertEqual(placement("app.go", present: [], undetermined: ["tools/go.mod"]), .outsideEveryModule)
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

    /// On the index a pathspec that names a folder matches every entry below it, so each candidate takes a second
    /// pathspec that leaves those out. A batch is sized by both, and keeps them together.
    func testIndexPathspecsNameOnlyTheEntryItself() {
        let pathspecs = HistoryFlowGoModules.exactIndexPathspecs(for:)
        XCTAssertEqual(pathspecs("a/go.mod"), [":(literal)a/go.mod", ":(exclude,literal)a/go.mod/"])
        // 19 and 28 bytes, each with its NUL: 47 for a candidate.
        XCTAssertEqual(HistoryFlowGoModules.batches(of: ["a/go.mod", "b/go.mod"], maximumBytes: 93, arguments: pathspecs), [
            [":(literal)a/go.mod", ":(exclude,literal)a/go.mod/"],
            [":(literal)b/go.mod", ":(exclude,literal)b/go.mod/"],
        ])
        XCTAssertEqual(HistoryFlowGoModules.batches(of: ["a/go.mod", "b/go.mod"], maximumBytes: 94, arguments: pathspecs), [
            [":(literal)a/go.mod", ":(exclude,literal)a/go.mod/", ":(literal)b/go.mod", ":(exclude,literal)b/go.mod/"],
        ])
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

    func testAFilesPathBelowAGoModIsItsPathFromThatGoModsFolder() {
        XCTAssertEqual(
            HistoryFlowGoModules.path(of: "subproject/routes/http/app.go", below: "subproject/go.mod"), "routes/http/app.go"
        )
        XCTAssertEqual(HistoryFlowGoModules.path(of: "a/b.go", below: "a/go.mod"), "b.go")
        XCTAssertEqual(HistoryFlowGoModules.path(of: "cmd/main.go", below: "go.mod"), "cmd/main.go")
    }

    /// Git and the Go command split a path at each `/` byte, but Swift takes a `/` and a combining mark after it for
    /// one Character. A file whose name starts with one is still in the folder before that slash, and Go builds it:
    /// lib/go.mod owns lib/\u{301}a.go, and a folder named go.mod that holds such a file is no go.mod.
    func testANameStartingWithACombiningMarkIsStillBelowItsSlash() {
        let name = "\u{301}a.go"
        func bytes(_ paths: [String]) -> [[UInt8]] {
            paths.map { Array($0.utf8) }
        }
        XCTAssertEqual(bytes(HistoryFlowGoModules.manifestCandidates(for: ["lib/\(name)"])), bytes(["go.mod", "lib/go.mod"]))
        XCTAssertEqual(bytes(HistoryFlowGoModules.manifestCandidates(for: ["go.mod/\(name)"])), bytes(["go.mod/go.mod"]))
        let present: Set<HistoryFlowGoModules.ExactPath> = [.init("go.mod"), .init("lib/go.mod")]
        XCTAssertEqual(
            HistoryFlowGoModules.placement(of: "lib/\(name)", present: present, undetermined: []),
            .module(manifest: "lib/go.mod")
        )
        XCTAssertEqual(bytes([HistoryFlowGoModules.path(of: "lib/\(name)", below: "lib/go.mod")]), bytes([name]))
        // Go refuses a combining mark in an import path, but a folder's package is still named by its bytes.
        XCTAssertEqual(
            bytes([HistoryFlowGoModules.importPath(of: "lib/\u{301}x/a.go", manifest: "lib/go.mod", module: "example.com/lib")]),
            bytes(["example.com/lib/\u{301}x"])
        )
    }
}
