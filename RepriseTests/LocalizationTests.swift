import Foundation
import Testing
@testable import Reprise

/// Every text on screen is in every language. One that needs none, like a brand or an example, says
/// so in its catalog: "shouldTranslate" : false.
@MainActor struct LocalizationTests {
    nonisolated static let languages = ["de", "en", "es", "ja", "ru", "zh-Hans"]
    /// The forms a language counts in.
    private static let plurals: [String: Set<String>] = [
        "de": ["one", "other"], "es": ["one", "many", "other"], "ja": ["other"], "ru": ["one", "few", "many", "other"], "zh-Hans": ["other"],
    ]
    private static let repository = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent()

    private struct Catalog: Decodable {
        struct Text: Decodable {
            var shouldTranslate: Bool?
            var localizations: [String: Localization]?
        }
        struct Localization: Decodable {
            var stringUnit: Unit?
            var variations: Variations?
        }
        struct Variations: Decodable { var plural: [String: Localization]? }
        struct Unit: Decodable { var state: String, value: String }
        var strings: [String: Text]
    }

    private func catalog(_ path: String) throws -> Catalog {
        try JSONDecoder().decode(Catalog.self, from: Data(contentsOf: Self.repository.appending(path: path)))
    }

    /// "1 @", "2 lld": what each argument is, whatever order the text has them in.
    private func arguments(of text: String) -> [String] {
        var next = 0
        return text.replacing("%%", with: "").matches(of: /%(?:(\d+)\$)?(@|lld|ld|d|u|lf|f)|(\$\{\w+\})/).map { match in
            if let name = match.3 { return String(name) }
            next += 1
            return "\(match.1.map(String.init) ?? "\(next)") \(match.2!)"
        }.sorted()
    }

    @Test(arguments: [
        "Reprise/Resources/Localizable.xcstrings", "Reprise/Resources/InfoPlist.xcstrings", "Reprise/Resources/AppShortcuts.xcstrings",
        "RepriseControls/Localizable.xcstrings", "RepriseShare/InfoPlist.xcstrings",
    ])
    func everyTextIsInEveryLanguage(path: String) throws {
        let strings = try catalog(path).strings
        #expect(!strings.isEmpty)
        for (key, text) in strings where text.shouldTranslate != false {
            for language in Self.languages where language != "en" {
                guard let localization = text.localizations?[language] else {
                    Issue.record("“\(key)” isn't in \(language)")
                    continue
                }
                var units = [localization.stringUnit].compactMap(\.self)
                if let plural = localization.variations?.plural {
                    #expect(Set(plural.keys) == Self.plurals[language], "“\(key)” in \(language)")
                    units += plural.values.compactMap(\.stringUnit)
                }
                #expect(!units.isEmpty, "“\(key)” in \(language)")
                for unit in units {
                    #expect(unit.state == "translated" && !unit.value.isEmpty, "“\(key)” in \(language)")
                    #expect(arguments(of: unit.value) == arguments(of: key), "“\(key)” in \(language): \(unit.value)")
                }
            }
        }
    }

    /// Texts the compiler found in the code: a new one that isn't in the catalog would show in English.
    @Test(arguments: [
        ("Reprise", ["Localizable": "Reprise/Resources/Localizable.xcstrings", "AppShortcuts": "Reprise/Resources/AppShortcuts.xcstrings"]),
        ("RepriseControls", ["Localizable": "RepriseControls/Localizable.xcstrings"]),
        ("RepriseShare", [:]),
    ])
    func everyTextInTheCodeIsInACatalog(target: String, catalogs: [String: String]) throws {
        struct Found: Decodable {
            struct Text: Decodable { var key: String, values: [String]? }
            var source: String
            var tables: [String: [Text]]
        }
        // …/Build/Products/Debug/Reprise.app, beside …/Build/Intermediates.noindex
        let products = Bundle.main.bundleURL.deletingLastPathComponent()
        let folder = products.deletingLastPathComponent().deletingLastPathComponent()
            .appending(path: "Intermediates.noindex/Reprise.build/\(products.lastPathComponent)/\(target).build/Objects-normal/arm64")
        let files = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil).filter { $0.pathExtension == "stringsdata" }
        #expect(!files.isEmpty)
        let strings = try catalogs.mapValues { try catalog($0).strings }
        for file in files {
            let found = try JSONDecoder().decode(Found.self, from: Data(contentsOf: file))
            guard FileManager.default.fileExists(atPath: found.source) else { continue } // of a file since deleted
            for (table, texts) in found.tables {
                for key in texts.flatMap({ $0.values ?? [$0.key] }) {
                    #expect(strings[table]?[key] != nil, "“\(key)” in \(URL(filePath: found.source).lastPathComponent) isn't in the catalog \(table)")
                }
            }
        }
    }

    @Test func theAppAndItsExtensionsHaveEveryLanguage() throws {
        let plugIns = try #require(Bundle.main.builtInPlugInsURL)
        for bundle in [Bundle.main, Bundle(url: plugIns.appending(path: "RepriseControls.appex")), Bundle(url: plugIns.appending(path: "RepriseShare.appex"))] {
            #expect(Set(try #require(bundle).localizations).subtracting(["Base"]) == Set(Self.languages))
        }
    }

    /// The log is for scripts and for whoever helps: one language, whatever the Mac's.
    @Test func theLogIsInEnglish() {
        let failure: Error = Failure("The server address isn't a valid URL.")
        #expect(failure.logText == "The server address isn't a valid URL.")
        let sound: Error = CoreAudioError(action: "start recording", status: -50)
        #expect(sound.logText == "Couldn't start recording (Core Audio error -50).")
        #expect(throws: (any Error).self) { try Data(contentsOf: URL(filePath: "/nowhere")) }
        do { _ = try Data(contentsOf: URL(filePath: "/nowhere")) } catch {
            #expect(error.logText == "NSCocoaErrorDomain (260): /nowhere, NSPOSIXErrorDomain (2)")
        }
        #expect(RepriseApp.systemVersion.wholeMatch(of: /Version [\d.]+ \(Build \w+\)/) != nil)
    }
}
