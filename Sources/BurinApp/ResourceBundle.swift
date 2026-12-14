import BurinCore
import Foundation

enum BurinAppResources {
    private final class BundleFinder {}

    static let bundle: Bundle = {
        if let bundle = locateResourceBundle(named: "burin_BurinApp", finder: BundleFinder.self) {
            return bundle
        }
        return .module
    }()
}
