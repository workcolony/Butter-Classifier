import Foundation

/// Safe resource lookup that never invokes SwiftPM's `Bundle.module`
/// (whose generated accessor calls `fatalError` when the `.bundle` isn't
/// present at the `.app` root or compile-time `.build/` path).
enum AppResources {
    private final class BundleToken {}
    private static let resourceBundleName = "ButterClassifier_ButterClassifier.bundle"

    static func url(forResource name: String, withExtension ext: String) -> URL? {
        // 1. Packaged .app: Contents/Resources/<name>.<ext>
        if let url = Bundle.main.url(forResource: name, withExtension: ext) {
            return url
        }

        // 2. Safely probe ButterClassifier_ButterClassifier.bundle across
        //    .app Contents/Resources, .app root, executable dir (swift run),
        //    and test bundle sibling dir (swift test).
        for bundle in candidateResourceBundles() {
            if let url = bundle.url(forResource: name, withExtension: ext) {
                return url
            }
        }

        // 3. Direct file fallback in Bundle.main.resourceURL
        if let resourceURL = Bundle.main.resourceURL {
            let direct = resourceURL.appendingPathComponent("\(name).\(ext)")
            if FileManager.default.fileExists(atPath: direct.path) {
                return direct
            }
        }

        return nil
    }

    private static func candidateResourceBundles() -> [Bundle] {
        var urls: [URL] = []
        if let resourceURL = Bundle.main.resourceURL {
            urls.append(resourceURL.appendingPathComponent(resourceBundleName))
        }
        urls.append(Bundle.main.bundleURL.appendingPathComponent(resourceBundleName))
        if let execDir = Bundle.main.executableURL?.deletingLastPathComponent() {
            urls.append(execDir.appendingPathComponent(resourceBundleName))
        }
        let codeBundle = Bundle(for: BundleToken.self)
        urls.append(codeBundle.bundleURL.appendingPathComponent(resourceBundleName))
        urls.append(codeBundle.bundleURL.deletingLastPathComponent().appendingPathComponent(resourceBundleName))
        if let codeResourceURL = codeBundle.resourceURL {
            urls.append(codeResourceURL.appendingPathComponent(resourceBundleName))
        }

        var seen = Set<String>()
        var bundles: [Bundle] = []
        for url in urls {
            let path = url.standardizedFileURL.path
            guard seen.insert(path).inserted,
                  let bundle = Bundle(url: url) else { continue }
            bundles.append(bundle)
        }
        return bundles
    }
}
