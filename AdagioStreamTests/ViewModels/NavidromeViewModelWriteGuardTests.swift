import XCTest

/// NavidromeLibraryViewModel's state is `internal(set)` so its extension files can write it,
/// which means the compiler no longer stops other code from doing so. This lint does.
// ponytail: regex lint, not compiler enforcement. Ceiling: it only sees `<ident>.<prop> <op>`
// writes on a single line (misses `vm.foo\n.albums = x`, writes through aliases/KeyPaths, and
// a non-VM type that shares a property name and is held in a non-`self` identifier would be a
// false positive). Upgrade path: make the setters `private(set)` + methods, or use SwiftSyntax.
final class NavidromeViewModelWriteGuardTests: XCTestCase {

    private static let root = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

    private func swiftFiles(in dir: String) -> [URL] {
        let url = Self.root.appendingPathComponent(dir)
        let e = FileManager.default.enumerator(at: url, includingPropertiesForKeys: nil)
        return (e?.allObjects as? [URL] ?? []).filter { $0.pathExtension == "swift" }
    }

    private func isVMFile(_ u: URL) -> Bool { u.lastPathComponent.hasPrefix("NavidromeLibraryViewModel") }

    func testNoWritesToViewModelStateOutsideViewModelFiles() throws {
        // Property names come from the VM source itself (`searchTask` is the one non-@Published setter).
        let declRegex = try NSRegularExpression(pattern: #"internal\(set\)\s+var\s+(\w+)"#)
        var props: Set<String> = ["searchTask"]
        for f in swiftFiles(in: "AdagioStream/ViewModels") where isVMFile(f) {
            let s = try String(contentsOf: f, encoding: .utf8)
            for m in declRegex.matches(in: s, range: NSRange(s.startIndex..., in: s)) {
                props.insert(String(s[Range(m.range(at: 1), in: s)!]))
            }
        }
        XCTAssertGreaterThan(props.count, 30, "Parsed too few VM properties; parser is broken: \(props.sorted())")

        // `x.prop = / += / -=`, mutating calls, `$x.prop` bindings, `&x.prop`; `x` must not be `self`.
        let names = props.sorted().joined(separator: "|")
        let write = try NSRegularExpression(pattern:
            #"(?:\b(?!self\b)\w+[?!]?\.(?:"# + names + #")\s*(?:=(?!=)|\+=|-=|\.(?:append|insert|remove|swapAt|sort|reverse|removeAll)\b))"# +
            #"|(?:\$[A-Za-z_]\w*\.(?:"# + names + #")\b)|(?:(?<![&\w)])&\s*\w+\.(?:"# + names + #")\b)"#)

        let thisFile = URL(fileURLWithPath: #filePath).standardizedFileURL
        var hits: [String] = []
        var scanned = 0
        for dir in ["AdagioStream", "AdagioStream-tvOS", "ShareExtension", "AdagioStreamTests"] {
            let files = swiftFiles(in: dir)
            XCTAssertFalse(files.isEmpty, "Scan directory '\(dir)' is missing or has no Swift files; update this test's list")
            for f in files where !isVMFile(f) && f.standardizedFileURL != thisFile {
                scanned += 1
                let lines = try String(contentsOf: f, encoding: .utf8).components(separatedBy: "\n")
                for (i, line) in lines.enumerated() {
                    let code = line.components(separatedBy: "//")[0]
                    if write.firstMatch(in: code, range: NSRange(code.startIndex..., in: code)) != nil {
                        hits.append("\(f.path.replacingOccurrences(of: Self.root.path + "/", with: "")):\(i + 1): \(line.trimmingCharacters(in: .whitespaces))")
                    }
                }
            }
        }
        XCTAssertGreaterThan(scanned, 50, "Scanned suspiciously few files (\(scanned)); scan roots are wrong")
        XCTAssertTrue(hits.isEmpty, "NavidromeLibraryViewModel state written outside NavidromeLibraryViewModel*.swift. Add a VM method instead (if this is a false positive on an unrelated type, rename the property or adjust the regex in this test):\n" + hits.joined(separator: "\n"))
    }
}
