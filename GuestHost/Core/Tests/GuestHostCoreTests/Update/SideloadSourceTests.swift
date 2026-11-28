// SPDX-License-Identifier: GPL-2.0-or-later

import Foundation
import Testing

@testable import GuestHostCore

/// The version file the maker publishes (`sideload/source.json`), read the way
/// Andarium reads it: through `UpdateFile`, on the address and the link host a
/// release build is given, for the version and the build the project builds.
/// The file is updated after a release is published, so it may trail the
/// project: its newest entry is the build the project builds, or an older one.
/// It is never newer, and the entry for the built build, when there is one,
/// agrees with the project. The size and the day are the release's own, so
/// they are checked for their shape and never pinned.
struct SideloadSourceTests {
    /// Where the repository's files are, from this file's own place in it.
    private static func repositoryFile(_ path: String) -> URL {
        var url = URL(fileURLWithPath: #filePath)
        for _ in 0..<6 { url.deleteLastPathComponent() }
        return url.appending(path: path)
    }

    private struct Project {
        let identifier: String
        let version: String
        let build: String
        let deploymentTarget: String

        /// The application target's settings in `Andarium.xcodeproj`, a JSON
        /// file with trailing commas (the format Xcode 27 reads).
        static func read() throws -> Project {
            let data = try Data(contentsOf: SideloadSourceTests.repositoryFile("Andarium/Andarium.xcodeproj/project.xcproj"))
            let root = try #require(try JSONSerialization.jsonObject(with: data, options: [.json5Allowed]) as? [String: Any])
            let targets = try #require(root["targets"] as? [[String: Any]])
            let app = try #require(targets.first { $0["name"] as? String == "Andarium" })
            let settings = try #require(app["build-settings"] as? [String: Any])
            let project = try #require(root["build-settings"] as? [String: Any])
            let identifier = try #require(settings["PRODUCT_BUNDLE_IDENTIFIER"] as? String)
            let version = try #require(settings["MARKETING_VERSION"] as? String)
            let build = try #require(settings["CURRENT_PROJECT_VERSION"] as? String)
            let target = try #require(project["IPHONEOS_DEPLOYMENT_TARGET"] as? String)
            return Project(identifier: identifier, version: version, build: build, deploymentTarget: target)
        }
    }

    private static func fileData() throws -> Data {
        try Data(contentsOf: repositoryFile("sideload/source.json"))
    }

    private static func fileObject() throws -> [String: Any] {
        try #require(try JSONSerialization.jsonObject(with: fileData()) as? [String: Any])
    }

    private static func downloadAddress(_ data: Data) throws -> URL {
        let root = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        let apps = try #require(root["apps"] as? [[String: Any]])
        let versions = try #require(apps.first?["versions"] as? [[String: Any]])
        let text = try #require(versions.first?["downloadURL"] as? String)
        return try #require(URL(string: text))
    }

    /// The reading a build with the file's own address, and the host its
    /// download links name, would make of `data` (the tracked file by default).
    private static func read(installedBuild: Int, project: Project, data given: Data? = nil) throws -> UpdateFile.Reading {
        let data = try given ?? fileData()
        let address = try #require(try fileObject()["sourceURL"] as? String)
        let source = try #require(URL(string: address))
        let host = try #require(source.host)
        let download = try Self.downloadAddress(data)
        let appHost = try #require(download.host)
        let rule = try #require(UpdateHostRule(appHost))
        let links = UpdateLinkPolicy(sourceHost: host, hosts: [rule])
        return UpdateFile.read(
            data, appIdentifier: project.identifier, installedBuild: installedBuild, os: UpdateOSVersion(major: 26), links: links)
    }

    // MARK: The contract of a file that trails the build

    /// The address every release's page and app file lie under: the tracked file's own, so that no test names the account.
    private static let releases: String = {
        guard let root = try? fileObject(), let apps = root["apps"] as? [[String: Any]],
            let text = (apps.first?["versions"] as? [[String: Any]])?.first?["downloadURL"] as? String,
            let end = text.range(of: "/releases/")
        else { return "" }
        return String(text[..<end.lowerBound])
    }()

    /// A version label as numbers: "1.2" is [1, 2]. Nil for a label that is not.
    private static func numbers(_ label: String) -> [Int]? {
        let parts = label.split(separator: ".", omittingEmptySubsequences: false).map { Int($0) }
        return parts.isEmpty || parts.contains { $0 == nil } ? nil : parts.compactMap { $0 }
    }

    /// Whether the label `first` is newer than `second`.
    private static func isNewer(_ first: [Int], than second: [Int]) -> Bool {
        let count = max(first.count, second.count)
        let pad = { (numbers: [Int]) in numbers + Array(repeating: 0, count: count - numbers.count) }
        return pad(second).lexicographicallyPrecedes(pad(first))
    }

    /// What is wrong with a version file for the application `project` builds, none when it is as it must be:
    /// every entry is well formed and names its own release page and app file, the entries are newest first,
    /// the newest is not newer than the built version and build (it may be older: the file is updated after a
    /// release is published), and the entry for the built build, when there is one, is the built version with
    /// the iOS the project needs.
    private static func problems(in root: [String: Any], project: Project) -> [String] {
        guard let apps = root["apps"] as? [[String: Any]], apps.count == 1, let app = apps.first,
            app["bundleIdentifier"] as? String == project.identifier,
            let entries = app["versions"] as? [[String: Any]], !entries.isEmpty
        else { return ["the file has no list of versions for the application"] }
        let block = (((root["kernariumUpdates"] as? [String: Any])?["apps"] as? [String: Any])?[project.identifier]
            as? [String: Any])?["versions"] as? [String: Any] ?? [:]
        var found: [String] = []
        var previous: (build: Int, version: [Int])?
        var builds: [Int] = []
        for (index, entry) in entries.enumerated() {
            let label = "entry \(index)"
            guard let version = entry["version"] as? String, let number = numbers(version) else {
                found.append("\(label): version is not a dotted number"); continue
            }
            guard let buildText = entry["buildVersion"] as? String, let build = Int(buildText), build > 0 else {
                found.append("\(label): buildVersion is not a string of a number"); continue
            }
            builds.append(build)
            if (entry["size"] as? Int).map({ $0 > 0 }) != true { found.append("\(label): size is not a whole number of bytes") }
            if (entry["date"] as? String).flatMap(UpdateDay.init) == nil { found.append("\(label): date is not ISO 8601") }
            if (entry["minOSVersion"] as? String).flatMap(UpdateOSVersion.init) == nil { found.append("\(label): minOSVersion is no iOS version") }
            let name = "Andarium-\(version)-\(build).ipa"
            if let text = entry["downloadURL"] as? String, let url = URL(string: text), url.scheme == "https" {
                if !url.path.hasSuffix("/releases/download/andarium-\(version)/\(name)") {
                    found.append("\(label): downloadURL is not the app file \(name) of release andarium-\(version)")
                }
            } else {
                found.append("\(label): downloadURL is no https address")
            }
            let page = (block[String(build)] as? [String: Any])?["notesURL"] as? String
            if page.flatMap(URL.init(string:))?.path.hasSuffix("/releases/tag/andarium-\(version)") != true {
                found.append("\(label): the release page of build \(build) is not the tag andarium-\(version)")
            }
            if let previous, previous.build <= build || isNewer(number, than: previous.version) {
                found.append("\(label): the entries are not newest first")
            }
            previous = (build, number)
            // The entry for the built build is the project's.
            if build == Int(project.build) {
                if version != project.version { found.append("\(label): the built build is version \(version), not \(project.version)") }
                if entry["minOSVersion"] as? String != project.deploymentTarget {
                    found.append("\(label): the built build needs another iOS than \(project.deploymentTarget)")
                }
            }
        }
        // The file trails the build, or is it: never newer.
        if let first = entries.first, let text = first["version"] as? String, let number = numbers(text),
            let built = Int(project.build), let projectNumber = numbers(project.version) {
            if let build = builds.first, build > built { found.append("the newest entry is build \(build), newer than the built \(built)") }
            if isNewer(number, than: projectNumber) { found.append("the newest entry is version \(text), newer than the built \(project.version)") }
        }
        return found
    }

    /// The tracked file's entries, the way the contract reads them.
    private static func entries(of root: [String: Any]) throws -> [[String: Any]] {
        let apps = try #require(root["apps"] as? [[String: Any]])
        return try #require(apps.first?["versions"] as? [[String: Any]])
    }

    /// A copy of `root` whose entries are `entries`, with a release page for each of their builds as the file has
    /// them (an entry that the file does not have is given the page its tag names).
    private static func file(_ root: [String: Any], entries: [[String: Any]], project: Project) throws -> [String: Any] {
        var copy = root
        var apps = try #require(root["apps"] as? [[String: Any]])
        apps[0]["versions"] = entries
        copy["apps"] = apps
        var block: [String: Any] = [:]
        for entry in entries {
            // A malformed entry (a build that is no string) still has the page its own tag names.
            let version = entry["version"] as? String ?? "0"
            let build = entry["buildVersion"].map { "\($0)" } ?? "0"
            block[build] = ["notesURL": "\(releases)/releases/tag/andarium-\(version)"]
        }
        copy["kernariumUpdates"] = ["format": 1, "apps": [project.identifier: ["versions": block]]]
        return copy
    }

    /// An entry of the release `version` (`build`) as the project's own sets it.
    private static func entry(version: String, build: Int, project: Project) -> [String: Any] {
        [
            "version": version, "buildVersion": String(build), "date": "2026-12-01",
            "downloadURL": "\(releases)/releases/download/andarium-\(version)/Andarium-\(version)-\(build).ipa",
            "size": 1_000_000, "minOSVersion": project.deploymentTarget,
        ]
    }

    /// The tracked file with no entry for the built build or a later one, and with one for the built build: the
    /// two states the file passes through around a release.
    private static func variants(of root: [String: Any], project: Project) throws -> (trailing: [String: Any], published: [String: Any]) {
        let built = try #require(Int(project.build))
        let older = try Self.entries(of: root).filter { (Int($0["buildVersion"] as? String ?? "") ?? built) < built }
        try #require(!older.isEmpty, "the file has no release before the built one to trail with")
        let current = Self.entry(version: project.version, build: built, project: project)
        return (try file(root, entries: older, project: project), try file(root, entries: [current] + older, project: project))
    }

    @Test func theFileIsAsTheContractSaysForTheBuiltVersion() throws {
        let project = try Project.read()
        #expect(Self.problems(in: try Self.fileObject(), project: project) == [])
    }

    /// The two states around a release are both a good file: before it is published the file trails the build,
    /// and after, its newest entry is the build.
    @Test func aFileThatTrailsTheBuildOrIsItIsAccepted() throws {
        let project = try Project.read()
        let states = try Self.variants(of: try Self.fileObject(), project: project)
        #expect(Self.problems(in: states.trailing, project: project) == [])
        #expect(Self.problems(in: states.published, project: project) == [])
    }

    @Test func aFileThatIsNewerThanTheBuildIsRefused() throws {
        let project = try Project.read()
        let root = try Self.fileObject()
        let build = try #require(Int(project.build))
        let older = try Self.entries(of: root)
        let next = Self.entry(version: project.version, build: build + 1, project: project)
        let major = try #require(Self.numbers(project.version)).first ?? 0
        let ahead = Self.entry(version: "\(major).99", build: build - 1, project: project)
        let newerBuild = Self.problems(in: try Self.file(root, entries: [next] + older, project: project), project: project)
        #expect(newerBuild.contains { $0.contains("newer than the built") }, "\(newerBuild)")
        let newerVersion = Self.problems(in: try Self.file(root, entries: [ahead] + older, project: project), project: project)
        #expect(newerVersion.contains { $0.contains("newer than the built") }, "\(newerVersion)")
    }

    @Test func anEntryForTheBuiltBuildThatDisagreesWithTheProjectIsRefused() throws {
        let project = try Project.read()
        let root = try Self.fileObject()
        let build = try #require(Int(project.build))
        let states = try Self.variants(of: root, project: project)
        let older = try Self.entries(of: states.trailing)
        func problems(_ change: (inout [String: Any]) -> Void) throws -> [String] {
            var current = Self.entry(version: project.version, build: build, project: project)
            change(&current)
            return Self.problems(in: try Self.file(states.trailing, entries: [current] + older, project: project), project: project)
        }
        let otherVersion = try problems { $0["version"] = "0.1" }
        #expect(otherVersion.contains { $0.contains("not \(project.version)") }, "\(otherVersion)")
        let otherFile = try problems { $0["downloadURL"] = "\(Self.releases)/releases/download/andarium-\(project.version)/Andarium.ipa" }
        #expect(otherFile.contains { $0.contains("downloadURL is not the app file") }, "\(otherFile)")
        let otherOS = try problems { $0["minOSVersion"] = "99.0" }
        #expect(otherOS.contains { $0.contains("needs another iOS") }, "\(otherOS)")
        // No release page for the build: the entry's notes are the entry's own.
        let withoutPage = Self.problems(
            in: {
                var root = states.published
                root["kernariumUpdates"] = ["format": 1, "apps": [project.identifier: ["versions": [String: Any]()]]]
                return root
            }(), project: project)
        #expect(withoutPage.contains { $0.contains("the release page of build") }, "\(withoutPage)")
    }

    @Test func aMalformedFileIsRefused() throws {
        let project = try Project.read()
        let root = try Self.fileObject()
        let states = try Self.variants(of: root, project: project)
        let older = try Self.entries(of: states.trailing)
        func refused(_ change: (inout [String: Any]) -> Void, _ expectation: String) throws {
            var first = older[0]
            change(&first)
            let found = Self.problems(
                in: try Self.file(root, entries: [first] + older.dropFirst(), project: project), project: project)
            #expect(found.contains { $0.contains(expectation) }, "\(expectation): \(found)")
        }
        try refused({ $0["buildVersion"] = 16 }, "buildVersion is not a string")
        try refused({ $0["buildVersion"] = "sixteen" }, "buildVersion is not a string")
        try refused({ $0["size"] = "big" }, "size is not a whole number")
        try refused({ $0["size"] = 0 }, "size is not a whole number")
        try refused({ $0["date"] = "28 November" }, "date is not ISO 8601")
        try refused({ $0["minOSVersion"] = "new" }, "minOSVersion is no iOS version")
        try refused({ $0["version"] = "one" }, "version is not a dotted number")
        try refused({ $0["downloadURL"] = Self.releases.replacingOccurrences(of: "https:", with: "http:") + "/releases/download/andarium-1.1/Andarium-1.1-16.ipa" }, "no https address")
        try refused({ $0.removeValue(forKey: "downloadURL") }, "no https address")
        // Oldest first is not newest first.
        let reversed = Self.problems(
            in: try Self.file(root, entries: Array(try Self.entries(of: states.published).reversed()), project: project), project: project)
        #expect(reversed.contains { $0.contains("newest first") }, "\(reversed)")
        // Neither is an empty list, or another application.
        var empty = root
        empty["apps"] = [["bundleIdentifier": project.identifier, "versions": [[String: Any]]()]]
        #expect(Self.problems(in: empty, project: project).contains { $0.contains("no list of versions") })
        var other = root
        other["apps"] = [["bundleIdentifier": "org.example.other", "versions": try Self.entries(of: root)]]
        #expect(Self.problems(in: other, project: project).contains { $0.contains("no list of versions") })
    }

    // MARK: What the application's own reader makes of the file

    /// A build that has the file's newest entry, or is past it, is offered nothing, however it got there: the
    /// built build reading a file that trails it (1.2 reading the 1.1 file) is told of no update.
    @Test func theBuiltBuildIsOfferedNothingWhetherTheFileTrailsItOrHasIt() throws {
        let project = try Project.read()
        let build = try #require(Int(project.build))
        let root = try Self.fileObject()
        let states = try Self.variants(of: root, project: project)
        for (name, state) in [("trailing", states.trailing), ("published", states.published)] {
            let data = try JSONSerialization.data(withJSONObject: state)
            for installed in [build, build + 1] {
                #expect(try Self.read(installedBuild: installed, project: project, data: data) == .read(nil), "\(name) at \(installed)")
            }
        }
        let tracked = try Self.read(installedBuild: build, project: project)
        #expect(tracked == .read(nil))
        #expect(try Self.read(installedBuild: build + 1, project: project) == .read(nil))
    }

    /// A build before the built one, which the published file offers: 1.1 reading the file that has 1.2 is offered
    /// 1.2. In the state before the release it is offered the file's own newest release, the one it already is.
    @Test func aBuildBeforeThePublishedBuildIsOfferedIt() throws {
        let project = try Project.read()
        let build = try #require(Int(project.build))
        let states = try Self.variants(of: try Self.fileObject(), project: project)
        let published = try JSONSerialization.data(withJSONObject: states.published)
        let older = try Self.entries(of: states.trailing).compactMap { Int($0["buildVersion"] as? String ?? "") }
        for installed in older {
            let reading = try Self.read(installedBuild: installed, project: project, data: published)
            guard case .read(let version?) = reading else { Issue.record("build \(installed) is offered nothing: \(reading)"); continue }
            #expect(version.version == project.version && version.build == build, "\(version.label)")
            #expect(version.appFile.lastPathComponent == "Andarium-\(project.version)-\(project.build).ipa")
            #expect(version.minimumOS == UpdateOSVersion(project.deploymentTarget) && version.maximumOS == nil)
            let notes = try #require(version.notes, "the release page is not offered")
            #expect(notes.path.hasSuffix("/releases/tag/andarium-\(project.version)") && notes.host == version.appFile.host)
        }
        // A file that trails offers a build below its newest entry that entry, and none to the build that has it.
        let trailing = try JSONSerialization.data(withJSONObject: states.trailing)
        let newest = try #require(older.max())
        let below = try Self.read(installedBuild: newest - 1, project: project, data: trailing)
        guard case .read(let version?) = below else { Issue.record("no version for build \(newest - 1): \(below)"); return }
        #expect(version.build == newest)
        #expect(try Self.read(installedBuild: newest, project: project, data: trailing) == .read(nil))
    }

    /// The tracked file itself, whichever state it is in: its newest entry is offered to a build below it, with
    /// the file and the page its tag names, and to no build at or above it.
    @Test func theTrackedFilesNewestEntryIsOfferedToTheBuildsBelowIt() throws {
        let project = try Project.read()
        let root = try Self.fileObject()
        let entries = try Self.entries(of: root)
        let newest = try #require(entries.first)
        let version = try #require(newest["version"] as? String)
        let minimumOS = try #require(newest["minOSVersion"] as? String)
        let buildText = try #require(newest["buildVersion"] as? String)
        let build = try #require(Int(buildText))
        for installed in entries.dropFirst().compactMap({ Int($0["buildVersion"] as? String ?? "") }) + [build - 1] {
            let reading = try Self.read(installedBuild: installed, project: project)
            guard case .read(let offered?) = reading else { Issue.record("build \(installed) is offered nothing: \(reading)"); continue }
            #expect(offered.version == version && offered.build == build)
            #expect(offered.sizeBytes > 0)
            #expect(offered.minimumOS == UpdateOSVersion(minimumOS) && offered.maximumOS == nil)
            let name = "Andarium-\(version)-\(build).ipa"
            #expect(offered.appFile.lastPathComponent == name)
            #expect(offered.appFile.path.hasSuffix("/releases/download/andarium-\(version)/\(name)"))
            let notes = try #require(offered.notes, "the release page is not offered")
            #expect(notes.path.hasSuffix("/releases/tag/andarium-\(version)") && notes.host == offered.appFile.host)
        }
        #expect(try Self.read(installedBuild: build, project: project) == .read(nil))
    }

    /// Foundation reads a trailing comma and a comment without complaint, so the
    /// bytes are checked for what AltStore and SideStore refuse: the file is
    /// plain JSON, outside its strings no comment, no single quote and no comma
    /// before a closing bracket.
    @Test func theFileIsPlainJSON() throws {
        let text = try #require(String(data: Self.fileData(), encoding: .utf8))
        var inString = false
        var escaped = false
        var previous: Character = " "
        for character in text {
            if inString {
                if escaped { escaped = false } else if character == "\\" { escaped = true } else if character == "\"" { inString = false }
                continue
            }
            switch character {
            case "\"": inString = true
            case "/", "'": Issue.record("a comment or a single quote outside a string")
            case "}", "]": #expect(previous != ",", "a comma before a closing bracket")
            default: break
            }
            if !character.isWhitespace { previous = character }
        }
        #expect(!inString)
    }

    @Test func theFileIsOfTheRequiredShape() throws {
        let project = try Project.read()
        let data = try Self.fileData()
        #expect(data.count < UpdateFile.largestBytes)
        let root = try Self.fileObject()
        for key in ["name", "identifier", "sourceURL", "apps"] { #expect(root[key] != nil, "the source has no \(key)") }
        let apps = try #require(root["apps"] as? [[String: Any]])
        #expect(apps.count == 1)
        let app = try #require(apps.first)
        #expect(app["bundleIdentifier"] as? String == project.identifier)
        for key in ["name", "developerName", "localizedDescription", "iconURL"] {
            #expect(app[key] as? String != nil, "the app has no \(key)")
        }
        // Every entry's own fields: the version and the build are the entry's, not the project's, because the
        // file is updated after a release is published (`problems`).
        let versions = try #require(app["versions"] as? [[String: Any]])
        for entry in versions {
            #expect(entry["version"] as? String != nil)
            #expect(entry["buildVersion"] as? String != nil, "buildVersion must be a string")
            #expect(entry["minOSVersion"] as? String != nil)
            #expect(entry["size"] as? Int != nil, "size must be a whole number of bytes")
            let date = try #require(entry["date"] as? String)
            #expect(UpdateDay(date) != nil, "date is not ISO 8601")
            #expect(entry["downloadURL"] as? String != nil)
        }
        #expect(Self.problems(in: root, project: project) == [])
    }

    /// The icon the app's page names is a tracked file: an address on the
    /// branch the source is served from is the same path in this repository.
    @Test func theIconTheAppNamesIsInTheRepository() throws {
        let root = try Self.fileObject()
        let apps = try #require(root["apps"] as? [[String: Any]])
        let text = try #require(apps.first?["iconURL"] as? String)
        let url = try #require(URL(string: text))
        // /<account>/<repository>/<branch>/<path in the repository>
        let path = url.pathComponents.dropFirst(4).joined(separator: "/")
        #expect(path.hasPrefix("sideload/") && path.hasSuffix(".png"), "the icon is not a png of the sideload directory: \(path)")
        #expect(FileManager.default.fileExists(atPath: Self.repositoryFile(path).path), "\(path) is not tracked")
    }

    @Test func everyAddressInTheFileIsHTTPS() throws {
        func addresses(_ value: Any, key: String) -> [(String, String)] {
            switch value {
            case let text as String where key.hasSuffix("URL") || key == "website": return [(key, text)]
            case let object as [String: Any]: return object.flatMap { addresses($0.value, key: $0.key) }
            case let list as [Any]: return list.flatMap { addresses($0, key: key) }
            default: return []
            }
        }
        let found = addresses(try Self.fileObject(), key: "")
        #expect(found.count >= 5)
        for (key, text) in found {
            let url = try #require(URL(string: text), "\(key) is no address")
            #expect(url.scheme == "https", "\(key) is not https")
            #expect(url.user == nil && url.port == nil, "\(key) names a user or a port")
        }
    }

    @Test func theFileNamesTheAddressTheReadmeTellsPeopleToAdd() throws {
        let readme = try String(contentsOf: Self.repositoryFile("README.md"), encoding: .utf8)
        let root = try Self.fileObject()
        let address = try #require(root["sourceURL"] as? String)
        #expect(readme.contains("\n\(address)\n"), "the README does not give the source's own address")
        // The address is what a build is given as a host and a path.
        let url = try #require(URL(string: address))
        #expect(UpdateConfiguration.address(host: url.host ?? "", path: url.path)?.absoluteString == address)
    }
}
