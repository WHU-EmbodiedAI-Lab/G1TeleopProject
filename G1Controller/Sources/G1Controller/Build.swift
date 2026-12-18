import Foundation

/// Single source of truth for the console version. Every feature update must
/// bump `build` (and `version` when the minor changes); scripts/build.sh
/// copies both into the app bundle's Info.plist automatically.
enum Build {
    static let version = "1.7.2"
    static let build = "20"
    static let label = "版本 \(version)（构建 \(build)）"
}
