//
//  LineBreaks.swift
//  burin
//
//  Models write "\n". In a file with Windows line breaks their code has to
//  take on the file's.
//

import Foundation

extension String {
    /// The line break this text uses, by its first one.
    var lineBreak: String {
        let text = self as NSString
        let first = text.range(of: "\n", options: .literal).location
        return first != NSNotFound && first > 0 && text.character(at: first - 1) == 0x0D ? "\r\n" : "\n"
    }

    func withLineBreaks(_ lineBreak: String) -> String {
        replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\n", with: lineBreak)
    }
}
