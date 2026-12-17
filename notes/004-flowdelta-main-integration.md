# FlowDelta main (0.4 development) GitX integration

Date: 2026-12-15

GitX moves from FlowDelta revision `9bde3f6e` to `main` at [`2f68c666`](https://github.com/hbmartin/FlowDelta/tree/2f68c666871a7311ba0c2f95d95a6888972aac6b) and then to [`91e74e6c`](https://github.com/hbmartin/FlowDelta/tree/91e74e6cb4ecc7872c66a4720932ba81067a2b57), which adds a Thread Sanitizer fix and two rounds of Rust fixes. `9bde3f6e` was 19 commits past 0.3.2, and `2f68c666` is about 850 commits past it. That span includes FlowDelta's M4 work, which is to ship as 0.4.0, and Rust support. No release is tagged yet, so the project still requires a full revision, which `scripts/check_flowdelta_boundary.py` accepts as an exact pin. FlowDelta's own validation of this work is in its [M4 implementation record](https://github.com/hbmartin/FlowDelta/blob/2f68c666871a7311ba0c2f95d95a6888972aac6b/notes/018-m4-implementation.md), its [M4 validation record](https://github.com/hbmartin/FlowDelta/blob/2f68c666871a7311ba0c2f95d95a6888972aac6b/notes/019-m4-validation.md) and its [Rust and Go design record](https://github.com/hbmartin/FlowDelta/blob/2f68c666871a7311ba0c2f95d95a6888972aac6b/notes/020-rust-go-design.md).

## What changed in GitX

- **A FlowDelta fix.** At `2f68c666`, FlowDeltaGit sends a mutable array into four `async let`s. A thread-sanitized build rejects that, so GitX's Thread Sanitizer plan stopped at compile time. [hbmartin/FlowDelta#83](https://github.com/hbmartin/FlowDelta/pull/83) sends immutable copies instead. GitX pinned that branch's head, `61e6a7dc`, until the PR merged. It now pins `main` at `91e74e6c`, which also has the Rust dispatch and Cargo fixes of #82 and their review fixes in #84. Those change only how FlowDelta analyzes Rust.

- **Pins.** `Package.resolved` moves tree-sitter-go from 0.23.4 to 0.25.0 and adds tree-sitter-rust 0.24.2. GitX still links only Core, Analysis, Git, UI and Export.
- **Languages.** The Flow tab now analyzes Rust. The "no files Flow can analyze" message lists FlowDelta's languages, so it names Rust without a GitX change.
- **Saved review choices.** FlowDelta reports two more explicit choices: Collapse Unchanged and the coverage marks. GitX saves them like the others, as `PBHistoryFlowCollapsesUnchanged` and `PBHistoryFlowShowsCoverage`, both off by default. It restores them as host changes when it shows the next report, so restoring them never saves them again.
- **Go packages.** FlowDelta resolves calls between Go packages by each file's import path. GitX's revision provider now gives each Go file the import path that FlowDelta's own provider gives it. It takes the module declared by the nearest `go.mod` at the same revision and adds the file's folder below that `go.mod`. It reads only the `go.mod` files that could own a changed Go file. A `go.mod` larger than the blob limit gives its files no import path. The path logic is `GitXCore.HistoryFlowGoModules`.
- **Not filled.** FlowDelta's own provider also gives snapshots two kinds of context from unchanged files: re-exports between JavaScript and TypeScript modules, and Rust's module tree. Both are `package` API in FlowDelta, so GitX's provider cannot attach them. Without them, a call through an unchanged re-export or an unchanged Rust module resolves less precisely. Filling them would need FlowDelta to make that context public.

## Follow-ups after #199

A review of #198 and #199 found gaps in the Go metadata, and GitX then adopted more of FlowDelta `main`.

- **Go metadata.** A `go.mod` Git lists but cannot read, as in a partial clone whose remote is unavailable, now gives its files no import path; it no longer fails the comparison. The `go.mod` lookups run in batches of at most 128 KiB of arguments, since 500 deeply nested files could pass macOS's 1 MiB limit. `HistoryFlowGoModules.moduleName(in:)` reads the `module` directive with a lexer that follows the Go command's own `modfile` package, checked against `go mod edit -json`. It handles block form, `//` comments with or without a space before them, and escaped quoted paths. FlowDelta's own `goModuleName` still reads by words.
- **Source gutter.** Each file now carries its `git diff -U0`, run with FlowDelta's own options. The gutter marks changed lines outside functions, such as imports, and where lines were deleted. A failed or oversized diff, or one of Git LFS pointers that a stored object stands in for, leaves the gutter to the function deltas. (After #200 the patch is made from the analyzed texts instead; see below.)
- **Uncommitted changes.** Selecting the Uncommitted Changes row reviews it in the Flow tab, using FlowDelta's `RevisionIdentity.index` and `.workingTree`. View ▸ Flow Review ▸ Uncommitted Changes chooses what is compared, saved as `PBHistoryFlowUncommittedScope`:
  - All Changes, the default, compares HEAD with the working tree. Untracked files that are not ignored count as added.
  - Staged Changes compares HEAD with the index.
  - Unstaged Changes compares the index with the working tree.

  Working tree files are read as FlowDelta's `WorkingTreeReader` reads them:
  - a symbolic link is read as its target path;
  - any other file that is not a regular file is left out with a warning;
  - the size is checked before and after the read.

  Other cases:
  - Files with unresolved conflicts are left out with a warning.
  - Before the first commit, HEAD is the empty tree.
  - The review reloads after each index refresh. The old review stays on screen until the new one is ready, and stays as it is, walkthrough and all, when nothing changed.
- **Coverage.** View ▸ Flow Review ▸ Load Coverage… reads an LCOV tracefile or a Go cover profile, up to 64 MiB, off the main actor. Coverage is kept for the History window until Clear Coverage.
  - It applies only when the target under review is the working tree, the index or HEAD, the code the tests ran against. Elsewhere Show Coverage stays disabled.
  - LCOV paths are rooted in the working directory; Go profiles in the module that the root `go.mod` declares.
  - `HistoryFlowCoveragePolicy` holds both rules.
  - After #200 coverage is bound to the text it describes instead; see below.
  - FlowDelta builds the report and enables its own Coverage toggle once the coverage matches the report on screen.
- **Paths and analysis.** After each report and noise change, GitX gives FlowDelta the report's changed paths, built off the main actor. FlowDelta shows them in its Paths pop-up. Analysis uses `analyzeConcurrently`, which encodes the same report and stops when the selection moves.
- **Menu.** View ▸ Flow Review gains:
  - Collapse Unchanged and Show Coverage;
  - End Walkthrough;
  - Zoom In, Zoom Out, Actual Size and Zoom to Fit;
  - Load Coverage… and Clear Coverage;
  - the Uncommitted Changes submenu;
  - Copy As ▸ Pull Request Comment, rendered by `PullRequestCommentExporter`.

  The menu state comes from `HistoryFlowCommandPolicy` in GitXCore.
- **Still unused.** GitX does not yet offer:
  - interdiff;
  - stack planning;
  - conflict preview;
  - SCIP import;
  - the SARIF and review-comment exports.
- **For FlowDelta.** A note listing follow-ups for FlowDelta (hbmartin/FlowDelta#85) was closed unmerged. [hbmartin/FlowDelta#88](https://github.com/hbmartin/FlowDelta/pull/88) has since delivered most of them:
  - `GoModFile`, which reads `go.mod` as the Go command does;
  - coverage stamps, which name a revision and each file's source digest, so FlowDelta can tell stale coverage and say why coverage is unknown;
  - the public `GitUnifiedDiffCommand`.

  The snapshot context is still `package`-only. GitX uses `GitUnifiedDiffCommand.options` (see below), but not yet the others.

## Follow-ups after #200

A review of #200 found gaps in the source gutter, the uncommitted scopes, coverage and the `gitx` tool. Three of the causes were in FlowDelta.

- **FlowDelta.** [hbmartin/FlowDelta#87](https://github.com/hbmartin/FlowDelta/pull/87) fixes them. Its review found that blank lines could skip the parsers' cancellation checks, and [hbmartin/FlowDelta#90](https://github.com/hbmartin/FlowDelta/pull/90) checks on every line read or expanded. GitX pins `main` at [`62023195`](https://github.com/hbmartin/FlowDelta/tree/620231951cae9b55324efb986ca82e8590019482), which also has #88 and #89's Rust fixes.
  - `UnifiedDiffParser` keeps every hunk of a patch whose source uses CRLF.
  - Coverage parsing takes `CoverageParseLimits`, which bound all Go blocks together, and stops when cancelled.
  - The Coverage toggle counts changes whose coverage is unknown.
- **Changed files.**
  - Type changes, such as a file that became a symbolic link, are compared in every scope and between commits.
  - In All Changes, an untracked file that is a staged rename's source splits the rename: the new path is an addition, and the source is compared with its file on disk.
  - A restored source whose bytes are unchanged is left out. A change of Unicode normalization alone still counts.
  - The rule is `HistoryFlowChangeSet.reconciling(untracked:with:isAnalyzable:)`.
- **Source gutter.** Each file's patch is made from the two texts handed to FlowDelta, as FlowDelta's own `diffAgainstDisk` does.
  - The texts are written to a private folder and compared with `git diff --no-index`, with no filters, conversions or attributes.
  - The diff options are FlowDelta's `GitUnifiedDiffCommand.options`, and git's environment leaves out `GIT_DIFF_OPTS`. A patch therefore has no context lines, even when Git sets `diff.interHunkContext` or `GIT_DIFF_OPTS`.
  - Clean filters and end-of-line conversion no longer move the marks.
  - Stored Git LFS objects get marks, and so do untracked files over a staged deletion or rename source.
- **Coverage.** Load Coverage… binds the coverage to the working tree as it is at that moment.
  - Each file it describes gets a SHA-256 of its text, or is marked as modified after the coverage file was written.
  - A review applies the coverage only to a changed file whose text matches. Other files read as unknown, and the diagnostics banner says why.
  - A Go profile maps through each file's own import path, so nested modules match. A coverage path that two files share, because two modules declare one path, matches neither. Coverage paths that match no file are counted.
  - `HistoryFlowCoverageBinding` holds the rules. It replaces the rule that coverage applies to the working tree, the index and HEAD.
  - Clear Coverage stops a load in progress.
- **Reviews.**
  - A failed review stays represented, so the next index refresh retries it.
  - Noise chosen from the menu refreshes Paths and Coverage.
  - The Uncommitted Changes checkmark names the scope on screen.
  - Choosing a scope updates every History window that reviews uncommitted changes.
- **Git reads.**
  - `--show-toplevel` loses only its final LF.
  - Working tree files are read up to the limit plus one byte.
  - A git killed by a signal fails, even when the signal's number is a status the command accepts.
  - `moduleName` returns only module paths the go command accepts, and decodes escapes in one pass.
- **`gitx --clone`.** It runs before the tool looks for a repository, so it works without `PWD`. By default it clones into the shell's own folder (`PWD`, or the folder the tool runs in), not a repository that folder is in. A repository selector before it, as in `gitx --git-dir=<path> --clone <source>`, still names the destination. "Could not find a git working directory." now exits with status 1.
- **Switching Git.**
  - A stat of a git directory is waited for only within the probe's budget. While one is still blocked, another check of that directory does not start a new stat.
  - A directory whose stat has not answered is not probed, since launching Git there would block too. The probe times out instead, and a timed-out probe refuses the switch.
  - A validation superseded before it gets a thread ends without checking. Validations are not capped at a number of threads, since a stuck check must not delay the newest choice. Each superseded check ends within one probe's budget.

## Follow-ups after #202

#202 merged before review comments on it arrived. A second review of #201 had also listed findings that #202 had not already fixed.

- **FlowDelta.** [hbmartin/FlowDelta#92](https://github.com/hbmartin/FlowDelta/pull/92), which GitX pins, makes four changes.
  - Suffix matching walks a tree of path components, so its work grows with the paths rather than with how many share a file name. Before, 6,000 files named `src/index.ts` took 23 s in Debug, with no way to cancel.
  - `FlowCoverageOptions.matchesBySuffix` turns suffix matching off.
  - Coverage text is read line by line.
  - `FileCoverage.firstLineDifferingFromChecksums(in:)` checks lcov line checksums against a text.
- **Coverage binding.**
  - GitX binds each record to its exact repository path, and the review's coverage report matches those paths exactly. FlowDelta can therefore no longer give a file whose coverage GitX withheld another file's coverage by suffix.
  - Checksums decide what a tracefile written with `lcov --checksum` describes. A file whose checksums all agree is verified. One with a differing line has unknown coverage, whenever either was written, and the banner names the first line that differs (`differsFromCoverage`). The whole file is unknown, not only that line: an edit can change which lines run, and can move the lines after it.
  - Coverage that records no source applies to files not modified since it was written, and the banner says it is unverified. This covers every Go profile, and lcov written without checksums. If the coverage file's own write time cannot be read, such files are `unverifiable`.
  - Modification times come from the descriptor that read the bytes, before and after the read. A path replaced or removed meanwhile cannot vouch for them, and a symbolic link's text is `unverifiable`.
  - Files `ls-files --deleted` names are not candidates.
  - Paths split on `\` as well as `/`, for Windows tracefiles.
  - Go records that no module path explains resolve by a unique suffix among Go files outside any module, as GOPATH-mode profiles need.
- **Changed files.** The list is read with `git diff --raw`. A side that is a submodule is left out, so a file that became a submodule is a deletion.
- **Source gutter.** The patch passes `-O/dev/null`, so a relative `diff.orderFile` cannot end it.
- **Clear Coverage** stops a first import, and clears coverage, while no report is on screen.
- **Switching Git.** A check that finds a stat of its git directory outstanding waits for that stat's result, within its own budget. A newer choice of Git therefore sees the directory answer.

## Follow-ups after #203

A review of #203 found seven problems. Each one is fixed here or in FlowDelta.

- **FlowDelta.** [hbmartin/FlowDelta#93](https://github.com/hbmartin/FlowDelta/pull/93) and [#94](https://github.com/hbmartin/FlowDelta/pull/94), which GitX pins.
  - A diagnostic for files tied on one coverage path names at most three of the others and counts the rest. Before, every tied file listed every other: 2,000 files took 10 s and wrote messages of tens of kilobytes each.
  - A changed file's path, and a coverage root's directory, split on `/` alone, as Git's do. A coverage path is read that way first, so `src\foo.swift` binds to the file of that name and not to `src/foo.swift`. A path that names no file that way still splits on `\` too, for Windows tracefiles.
  - Coming with the pin: #91's revision merging, lcov 1.16 and coverage.py line checksums, roots whose directory is authoritative, cancellable coverage parses, canonical decoding, own-patch filtering of per-path diffs, and Rust analysis work. GitX's own provider is unaffected by the diff changes. Its patch compares two temporary files with `--no-index --no-prefix`, so it holds one file's patch, and the later `--no-prefix` overrides the new `--src-prefix`/`--dst-prefix` options. GitX's resolver root is the top level with no directory.
- **Coverage binding.**
  - Line checksums only reject. lcov writes DA records only for instrumented lines, so checksums that agree do not show that the rest of the file is the source the tests ran. FlowDelta also keeps a stamp when a stamped record merges with an unstamped one. A file with a differing line still has unknown coverage. Every other file, stamped or not, goes through the write-time check, and the banner calls all applied coverage unverified. `HistoryFlowCoverageBinding.verifiedPaths` is gone. This replaces the checksum verification described under #202.
  - Only Go files that no folder above holds a `go.mod` for fall back to GOPATH suffix matching. A file under a `go.mod` that GitX cannot read, finds invalid, or finds too large is in an unknown module, not outside one. A working tree `go.mod` whose status cannot be read counts as possibly present (`HistoryFlowGoModules.isOutsideEveryModule`).
  - Candidates must be on disk: `lstat` replaces `ls-files --deleted`. In a sparse checkout, that call misses skip-worktree files.
  - The binding checks for cancellation after each resolver call.
- **Changed files.** `git diff --raw` abbreviates object names (`--abbrev=4`, which overrides `core.abbrev`), and its output limit is 24 MiB, three times the name-status limit. 60,000 changed JSON files and one Swift file printed 10.7 MB before; they now print about 6.36 MB, and the Swift file is compared.
- **Tests.** The blocked-stat test waits for a second stat before checking the count, so a probe that joins the first stat before its entry is removed cannot pass early.

## Follow-ups after #204

- **Go modules.** The nearest folder that may hold a `go.mod` decides a Go file's module: one that holds a `go.mod` (`HistoryFlowGoModules.placement`). A working tree `go.mod` that cannot be checked, such as an unreadable folder's or a symbolic link loop, might own the files below it. Their module is then unknown, even when a folder farther up holds a `go.mod`, so neither that module's import path nor GOPATH matching names their package. A `go.mod` nearer than such a folder still owns its files. Before, the nearest `go.mod` known to be present decided, so a file could take a farther module's import path and coverage.
- **FlowDelta pin.** GitX pins [#94](https://github.com/hbmartin/FlowDelta/pull/94)'s merge on FlowDelta main, `33339dfc`, rather than its head. The tree is the same (`9aeff383`).

## Follow-ups after #205

- **Coverage file time.** The coverage file's bytes and its write time come from one descriptor (`HistoryFlowRevisionProvider.readCoverageFile`). A symbolic link such as `latest.info` reads the tracefile it names and gives that file's time; before, the link's own time vouched for files edited after the tracefile was written. A named pipe is refused at once instead of blocking. If the file's time changes while it is read, the write time is unknown, so every file it applies to is unverifiable.
- **Linked go.mod.** A working tree `go.mod` that is a symbolic link declares the module of the file it names, as for the Go command. On a commit or the index, Git stores such a link as its text, so the module there stays unknown. A submodule named `go.mod` is a folder: on a commit it is no `go.mod`, and on the index, which lists it, its module is unknown. A `go.mod` that is a named pipe is undetermined; a folder named `go.mod` is no `go.mod`.
- **Noise-hidden changes.** Coverage, and the notes about it, apply only to files whose target side has a change the review shows. A file whose changes the noise policy hides, or that only deletes functions, is no longer counted as unverified or noted as unknown.
- **Working tree listing.** `git ls-files` for coverage may print 64 MiB (`maximumWorkingTreeListingBytes`); the 8 MiB name-status limit failed coverage loading in checkouts of about 140,000 files. Finding go.mod files and reading each module check for cancellation.
- **Tests.** The changed-file list test sets `core.abbrev=no` and uses 75,000 paths of 251 bytes, which print about 26 MB with full object names, over the 24 MiB limit, and about 21 MB abbreviated, so it fails without `--abbrev=4`. The GOPATH tie test uses 200 files: FlowDelta's tests bound the diagnostics of many-way ties.
- **FlowDelta pin.** GitX pins FlowDelta at [#97](https://github.com/hbmartin/FlowDelta/pull/97)'s merge, `1595dfa3`, whose diagnostics name three coverage paths and count the rest. The re-pin also brings #95 and #96: #96 reads a root's prefix and a suffix match's path the way Git reads a repository path, so a checkout folder whose name holds `\` binds `src\foo.swift` as written. A CI path ending `src\foo.swift` still binds `src/foo.swift` when that file is at the top of the repository: read as Git reads it, the path shares only the file's name, which FlowDelta does not take as a match.

## Follow-ups after #206

- **Looping go.mod links.** A working tree `go.mod` that is a symbolic link loop (ELOOP) is no `go.mod`, as for the Go command, which moves on to the folder above whenever it cannot stat a `go.mod`. Before, it was undetermined and hid the module above, for coverage and for the import paths that let calls between packages resolve. A `go.mod` GitX is not allowed to check (EACCES) stays undetermined: the tools that wrote a coverage file may have been allowed where GitX is not.
- **Coverage a file of unknown module may own.** A Go profile path that a file whose module GitX cannot name may own binds no other file. That covers two cases:
  - the path the `go.mod` above would give the file, if an unchecked `go.mod` were not there;
  - in GOPATH suffix matching, a path that ends with more of that file's path than of any file outside every module.
  Before, such a path fell through to suffix matching, where `inner/app.go` could take `example.com/outer/inner/app.go`.
- **Go manifests on commits and the index.** GitX reads each `go.mod` entry's mode, from `ls-tree` on a commit and `ls-files --stage` on the index. A symbolic link is undetermined, so its target text is never read as a module declaration: a link to `module example.com/evil` declared that module before. A submodule named `go.mod` is no `go.mod` on the index, as on a commit.
- **File times.** A coverage file's modification times before and after its read now compare as `stat` gives them, to the nanosecond. As `Date`s, times less than about 120 ns apart compared equal.
- **Coverage eligibility.** Coverage, and the notes about it, apply only to files that FlowDelta's report can give a status (`FlowCoverageReport.coverablePaths`). A file that only adds an empty function no longer turns Coverage on or counts as unverified. A file whose coverage FlowDelta finds stale, such as one with a record past the end, is noted as unknown. Only the files FlowDelta took coverage for count as unverified.
- **FlowDelta pin.** GitX pins FlowDelta at [#101](https://github.com/hbmartin/FlowDelta/pull/101)'s merge, `14df32d8`. #101 reads a coverage path that starts with a drive, such as `C:/ci/repo/src/unit\foo.swift`, as a Windows path, and adds `coverablePaths`. The re-pin also brings:
  - #98: a lone gated `#[no_implicit_prelude]` module keeps its marker; the checksum fast path; cancellation at the parser hand-off;
  - #99: Rust sizing fixes.
  GitX calls neither of #98's removed diff APIs, and its own diff ignores attributes, so #98's rename fix needs no mirror in GitX.

## Follow-ups after #207

- **Coverage below a module GitX cannot name.** A Go profile names a file by its module's path and then its path below that module's `go.mod`. So when GitX cannot name a file's module, because it cannot read the `go.mod` or cannot check whether one is there, the file now competes in GOPATH suffix matching with its path below that `go.mod` as well as with its whole path, and a record that ends with more of either than of any file outside every module binds nothing. Before, it competed by its whole path alone, so when the module path did not end with its folder's name, as `example.org/nested` declared by `subproject/go.mod`, a moduleless `http/app.go` took `example.org/nested/routes/http/app.go`. The path the `go.mod` above would give the file is still withheld from every file.
- **Folders named go.mod on the index.** On the index, the `go.mod` lookup leaves out the entries below each candidate, which `ls-files` would otherwise list for a folder named `go.mod`, and which could take the listing past its 8 MiB limit and cost every file on the index its import path. A candidate that is a folder of the side's own Go files is no `go.mod`, and is not looked up, so a `go.mod` below a folder named `go.mod` still names its package.
- **Reads only coverage needs.** Comparing commits or the index no longer reads the `go.mod` above an undetermined one, whose module only coverage uses. In a partial clone that read could fetch it from the remote.
- **Coverage eligibility.** The overlay finds the files coverage can speak for in the report it has already filtered for the noise policy, instead of filtering it again, which repeated FlowDelta's statement-order calculation under Hide Formatting and Hide Cosmetic Changes. The coverage report still names the selected policy.

## Follow-ups after #208

- **Two spellings of one name.** Git tells a precomposed `é` from a decomposed one, but Swift takes the two for one string. The `go.mod` lookup now compares paths by their bytes. A folder named `go.mod` in `caf\u{e9}/` no longer rules out the `go.mod` in `cafe\u{301}/`, each spelling's `go.mod` is looked up, and a `go.mod` names the package only of files below its own spelling of its folder. Before, `cafe\u{301}/a.go` lost its import path whenever `caf\u{e9}/go.mod/nested/b.go` took part in the same comparison. With `core.precomposeUnicode` on, which macOS repositories have by default, Git rewrites a decomposed name it is given to the precomposed one, so Flow still cannot read files named the decomposed way there.
- **Every go.mod that may own a file.** When GitX cannot name a file's module, the file now competes in GOPATH suffix matching with its path below each `go.mod` that may own it, not only the nearest: each one up to the nearest present one whose presence GitX cannot check, and the nearest present one when GitX cannot read its module. Before, with `nested/team/routes/http/go.mod` unchecked and `nested/team/go.mod` unreadable, a moduleless `http/app.go` took `example.org/services/routes/http/app.go`. A `go.mod` farther up than the nearest present one owns nothing below it, and the path a readable one gives the file is still withheld whole.
- **Inherited pathspec settings.** Both `go.mod` lookups clear `GIT_ICASE_PATHSPECS`, `GIT_GLOB_PATHSPECS` and `GIT_NOGLOB_PATHSPECS`, as the history previews do. With icase or glob inherited, Git refused the literal pathspecs of a commit's lookup, which cost every Go file there its import path, and with icase the index lookup's exclusion of what lies below `x/go.mod` also dropped `X/go.mod/nested/go.mod`.

## Follow-ups after #210

- **Import paths by file, byte for byte.** The import paths found for a side are now keyed by the bytes of each file's path through to building its snapshot. Before, they were keyed by `String`, so with a `go.mod` in `cafe\u{301}/`, the file `caf\u{e9}/a.go`, outside that module, also took `example.com/cafe`. FlowDelta's call resolution still keys files by `String`, including its own map of Go package paths, so two files whose paths differ only in normalization can still share one package there.
- **Possible owners.** `HistoryFlowGoModules.possibleOwners` returns `PossibleOwner`, either a present or an undetermined `go.mod`, so the provider no longer handles an outside-every-module case it can never get.

## Provider reads after #211

- **Blob text through `cat-file`.** The provider read a file's text with `git show <commit>:<path>`. `show` parses revisions, so it read `<commit>:New..swift` as the range from the folder `New` to a branch `swift` when both existed, and Flow showed a commit log as the file. It now reads with `cat-file blob`, which takes one object name.
- **Paths named as their bytes.** `git init` on macOS sets `core.precomposeUnicode`, and Git then composes each decomposed accent in the paths it's given. So a path committed decomposed couldn't be read, and its go.mod wasn't found. The commands that name a path (blob size and text, a go.mod's module, the go.mod listings) now pass `-c core.precomposeUnicode=false`, as GitX's other readers do. Commands that list the working tree keep Git's setting, so a decomposed file on disk still matches its precomposed index entry.
- **Untracked and unmerged paths by their bytes.** These were `Set<String>`, which treats a precomposed and a decomposed accent as equal. So an untracked file could take the place of a deleted file of the other spelling, and a conflict could hide a file of the other spelling. They're now keyed by `HistoryFlowGoModules.ExactPath`, and so is `HistoryFlowChangeSet.reconciling`'s untracked set.

## FlowDelta pin after #107

- **FlowDelta pin.** GitX pins FlowDelta at [#107](https://github.com/hbmartin/FlowDelta/pull/107)'s merge, `4edc26c1`, up from `14df32d8`.
  - #107 tells files apart by the bytes of their paths. Before it, FlowDelta took `caf\u{e9}/a.go` for a repeat of `cafe\u{301}/a.go` and left it out of the report, even though GitX gives each spelling its own Go import path.
  - The re-pin also brings #102–#106: Rust resolution and sizing fixes, and fixes to FlowDeltaGit's own index copy, rename detection and path naming.
  - #108, merged after #107, isn't included.
  - No FlowDelta API that GitX calls changed. GitX's provider has none of FlowDeltaGit's index-copy or rename code. The one Git read the two shared, `show <commit>:<path>`, is fixed in #212.
- **End-to-end test.** `testACallThroughAGoPackageReachesOnlyItsOwnSpellingOfAFolder` compares a real repository holding both spellings through GitX's provider and FlowDelta's analyzer. It checks that each `a.go` is a file of the report, with its own delta, and that the call through `example.com/cafe` reaches only the decomposed folder's `A`.

## FlowDelta pin after #112

- **Why it moved.** Upstream deleted the SwiftTreeSitter `0.25.0` tag that FlowDelta required exactly, between 2026-12-15 and 2026-12-17. Builds that trusted the lockfile (`scripts/xcodebuild.sh` passes `-onlyUsePackageVersionsFromResolvedFile`) kept working. Any fresh resolution failed: a new clone opened in Xcode, `mise-tasks/release --check`, Dependabot, and every re-pin of a workspace package.
- **FlowDelta pin.** GitX pins FlowDelta at [#112](https://github.com/hbmartin/FlowDelta/pull/112)'s merge, `2c42ef90`, up from `4edc26c1`.
  - #112 requires SwiftTreeSitter `0.10.0`: the old pinned commit plus additive API. Every grammar and tree-sitter 0.25.10 stay as they were, so GitX and FlowDelta resolve the same tree-sitter graph. [#100](https://github.com/hbmartin/FlowDelta/pull/100)'s tree-sitter-swift 0.7.4 was closed unmerged, because it parses `a + f(2)` as `(a + f)(2)`.
  - The re-pin also brings #108–#111: Rust root globs, aliases and alternates, Python NFKC module lookup, FlowDeltaGit's glob-scoped diffs, and the review view showing a call node's own side of its file. Their only public API change is an added `==` and `hash` pair. GitX's provider passes only literal pathspecs, so FlowDeltaGit's glob changes have no counterpart in GitX.
  - swift-argument-parser stays at 0.5.0. Sparkle's project, a subproject of GitX's, allows only 0.4.3 to below 1.0.
- **Shared Go path bug.** The audit of #108–#110 found one bug that GitX's provider shares with FlowDelta. Splitting a path by Swift Character misses a `/` that a combining mark follows. GitX now splits Go paths at their `/` bytes. FlowDelta's `CoveragePathResolver` still splits by Character; GitX's coverage prefilter mirrors it on purpose, so that is left for a FlowDelta change rather than diverging here.

## Validation

Before this note was first written (the current pin is in the latest follow-ups section):

- Xcode resolved the workspace to FlowDelta `61e6a7dc`, tree-sitter-go 0.25.0 and tree-sitter-rust 0.24.2.
- FlowDelta's Git, Analysis, Export and UI products compiled with `-sanitize=thread`.
- `scripts/check_flowdelta_boundary.py` passed.
- These passed: the GitXCore tests (260), with a coverage floor added for `HistoryFlowGoModules.swift`; `HistoryFlowReviewTests`; `HistoryFlowRevisionProviderTests`.

The complete verification profile runs on the committed candidate, which includes the UI plan's Flow review workflow.
