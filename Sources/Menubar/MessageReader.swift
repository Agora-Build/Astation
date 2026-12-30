import AVFoundation

/// "Listen": reads one message at a time with the voices built into this Mac.
final class MessageReader: NSObject, ObservableObject, AVSpeechSynthesizerDelegate {
    struct Part: Equatable {
        let text: String
        let language: String
    }

    /// The rates at which the built-in voices take that much less time, measured.
    private static let speeds: [(name: String, rate: Float)] = [("1×", 0.5), ("1.25×", 0.544), ("1.5×", 0.586), ("2×", 0.68)]

    /// The message being read.
    @Published private(set) var message: String?
    @Published private(set) var paused = false
    @Published private var speed = 0
    var speedName: String { Self.speeds[speed].name }

    private lazy var synthesizer = makeSynthesizer()
    private let makeSynthesizer: () -> AVSpeechSynthesizer
    /// What is left to read, beginning with the part it is at.
    private var parts: [Part] = []
    /// How far it is in that part, and where the current utterance began.
    private var place = 0, began = 0
    private var utterance: AVSpeechUtterance?

    init(synthesizer: @escaping () -> AVSpeechSynthesizer = AVSpeechSynthesizer.init) {
        makeSynthesizer = synthesizer
    }

    func read(_ text: String, of message: String) {
        stop()
        parts = Self.parts(text)
        self.message = message
        speak()
    }

    func stop() {
        guard message != nil else { return }
        hush()
        (message, paused, parts, place) = (nil, false, [], 0)
    }

    func pauseOrContinue() {
        paused.toggle()
        paused ? hush() : speak()
    }

    func nextSpeed() {
        speed = (speed + 1) % Self.speeds.count
        // An utterance keeps the rate it began with.
        if !paused { hush(); speak() }
    }

    private func hush() {
        utterance = nil
        synthesizer.stopSpeaking(at: .immediate)
    }

    /// Goes on from the word it was at.
    private func speak() {
        guard let part = parts.first else { stop(); return }
        let next = AVSpeechUtterance(string: (part.text as NSString).substring(from: place))
        next.voice = AVSpeechSynthesisVoice(language: part.language)
        next.rate = Self.speeds[speed].rate
        (utterance, began) = (next, place)
        synthesizer.delegate = self
        synthesizer.speak(next)
    }

    func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, willSpeakRangeOfSpeechString range: NSRange, utterance: AVSpeechUtterance) {
        DispatchQueue.main.async { [self] in
            if utterance === self.utterance { place = began + range.location }
        }
    }

    func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        DispatchQueue.main.async { [self] in
            guard utterance === self.utterance else { return }
            parts.removeFirst()
            place = 0
            speak()
        }
    }

    /// The message's paragraphs, each in the Chinese or English voice of what it is mostly in: a Chinese voice can read
    /// some English, but not the other way round. No code, and an address only as "link". The phones read the same.
    static func parts(_ markdown: String) -> [Part] {
        let paragraphs = paragraphs(markdown)
        var language = paragraphs.lazy.compactMap { $0.flatMap(Self.language) }.first ?? english
        return paragraphs.map { words in
            language = words.flatMap(Self.language) ?? language
            let (code, link) = language == chinese ? ("跳过代码。", "链接") : ("Code skipped.", "link")
            return Part(text: words?.replacingOccurrences(of: address, with: link, options: .regularExpression) ?? code, language: language)
        }
    }

    private static let english = "en-US", chinese = "zh-CN"
    private static let address = #"https?://[^\s<>，。！？；、（）]*[\w/]"#

    private static func language(of words: String) -> String? {
        let words = words.replacingOccurrences(of: address, with: "", options: .regularExpression)
        func count(_ pattern: String) -> Int {
            (try? NSRegularExpression(pattern: pattern))?.numberOfMatches(in: words, range: NSRange(words.startIndex..., in: words)) ?? 0
        }
        let han = count(#"\p{Han}"#), latin = count(#"[A-Za-z][\w./-]*"#)
        return han + latin == 0 ? nil : han >= latin ? chinese : english
    }

    /// Its paragraphs, list items and table rows without Markdown's marks, nil for code.
    private static func paragraphs(_ markdown: String) -> [String?] {
        let text = (try? AttributedString(markdown: markdown)) ?? AttributedString(markdown)
        var found: [String?] = [], row: Int?, item: Int?
        for (intent, range) in text.runs[\.presentationIntent] {
            let blocks = intent?.components ?? []
            if blocks.contains(where: { if case .codeBlock = $0.kind { true } else { false } }) {
                if found.last != .some(nil) { found.append(nil) }
                continue
            }
            var words = String(text[range].characters).split(whereSeparator: \.isWhitespace).joined(separator: " ")
            guard words.range(of: #"[^\s\p{P}]"#, options: .regularExpression) != nil else { continue }
            let its = blocks.first { if case .tableRow = $0.kind { true } else { $0.kind == .tableHeaderRow } }?.identity
            if its != nil, its == row, let start = found.last ?? nil {
                found[found.count - 1] = start + ", " + words
                continue
            }
            row = its
            if let index = blocks.firstIndex(where: { if case .listItem = $0.kind { true } else { false } }), blocks[index].identity != item,
               case .listItem(let number) = blocks[index].kind {
                item = blocks[index].identity
                // A point after it would end the sentence.
                if blocks[index...].dropFirst().first?.kind == .orderedList { words = "\(number): " + words }
            }
            found.append(words)
        }
        return found
    }
}
