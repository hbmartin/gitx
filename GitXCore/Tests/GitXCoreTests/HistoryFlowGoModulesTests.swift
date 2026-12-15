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

    func testTheModuleLineNamesTheModule() {
        XCTAssertEqual(HistoryFlowGoModules.moduleName(in: "// comment\nmodule example.com/m\n\ngo 1.22\n"), "example.com/m")
        XCTAssertEqual(HistoryFlowGoModules.moduleName(in: "module \"example.com/quoted\"\n"), "example.com/quoted")
        XCTAssertEqual(HistoryFlowGoModules.moduleName(in: "module `example.com/raw`\r\n"), "example.com/raw")
        XCTAssertEqual(HistoryFlowGoModules.moduleName(in: "module\nmodule example.com/late\n"), "example.com/late")
        XCTAssertNil(HistoryFlowGoModules.moduleName(in: "go 1.22\nrequire example.com/x v1.0.0\n"))
        XCTAssertNil(HistoryFlowGoModules.moduleName(in: "module \"\"\n"))
        XCTAssertNil(HistoryFlowGoModules.moduleName(in: ""))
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
