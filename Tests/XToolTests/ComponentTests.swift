import Dependencies
import Foundation
import Testing
import XUtils
@testable import XToolSupport

@Test func swiftPMDirectoryUsesXDGConfigHome() throws {
    let directory = try XcodeInstallation.swiftPMDirectory(
        environment: ["XDG_CONFIG_HOME": "/xdg/config"],
        homeDirectory: URL(fileURLWithPath: "/home/test")
    )

    #expect(directory.path == "/xdg/config/swiftpm")
}

@Test func swiftPMDirectoryFallsBackToHomeDirectory() throws {
    let directory = try XcodeInstallation.swiftPMDirectory(
        environment: [:],
        homeDirectory: URL(fileURLWithPath: "/home/test")
    )

    #expect(directory.path == "/home/test/.swiftpm")
}

@Test func swiftPMDirectoryRejectsRelativeXDGConfigHome() {
    #expect(throws: StringError.self) {
        try XcodeInstallation.swiftPMDirectory(
            environment: ["XDG_CONFIG_HOME": "relative/config"],
            homeDirectory: URL(fileURLWithPath: "/home/test")
        )
    }
}

private func withTemporaryHome(
    _ body: (URL) async throws -> Void
) async throws {
    let homeDirectory = FileManager.default.temporaryDirectory
        .appendingPathComponent("ComponentTests-\(UUID().uuidString)", isDirectory: true)
        .resolvingSymlinksInPath()
    try FileManager.default.createDirectory(at: homeDirectory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: homeDirectory) }
    try await withDependencies {
        $0.persistentDirectory = homeDirectory.appending(path: "persistent")
        $0.out = CommandOutput(write: { _, _, _ in })
    } operation: {
        try await body(homeDirectory)
    }
}

/// Creates a minimal fake Xcode.app at `app`.
private func makeFakeXcode(at app: URL, version: String = "26.1") throws {
    let contents = app.appending(path: "Contents")
    for platform in ["iPhoneOS", "iPhoneSimulator", "MacOSX"] {
        try FileManager.default.createDirectory(
            at: contents.appending(path: "Developer/Platforms/\(platform).platform/Developer/SDKs/\(platform)26.1.sdk"),
            withIntermediateDirectories: true
        )
    }
    try Data("<plist/>".utf8).write(to: contents.appending(path: "Info.plist"))
    let versionPlist = try PropertyListSerialization.data(
        fromPropertyList: ["CFBundleShortVersionString": version, "ProductBuildVersion": "17B1"],
        format: .xml,
        options: 0
    )
    try versionPlist.write(to: contents.appending(path: "version.plist"))
    // not one of the children we retain
    try FileManager.default.createDirectory(at: contents.appending(path: "Applications"), withIntermediateDirectories: true)
}

// MARK: - Xcode selection

@Test func xcodeComponentReturnsNilWhenNotInstalled() async throws {
    try await withTemporaryHome { home in
        let xcode = try XcodeInstallation.selected(environment: [:], homeDirectory: home)
        #expect(xcode == nil)
        #expect(!FileManager.default.fileExists(atPath: home.appending(path: "persistent").path))
    }
}

@Test func xcodeFromEnvironment() async throws {
    try await withTemporaryHome { home in
        let app = home.appending(path: "Xcode.app")
        try makeFakeXcode(at: app)

        let xcode = try #require(try XcodeInstallation.selected(environment: ["XTL_XCODE_APP": app.path], homeDirectory: home))
        #expect(xcode.source == .environment)
        #expect(xcode.app.path == app.path)
        #expect(xcode.developerDirectory.path == app.appending(path: "Contents/Developer").path)
        #expect(xcode.version == "26.1 (17B1)")
    }
}

@Test(arguments: ["nope", "Xcode.app/Contents/Developer"])
func invalidXcodeAppThrows(path: String) async throws {
    try await withTemporaryHome { home in
        try makeFakeXcode(at: home.appending(path: "Xcode.app"))
        #expect(throws: Console.Error.self) {
            try XcodeInstallation.selected(
                environment: ["XTL_XCODE_APP": home.appending(path: path).path],
                homeDirectory: home
            )
        }
    }
}

// MARK: - Xcode installation

@Test(arguments: [XcodeInstaller.Method.copy, .hardlink, .symlink])
func installsXcodeFromApp(method: XcodeInstaller.Method) async throws {
    try await withTemporaryHome { home in
        let source = home.appending(path: "Xcode-beta.app")
        try makeFakeXcode(at: source)

        let installed = try await XcodeInstaller(input: .app(source), method: method).install()
        let app = XcodeInstallation.componentApp
        #expect(app.path == home.appending(path: "persistent/components/xcode/Xcode.app").path)
        #expect(installed.source == .component)
        #expect(installed.version == "26.1 (17B1)")
        #expect(installed.developerDirectory.appending(path: "Platforms/iPhoneOS.platform").dirExists)

        let symlinkTarget = try? FileManager.default.destinationOfSymbolicLink(atPath: app.path)
        switch method {
        case .symlink:
            #expect(symlinkTarget == source.path)
        case .copy, .hardlink:
            #expect(symlinkTarget == nil)
            // only the necessary bits are retained
            #expect(!app.appending(path: "Contents/Applications").dirExists)
        }

        #expect(!FileManager.default.fileExists(atPath: home.appending(path: "persistent/components/xcode.tmp").path))

        // uninstalling never touches the source
        #expect(try XcodeInstallation.uninstallComponent())
        #expect(!XcodeInstallation.componentApp.fileOrSymlinkExists)
        #expect(source.appending(path: "Contents/Developer/Platforms").dirExists)
        #expect(try !XcodeInstallation.uninstallComponent())
    }
}

@Test func installingXcodeReplacesExistingInstallation() async throws {
    try await withTemporaryHome { home in
        let first = home.appending(path: "First.app")
        let second = home.appending(path: "Second.app")
        try makeFakeXcode(at: first, version: "1.0")
        try makeFakeXcode(at: second, version: "2.0")

        try await XcodeInstaller(input: .app(first), method: .symlink).install()
        let installed = try await XcodeInstaller(input: .app(second), method: .copy).install()
        #expect(installed.version == "2.0 (17B1)")
        #expect(first.appending(path: "Contents/Developer").dirExists)
    }
}

@Test func linkingXIPIsRejected() async throws {
    try await withTemporaryHome { home in
        let xip = home.appending(path: "Xcode.xip")
        try Data("xar!".utf8).write(to: xip)
        let input = try XcodeInstaller.Input(path: xip.path)
        await #expect(throws: Console.Error.self) {
            try await XcodeInstaller(input: input, method: .symlink).install()
        }
        #expect(!XcodeInstallation.componentApp.fileOrSymlinkExists)
    }
}

// MARK: - Migration

@Test(arguments: ["darwin.xtoolsdk", "swiftpm", "xdg"])
func migratesLegacyXcode(location: String) async throws {
    try await withTemporaryHome { home in
        let environment = location == "xdg" ? ["XDG_CONFIG_HOME": home.appending(path: "xdg").path] : [:]
        let legacyBundle = location == "darwin.xtoolsdk"
            ? home.appending(path: "persistent/darwin.xtoolsdk")
            : try XcodeInstallation.swiftPMDirectory(environment: environment, homeDirectory: home)
                .appending(path: "swift-sdks/darwin.artifactbundle")
        try makeFakeXcode(at: legacyBundle.appending(path: "Xcode.app"))
        let toolset = legacyBundle.appending(path: "toolset/bin")
        try FileManager.default.createDirectory(at: toolset, withIntermediateDirectories: true)

        for _ in 0..<2 {
            let xcode = try #require(try XcodeInstallation.selected(environment: environment, homeDirectory: home))
            #expect(xcode.source == .component)
            #expect(xcode.developerDirectory.path == home.appending(
                path: "persistent/components/xcode/Xcode.app/Contents/Developer"
            ).path)
            #expect(xcode.version == "26.1 (17B1)")
        }
        #expect(!FileManager.default.fileExists(atPath: legacyBundle.path))
    }
}

@Test func migrationPrefersXtoolDirectory() async throws {
    try await withTemporaryHome { home in
        let newer = home.appending(path: "persistent/darwin.xtoolsdk")
        let older = home.appending(path: ".swiftpm/swift-sdks/darwin.artifactbundle")
        try makeFakeXcode(at: newer.appending(path: "Xcode.app"), version: "new")
        try makeFakeXcode(at: older.appending(path: "Xcode.app"), version: "old")

        let xcode = try #require(try XcodeInstallation.selected(environment: [:], homeDirectory: home))
        #expect(xcode.version == "new (17B1)")
        #expect(FileManager.default.fileExists(atPath: older.path))
    }
}

@Test func migrationIgnoresBundlesWithoutXcode() async throws {
    try await withTemporaryHome { home in
        let legacy = home.appending(path: "persistent/darwin.xtoolsdk")
        try FileManager.default.createDirectory(at: legacy.appending(path: "toolset"), withIntermediateDirectories: true)
        let xcode = try XcodeInstallation.selected(environment: [:], homeDirectory: home)
        #expect(xcode == nil)
        #expect(FileManager.default.fileExists(atPath: legacy.path))
    }
}

// MARK: - Darwin toolchain

@Test func darwinToolchainStatus() async throws {
    try await withTemporaryHome { _ in
        #expect(DarwinToolchain.installed() == nil)

        let root = DarwinToolchain.directory
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        // no version file: incomplete install
        #expect(DarwinToolchain.installed() == nil)

        try Data("old\n".utf8).write(to: DarwinToolchain.versionFile(in: root))
        let outdated = try #require(DarwinToolchain.installed())
        #expect(outdated.version == "old")
        #expect(!outdated.isUpToDate)
        #expect(outdated.binDirectory.path.hasSuffix("persistent/components/darwin-toolchain/bin"))

        try Data("\(DarwinToolchain.currentVersion)\n".utf8).write(to: DarwinToolchain.versionFile(in: root))
        #expect(try #require(DarwinToolchain.installed()).isUpToDate)

        // an up-to-date toolchain is used as is
        #expect(try await DarwinToolchain.current().root.path == root.path)

        try FileManager.default.removeItem(at: root)
        #expect(DarwinToolchain.installed() == nil)
    }
}

// MARK: - Extraction

@Test func extractRefusesToOverwriteExistingXcode() async throws {
    try await withTemporaryHome { home in
        let xip = home.appending(path: "Xcode.xip")
        try Data("xar!".utf8).write(to: xip)
        let existing = home.appending(path: "out/Xcode.app")
        try makeFakeXcode(at: existing)

        await #expect(throws: Console.Error.self) {
            try await XcodeInstaller.extractXcode(fromXIP: xip, to: existing)
        }
        #expect(existing.appending(path: "Contents/Developer/Platforms").dirExists)
        #expect(!home.appending(path: "out/Xcode.app.tmp").fileOrSymlinkExists)
    }
}

@Test func failedExtractionCleansUp() async throws {
    try await withTemporaryHome { home in
        let xip = home.appending(path: "Xcode.xip")
        // valid magic, garbage after
        try Data("xar!".utf8 + Array(repeating: 0, count: 64)).write(to: xip)
        let output = home.appending(path: "out")
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        try Data("hi".utf8).write(to: output.appending(path: "unrelated.txt"))
        // stale staging directory from an interrupted run
        try FileManager.default.createDirectory(at: output.appending(path: "Xcode.app.tmp"), withIntermediateDirectories: true)

        await #expect(throws: (any Error).self) {
            try await XcodeInstaller.extractXcode(fromXIP: xip, to: output.appending(path: "Xcode.app"))
        }
        #expect(try FileManager.default.contentsOfDirectory(atPath: output.path) == ["unrelated.txt"])
    }
}

@Test func extractCommandRejectsApp() async throws {
    try await withTemporaryHome { home in
        let app = home.appending(path: "Xcode.app")
        try makeFakeXcode(at: app)
        let output = home.appending(path: "out")
        await #expect(throws: Console.Error.self) {
            let command = try XcodeExtractCommand.parse([app.path, output.path])
            try await command.run()
        }
        #expect(!output.fileOrSymlinkExists)
    }
}

// MARK: - Darwin toolchain installation

/// Creates a fake Darwin toolchain with the given version, installed by default.
@discardableResult
private func makeFakeDarwinToolchain(
    at root: URL = DarwinToolchain.directory,
    version: String = DarwinToolchain.currentVersion
) throws -> DarwinToolchain {
    try FileManager.default.createDirectory(at: root.appending(path: "bin"), withIntermediateDirectories: true)
    try Data("tool".utf8).write(to: root.appending(path: "bin/xtool-emulate-tool"))
    try FileManager.default.createSymbolicLink(
        atPath: root.appending(path: "bin/strip").path,
        withDestinationPath: "xtool-emulate-tool"
    )
    try Data("\(version)\n".utf8).write(to: DarwinToolchain.versionFile(in: root))
    return try #require(DarwinToolchain(root: root))
}

@Test func noDarwinToolchainIsBundledWithDevBuilds() throws {
    // only Linux/build.sh adds it
    #expect(DarwinToolchain.bundled() == nil)
    // tests run in debug, which falls back to downloading
    #expect(try DarwinToolchain.usableBundled() == nil)
}

@Test func darwinToolchainIsInstalledByCopying() async throws {
    try await withTemporaryHome { home in
        let source = home.appending(path: "darwin-toolchain")
        let toolchain = try makeFakeDarwinToolchain(at: source)

        // replaces any existing installation
        try makeFakeDarwinToolchain(version: "old")
        let installed = try await toolchain.install()
        #expect(installed.isUpToDate)
        #expect(installed.root.path == DarwinToolchain.directory.path)
        let strip = try FileManager.default.destinationOfSymbolicLink(atPath: installed.binDirectory.appending(path: "strip").path)
        #expect(strip == "xtool-emulate-tool")
        #expect(!FileManager.default.fileExists(atPath: DarwinToolchain.directory.path + ".tmp"))
        // the source is left alone
        #expect(DarwinToolchain(root: source)?.isUpToDate == true)
    }
}

@Test func darwinToolchainVersionIncludesArch() {
    #expect(DarwinToolchain.version(for: .aarch64) != DarwinToolchain.version(for: .x86_64))
    #expect(DarwinToolchain.version(for: .aarch64).hasSuffix("arch=aarch64"))
}

@Test func exportRefusesToOverwrite() async throws {
    try await withTemporaryHome { home in
        let output = home.appending(path: "output")
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        try Data("keep".utf8).write(to: output.appending(path: "file.txt"))

        await #expect(throws: Console.Error.self) {
            try await DarwinToolchain.export(arch: .host, to: output)
        }
        #expect(try Data(contentsOf: output.appending(path: "file.txt")) == Data("keep".utf8))
    }
}
