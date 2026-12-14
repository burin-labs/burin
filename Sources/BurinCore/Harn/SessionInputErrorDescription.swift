import Foundation
import BurinHostCoreBindings

public func sessionInputErrorDescription(_ error: any Error) -> String {
    if let inputError = error as? InputManagerError {
        return sessionInputErrorMessage(error: inputError)
    }
    return error.localizedDescription
}
