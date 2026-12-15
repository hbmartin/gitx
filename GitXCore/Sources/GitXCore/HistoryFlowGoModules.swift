import Foundation

/// Where a Go file's package import path comes from: the module its nearest
/// `go.mod` declares, plus the file's folder below that `go.mod`. FlowDelta
/// resolves calls between Go packages by these paths.
public enum HistoryFlowGoModules {
    /// Every `go.mod` that could own one of `paths`: one in each folder from
    /// the file's own up to the repository root, sorted and without repeats.
    public static func manifestCandidates(for paths: [String]) -> [String] {
        Set(paths.flatMap(manifestsAbove)).sorted()
    }

    /// The `go.mod` nearest to `path` among the ones a revision has, or nil
    /// when no folder above the file has one.
    public static func nearestManifest(for path: String, among present: Set<String>) -> String? {
        manifestsAbove(path).first(where: present.contains)
    }

    /// The module path a `go.mod` declares on its first `module` line, without
    /// quotes, or nil when it declares none.
    public static func moduleName(in manifest: String) -> String? {
        for line in manifest.split(whereSeparator: \.isNewline) {
            let words = line.split(whereSeparator: \.isWhitespace)
            guard words.first == "module", words.count > 1 else { continue }
            let module = words[1].trimmingCharacters(in: CharacterSet(charactersIn: "\"`"))
            return module.isEmpty ? nil : module
        }
        return nil
    }

    /// The import path of the package holding `path`, a file below the
    /// `go.mod` at `manifest` that declares `module`.
    public static func importPath(of path: String, manifest: String, module: String) -> String {
        let manifestFolder = String(manifest.dropLast("go.mod".count)).trimmingSuffix("/")
        let fileFolder = path.split(separator: "/", omittingEmptySubsequences: false).dropLast().joined(separator: "/")
        let relative = manifestFolder.isEmpty ? fileFolder : String(fileFolder.dropFirst(manifestFolder.count + 1))
        return relative.isEmpty ? module : module + "/" + relative
    }

    /// The `go.mod` paths from `path`'s own folder up to the repository root, nearest first.
    private static func manifestsAbove(_ path: String) -> [String] {
        var folders = path.split(separator: "/", omittingEmptySubsequences: false).dropLast()
        var manifests = [manifest(in: folders.joined(separator: "/"))]
        while !folders.isEmpty {
            folders.removeLast()
            manifests.append(manifest(in: folders.joined(separator: "/")))
        }
        return manifests
    }

    private static func manifest(in folder: String) -> String {
        folder.isEmpty ? "go.mod" : folder + "/go.mod"
    }
}

private extension String {
    func trimmingSuffix(_ suffix: String) -> String {
        hasSuffix(suffix) ? String(dropLast(suffix.count)) : self
    }
}
