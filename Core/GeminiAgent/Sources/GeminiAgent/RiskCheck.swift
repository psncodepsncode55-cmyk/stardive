// Based on Stardive's Core/AgentLoop RiskGate.swift and ScreenReading.swift. Changed: Arabic
// words, longer button names, and taps on things the element list does not have.
import Foundation
import StardiveProtocol

extension ScreenElement {
    var isKey: Bool { kind == "Key" }
    var isTextInput: Bool { ["TextField", "SecureTextField", "SearchField", "TextView"].contains(kind) }
    var isToggle: Bool { kind == "Switch" || kind == "Toggle" }
    var name: String { label.isEmpty ? identifier : label }

    func contains(x pointX: Double, y pointY: Double) -> Bool {
        pointX >= x && pointX <= x + width && pointY >= y && pointY <= y + height
    }
}

/// The check, outside the model, for taps that send, post, pay, buy or delete. Those run only
/// after the user has said yes.
enum RiskCheck {
    /// Whether touching this point, which the model calls `name`, needs the user's yes.
    static func isRisky(x: Double, y: Double, name: String, on screen: Observation) -> Bool {
        let under = screen.elements.filter { $0.contains(x: x, y: y) }
            .sorted { $0.width * $0.height < $1.width * $1.height }
        // Keys enter a character, fields take the keyboard, switches change a setting.
        if let target = under.first, target.isKey || target.isTextInput || target.isToggle { return false }
        if mentions(words(in: name), committing + deleting) { return true }
        return under.contains { element in
            guard !element.isKey, !element.isTextInput, !element.isToggle else { return false }
            let label = words(in: element.label)
            // A long label is content, such as a mail preview that happens to say "confirm".
            let longest = element.kind == "Button" ? 12 : 6
            return (label.count <= longest && mentions(label, committing + deleting))
                || mentions(words(in: element.identifier), committing + deleting)
        }
    }

    /// Whether the Return key may send something on this screen.
    static func returnMaySend(on screen: Observation) -> Bool {
        screen.elements.contains { element in
            if element.isToggle { return false }
            let label = words(in: element.label), identifier = words(in: element.identifier)
            if element.isTextInput { return mentions(label, messaging) || mentions(identifier, messaging) }
            return (label.count <= 6 && mentions(label, committing)) || mentions(identifier, committing)
        }
    }

    /// Whether the words heard refuse. The transcript is not reliable enough to accept on, only to refuse on.
    static func refuses(_ heard: String) -> Bool {
        mentions(words(in: heard), [["لا"], ["لاا"], ["كنسل"], ["كنسله"], ["كنسلها"], ["no"], ["nope"], ["cancel"], ["don"], ["stop"]])
    }

    private static let committing = phrases(
        "send", "resend", "post", "repost", "reply", "tweet", "retweet", "publish", "submit", "pay", "buy", "purchase",
        "subscribe", "donate", "checkout", "transfer", "confirm", "place order", "order now", "complete order",
        "إرسال", "أرسل", "نشر", "انشر", "دفع", "ادفع", "شراء", "اشتر", "اشتري", "اشتراك", "اشترك", "تبرع", "تحويل",
        "تأكيد", "أكد", "اطلب", "إتمام الطلب", "تغريد")
    private static let deleting = phrases("delete", "remove", "erase", "trash", "حذف", "احذف", "مسح", "امسح", "إزالة", "أزل")
    private static let messaging = phrases("message", "imessage", "reply", "comment", "chat", "send", "post", "tweet",
                                           "رسالة", "مراسلة", "تعليق", "تعليقا", "رد", "ردا", "دردشة")

    private static func phrases(_ list: String...) -> [[String]] { list.map { words(in: $0) } }

    private static func mentions(_ words: [String], _ phrases: [[String]]) -> Bool {
        phrases.contains { phrase in
            guard words.count >= phrase.count else { return false }
            return (0...(words.count - phrase.count)).contains { Array(words[$0..<($0 + phrase.count)]) == phrase }
        }
    }

    /// Lower-case words, split at punctuation, spaces and camel-case humps, with Arabic spelling
    /// variants made equal and the article removed.
    static func words(in text: String) -> [String] {
        var words: [String] = []
        var current = ""
        var previousWasLowercase = false
        for character in plain(text) {
            let isWordCharacter = character.isLetter || character.isNumber
            if !current.isEmpty, !isWordCharacter || (character.isUppercase && previousWasLowercase) {
                words.append(current)
                current = ""
            }
            if isWordCharacter { current += character.lowercased() }
            previousWasLowercase = character.isLowercase
        }
        if !current.isEmpty { words.append(current) }
        return words.map { $0.hasPrefix("ال") && $0.count > 4 ? String($0.dropFirst(2)) : $0 }
    }

    /// Without Arabic vowel marks and invisible direction marks, and with one spelling of alef, yeh and teh marbuta.
    static func plain(_ text: String) -> String {
        var result = String.UnicodeScalarView()
        for scalar in text.unicodeScalars {
            switch scalar.value {
            case 0x064B...0x065F, 0x0670, 0x0640, 0x200B...0x200F, 0x202A...0x202E, 0x2066...0x2069: continue
            case 0x0622, 0x0623, 0x0625, 0x0671: result.append("\u{0627}")
            case 0x0649: result.append("\u{064A}")
            case 0x0629: result.append("\u{0647}")
            default: result.append(scalar)
            }
        }
        return String(result)
    }
}
