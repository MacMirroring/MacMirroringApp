// Direct local update. Old installed bundles go to Trash, never stay in Applications.
import Foundation

func run(_ command: String, _ arguments: [String]) throws {
    let process = Process(); process.executableURL = URL(fileURLWithPath: command); process.arguments = arguments
    try process.run(); process.waitUntilExit()
    guard process.terminationStatus == 0 else { throw NSError(domain: "HostInstaller", code: Int(process.terminationStatus)) }
}
let fm = FileManager.default
let source = URL(fileURLWithPath: CommandLine.arguments.dropFirst().first ?? "build/MacMirroringHost/Build/Products/Release/MacMirroringHost.app").standardizedFileURL
let destination = URL(fileURLWithPath: "/Applications/Mac Mirroring.app")
let identifier = "com.macmirroring.host"
func info(_ url: URL) -> NSDictionary? { NSDictionary(contentsOf: url.appendingPathComponent("Contents/Info.plist")) }
guard info(source)?["CFBundleIdentifier"] as? String == identifier else { fatalError("Source is not the Mac Mirroring host") }
try run("/usr/bin/codesign", ["--verify", "--strict", source.path])
let check = Process(); check.executableURL = URL(fileURLWithPath: "/usr/bin/pgrep"); check.arguments = ["-x", "MacMirroringHost"]
check.standardOutput = FileHandle.nullDevice; try check.run(); check.waitUntilExit()
guard check.terminationStatus != 0 else { fatalError("Quit the running Mac Mirroring host before updating") }
let stage = destination.deletingLastPathComponent().appendingPathComponent(".MacMirroring-install-\(UUID().uuidString).app")
try run("/usr/bin/ditto", ["--norsrc", source.path, stage.path])
var previous: NSURL?
do {
    if fm.fileExists(atPath: destination.path) {
        guard info(destination)?["CFBundleIdentifier"] as? String == identifier else { fatalError("Destination is a different app") }
        try fm.trashItem(at: destination, resultingItemURL: &previous)
    }
    try fm.moveItem(at: stage, to: destination)
} catch {
    if !fm.fileExists(atPath: destination.path), let previous { try? fm.moveItem(at: previous as URL, to: destination) }
    try? fm.removeItem(at: stage)
    throw error
}
var removed = 0
for url in try fm.contentsOfDirectory(at: destination.deletingLastPathComponent(), includingPropertiesForKeys: nil) {
    guard url.lastPathComponent.hasPrefix("Mac Mirroring.previous"), url.pathExtension == "app",
          info(url)?["CFBundleIdentifier"] as? String == identifier else { continue }
    try fm.trashItem(at: url, resultingItemURL: nil); removed += 1
}
try run("/usr/bin/open", [destination.path])
print("Installed host build \(info(destination)?["CFBundleVersion"] ?? "?"). Removed \(removed) old rollback apps from Applications (moved to Trash).")
