import Foundation

enum TranscriptTextSanitizer {
    static func clean(_ text: String) -> String {
        // ASR and the editor normally persist clean text. Check for a token
        // prefix or noncanonical whitespace without copying the whole string.
        var space = true
        var needsCleanup = false
        for scalar in text.unicodeScalars {
            if scalar == " " {
                if space { needsCleanup = true; break }
                space = true
            } else {
                if scalar == "<" || scalar.properties.isWhitespace { needsCleanup = true; break }
                space = false
            }
        }
        if !needsCleanup && !space { return text }
        var remainder = text[...]
        var fragments: [Substring] = []

        while let opening = remainder.range(of: "<|") {
            fragments.append(remainder[..<opening.lowerBound])
            let afterOpening = remainder[opening.upperBound...]
            guard let closing = afterOpening.range(of: "|>") else {
                remainder = ""[...]
                break
            }
            remainder = afterOpening[closing.upperBound...]
        }
        fragments.append(remainder)

        return fragments
            .joined()
            .split(whereSeparator: \.isWhitespace)
            .joined(separator: " ")
    }

    static func nonEmpty(_ text: String) -> String? {
        let cleaned = clean(text)
        return cleaned.isEmpty ? nil : cleaned
    }
}
