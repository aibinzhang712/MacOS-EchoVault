import Foundation

/// Extracts all 10 macOS AppIcon PNG sizes from `Sources/Resources/EchoVaultSourceIcon.icns`
/// into `Sources/Resources/Assets.xcassets/AppIcon.appiconset/`.
/// Note: The menu bar icon is rendered dynamically via SF Symbols (`MenuBarGlyph`), so MenuBarIcon.imageset is left untouched.
let fm = FileManager.default
let baseDir = URL(fileURLWithPath: fm.currentDirectoryPath)
let resourcesDir = baseDir.appendingPathComponent("Sources/Resources", isDirectory: true)
let sourceIcns = resourcesDir.appendingPathComponent("EchoVaultSourceIcon.icns")
let assetsDir = resourcesDir.appendingPathComponent("Assets.xcassets", isDirectory: true)
let appIconSetDir = assetsDir.appendingPathComponent("AppIcon.appiconset", isDirectory: true)
let accentDir = assetsDir.appendingPathComponent("AccentColor.colorset", isDirectory: true)

guard fm.fileExists(atPath: sourceIcns.path) else {
    fputs("Error: Missing source icon at \(sourceIcns.path)\n", stderr)
    exit(1)
}

try fm.createDirectory(at: appIconSetDir, withIntermediateDirectories: true)
try fm.createDirectory(at: accentDir, withIntermediateDirectories: true)

let rootContents = """
{
  "info" : {
    "author" : "xcode",
    "version" : 1
  }
}
"""
try rootContents.write(to: assetsDir.appendingPathComponent("Contents.json"), atomically: true, encoding: .utf8)

let accentContents = """
{
  "colors" : [
    {
      "color" : {
        "color-space" : "srgb",
        "components" : {
          "alpha" : "1.000",
          "blue" : "0.886",
          "green" : "0.620",
          "red" : "0.000"
        }
      },
      "idiom" : "universal"
    }
  ],
  "info" : {
    "author" : "xcode",
    "version" : 1
  }
}
"""
try accentContents.write(to: accentDir.appendingPathComponent("Contents.json"), atomically: true, encoding: .utf8)

let tmpIconset = fm.temporaryDirectory.appendingPathComponent("EchoVaultExtract_\(UUID().uuidString).iconset", isDirectory: true)
defer { try? fm.removeItem(at: tmpIconset) }

let iconutilProc = Process()
iconutilProc.executableURL = URL(fileURLWithPath: "/usr/bin/iconutil")
iconutilProc.arguments = ["-c", "iconset", sourceIcns.path, "-o", tmpIconset.path]
try iconutilProc.run()
iconutilProc.waitUntilExit()
guard iconutilProc.terminationStatus == 0 else {
    fputs("Error: iconutil failed to extract \(sourceIcns.path)\n", stderr)
    exit(1)
}

struct IconEntry {
    let size: Int
    let scale: Int
    var extractedName: String {
        scale == 1 ? "icon_\(size)x\(size).png" : "icon_\(size)x\(size)@\(scale)x.png"
    }
    var targetName: String { "icon_\(size)x\(size)@\(scale)x.png" }
}

let entries: [IconEntry] = [
    .init(size: 16, scale: 1),
    .init(size: 16, scale: 2),
    .init(size: 32, scale: 1),
    .init(size: 32, scale: 2),
    .init(size: 128, scale: 1),
    .init(size: 128, scale: 2),
    .init(size: 256, scale: 1),
    .init(size: 256, scale: 2),
    .init(size: 512, scale: 1),
    .init(size: 512, scale: 2)
]

var jsonImages: [[String: String]] = []
for entry in entries {
    let src = tmpIconset.appendingPathComponent(entry.extractedName)
    let dst = appIconSetDir.appendingPathComponent(entry.targetName)
    if fm.fileExists(atPath: dst.path) {
        try fm.removeItem(at: dst)
    }
    try fm.copyItem(at: src, to: dst)
    jsonImages.append([
        "filename": entry.targetName,
        "idiom": "mac",
        "scale": "\(entry.scale)x",
        "size": "\(entry.size)x\(entry.size)"
    ])
}

let appIconJson = try JSONSerialization.data(
    withJSONObject: ["images": jsonImages, "info": ["author": "xcode", "version": 1]],
    options: [.prettyPrinted, .sortedKeys]
)
try appIconJson.write(to: appIconSetDir.appendingPathComponent("Contents.json"))

print("Updated AppIcon.appiconset from Sources/Resources/EchoVaultSourceIcon.icns")
