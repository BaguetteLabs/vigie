import Foundation
import Testing

@testable import VigieCore

/// Story 16.4: the pure diff and merge model between this Mac's config and iCloud's.
@Suite struct ConfigDifferenceTests {
    private func doc(_ text: String) throws -> ConfigDocument { try ConfigDocument.parse(text) }

    private func difference(
        _ mine: String, _ theirs: String, local: Set<String> = [], sensitive: Set<String> = [],
        defaults: [String: [ConfigValue]] = [:]
    ) throws -> ConfigDifference? {
        ConfigDifference.between(
            thisMac: try doc(mine), iCloud: try doc(theirs),
            isMachineSpecific: { path in local.contains { path.description.hasPrefix($0) } },
            isSensitive: { sensitive.contains($0.description) || ConfigDifference.looksSensitive($0) },
            defaultValues: { defaults[$0.description] ?? [] })
    }

    @Test func identicalMapsHaveNoDifferenceWhateverTheCommentsOrderOrSpacing() throws {
        let result = try difference(
            "[a]\nx = 1 # one\ny = \"s\"\n", "# c\n[a]\ny=\"s\"\n\nx   = 1\n")
        #expect(result == nil)
    }

    @Test func keysFromBothSidesAreListedSortedWithTheirValues() throws {
        let result = try #require(
            try difference("[a]\nx = 1\nonly_mine = true\n", "[a]\nx = 2\nonly_theirs = \"t\"\n[b]\nz = [1, 2]\n"))
        #expect(result.entries.map(\.path.description) == ["a.only_mine", "a.only_theirs", "a.x", "b.z"])
        let byPath = Dictionary(uniqueKeysWithValues: result.entries.map { ($0.path.description, $0) })
        #expect(byPath["a.x"]?.thisMacText == "1" && byPath["a.x"]?.iCloudText == "2")
        #expect(byPath["a.only_mine"]?.thisMacText == "true" && byPath["a.only_mine"]?.iCloudText == nil)
        #expect(byPath["a.only_theirs"]?.iCloudText == "\"t\"")
        #expect(byPath["b.z"]?.iCloudText == "[1, 2]")
    }

    @Test func machineSpecificKeysAreNeverPartOfTheDifference() throws {
        let result = try difference(
            "[display]\nmode = \"all\"\n[a]\nx = 1\n", "[display]\nmode = \"main\"\n[a]\nx = 2\n", local: ["display"])
        #expect(result?.entries.map(\.path.description) == ["a.x"])
        #expect(
            try difference(
                "[display]\nmode = \"all\"\n[a]\nx = 1\n", "[display]\nmode = \"main\"\n[a]\nx = 1\n",
                local: ["display"]) == nil)
    }

    @Test func secretAndSensitiveValuesAreNeverKept() throws {
        let result = try #require(
            try difference(
                "[a]\napi_token = \"mine-secret\"\nowner = \"x\"\nname = \"m\"\n",
                "[a]\napi_token = \"their-secret\"\nowner = \"y\"\nname = \"n\"\n", sensitive: ["a.owner"]))
        let sensitive = result.entries.filter(\.isSensitive)
        #expect(sensitive.map(\.path.description) == ["a.api_token", "a.owner"])
        for entry in sensitive {
            #expect(entry.thisMacText == nil && entry.iCloudText == nil && !entry.canChoose)
        }
        let described = String(describing: result)
        #expect(!described.contains("mine-secret") && !described.contains("their-secret"))
        #expect(!described.contains("\"x\"") && !described.contains("\"y\""))
        // Choosing "This Mac" for a sensitive key writes nothing.
        let changes = result.changes(
            choosing: Dictionary(uniqueKeysWithValues: result.entries.map { ($0.path, .thisMac) }))
        #expect(changes.map(\.path.description) == ["a.name"])
    }

    @Test func longValuesAreTruncated() throws {
        let long = String(repeating: "abcdefghij", count: 20)
        let result = try #require(try difference("[a]\nx = \"\(long)\"\n", "[a]\nx = \"short\"\n"))
        let text = try #require(result.entries[0].thisMacText)
        #expect(text.count == ConfigDifference.maxValueLength && text.hasSuffix("…"))
    }

    @Test func thisMacWithNothingBeyondTheDefaultsNeedsNoChoice() throws {
        let defaults: [String: [ConfigValue]] = ["a.x": [.int(3)], "a.y": [.bool(false)]]
        #expect(try difference("[a]\nx = 3\ny = false\n", "[a]\nx = 9\n", defaults: defaults) == nil)
        #expect(try difference("", "[a]\nx = 9\n", defaults: defaults) == nil)
        #expect(try difference("[a]\nx = 3\n", "[a]\nx = 3\n", defaults: defaults) == nil)
    }

    @Test func aDefaultThisMacStillDiffersWhenTheOtherSideIsNotAdoptedBlindly() throws {
        let defaults: [String: [ConfigValue]] = ["a.x": [.int(3)]]
        let result = ConfigDifference.between(
            thisMac: try doc("[a]\nx = 3\n"), iCloud: try doc("[a]\nx = 9\n"), adoptsWhenThisMacIsDefault: false,
            isMachineSpecific: { _ in false }, defaultValues: { defaults[$0.description] ?? [] })
        #expect(result?.entries.map(\.path.description) == ["a.x"])
        let same = ConfigDifference.between(
            thisMac: try doc("[a]\nx = 3\n"), iCloud: try doc(""), adoptsWhenThisMacIsDefault: false,
            isMachineSpecific: { _ in false }, defaultValues: { defaults[$0.description] ?? [] })
        #expect(same == nil)
    }

    @Test func aDefaultICloudNextToACustomizedMacIsADifferenceThatSuggestsUploading() throws {
        let defaults: [String: [ConfigValue]] = ["a.x": [.int(3)], "a.y": [.bool(false)]]
        for theirs in ["", "# nothing\n", "[a]\nx = 3\ny = false\n"] {
            let result = try #require(try difference("[a]\nx = 9\n", theirs, defaults: defaults))
            #expect(result.iCloudIsDefault)
            #expect(result.entries.map(\.path.description) == ["a.x"])
        }
        let both = try #require(try difference("[a]\nx = 9\n", "[a]\nx = 8\n", defaults: defaults))
        #expect(!both.iCloudIsDefault)
    }

    @Test func aMissingKeyEqualsTheOtherSidesDefault() throws {
        let defaults: [String: [ConfigValue]] = ["a.x": [.int(3), .int(4)]]
        let result = try #require(
            try difference("[a]\nx = 3\nz = 1\n", "[a]\nz = 2\n", defaults: defaults))
        #expect(result.entries.map(\.path.description) == ["a.z"])
    }

    @Test func anIntegerEqualsTheSameFloat() throws {
        #expect(try difference("[a]\nx = 1\n[b]\ny = 1\n", "[a]\nx = 1.0\n[b]\ny = 1\n") == nil)
    }

    @Test func mergeDefaultsToICloudAndWritesOnlyTheKeysSetToThisMac() throws {
        let result = try #require(
            try difference("[a]\nx = 1\ny = [\"p\"]\nonly_mine = 5\n", "[a]\nx = 2\ny = [\"q\"]\nonly_theirs = 6\n"))
        #expect(result.changes(choosing: [:]).isEmpty)
        #expect(result.changes(choosing: ["a.x": .iCloud]).isEmpty)
        let changes = result.changes(choosing: [
            "a.x": .thisMac, "a.y": .thisMac, "a.only_mine": .thisMac, "a.only_theirs": .thisMac,
        ])
        let byPath = Dictionary(uniqueKeysWithValues: changes.map { ($0.path.description, $0.scalar) })
        #expect(byPath["a.x"] == .some(.int(1)))
        #expect(byPath["a.y"] == .some(.array([.string("p")])))
        #expect(byPath["a.only_mine"] == .some(.int(5)))
        // This Mac has no `only_theirs`: choosing it removes the key from iCloud's file.
        #expect(byPath["a.only_theirs"] == .some(nil))
    }

    @Test func valuesThatCannotBeWrittenAsScalarsAreNotChoosable() throws {
        let result = try #require(try difference("[a]\nwhen = 2026-01-02\n", "[a]\nwhen = 2027-01-02\n"))
        #expect(!result.entries[0].canChoose)
        #expect(result.changes(choosing: ["a.when": .thisMac]).isEmpty)
    }
}
