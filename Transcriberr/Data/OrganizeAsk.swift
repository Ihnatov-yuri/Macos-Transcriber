import Foundation
import SwiftData

/// "Put the missing meetings in Blits": Ask proposes which recordings belong
/// in a folder (or under a tag) from what the ones already there have in
/// common, and moves nothing until the person confirms.
///
/// The folder itself is the definition. The people whose voices are heard in
/// it, and the companies whose invites sit in it, are learned from its
/// recordings; a person counts only when nearly every filed recording they
/// are in is in that folder, so someone who is in Interviews as well is not
/// evidence for Blits. Then the recordings that are in no folder are checked
/// for those people and companies. The text model plays no part in choosing:
/// each proposal shows the evidence, such as a voice or an invite, so it
/// can be checked.
nonisolated enum OrganizeAsk {
    /// What one recording looks like to the matcher, as plain values.
    struct Fact: Sendable, Equatable {
        var id: UUID
        var title: String
        var date: Date
        var folderID: UUID?
        var folderName: String?
        var tags: [String]
        var isDictation: Bool
        var isArchived: Bool
        /// Named speakers and the words each said.
        var spoke: [String: Int]
        /// Lowercased addresses of the other people on the invite.
        var emails: [String]
    }

    enum Target: Equatable, Sendable {
        case folder(id: UUID, name: String)
        case tag(name: String)

        var name: String {
            switch self {
            case .folder(_, let name), .tag(let name): name
            }
        }
    }

    struct Evidence: Equatable, Sendable, Hashable {
        enum Kind: Sendable { case voice, domain }
        var kind: Kind
        /// The person's name, or the company's domain.
        var value: String
    }

    struct Item: Identifiable, Equatable, Sendable {
        var id: UUID
        var title: String
        var date: Date
        var evidence: [Evidence]
        /// Two or more separate signs: ticked in the list. One sign is
        /// shown, left unticked.
        var strong: Bool
        var currentFolder: String?
    }

    struct Proposal: Equatable, Sendable {
        var target: Target
        var items: [Item]
        /// What the folder's own recordings showed.
        var people: [String]
        var domains: [String]
        var members: Int
        /// Matches that sit in another folder and so were not offered.
        var inOtherFolders: Int
    }

    /// Words a person must say in a recording to count as being in it, so
    /// a stray line the speaker labelling got wrong is not evidence.
    static let minWords = 25
    /// Recordings in the folder a person or company must be in, and the
    /// share of the folder's recordings that is at least, so a voice heard in
    /// two of fifty is not a sign of the folder.
    static let minMembers = 3
    static let minMemberShare = 0.05
    /// Their share of the filed recordings they are in that sit in this
    /// folder.
    static let minShare = 0.85

    /// Mail providers say nothing about the company.
    static let freeMail: Set<String> = [
        "gmail.com", "googlemail.com", "outlook.com", "hotmail.com", "hotmail.nl", "live.com", "live.nl",
        "msn.com", "yahoo.com", "icloud.com", "me.com", "mac.com", "proton.me", "protonmail.com",
        "ziggo.nl", "kpnmail.nl", "xs4all.nl", "mail.com", "gmx.com", "gmx.net", "ukr.net", "i.ua", "meta.ua",
    ]

    static func fold(_ s: String) -> String {
        s.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil)
            .trimmingCharacters(in: .whitespaces)
    }

    static func domain(of email: String) -> String? {
        guard let at = email.lastIndex(of: "@") else { return nil }
        let d = email[email.index(after: at)...].lowercased().trimmingCharacters(in: .whitespaces)
        return d.contains(".") && !freeMail.contains(d) ? d : nil
    }

    // MARK: - Facts

    /// Every recording of the library, the Archive and the dictation history
    /// included, since the folder is learned from all of what it holds.
    static func facts(context: ModelContext, now: Date = Date()) throws -> [Fact] {
        let recordings = try context.fetch(FetchDescriptor<Recording>())
        return recordings.map { r in
            var spoke: [String: Int] = [:]
            // The dictation history is never filed, so its words are not counted.
            for s in (r.folder?.isDictation == true ? [] : r.segments) {
                guard let raw = s.speakerName, s.speaker != TranscriptionRunner.micSpeakerKey else { continue }
                let name = raw.trimmingCharacters(in: .whitespaces)
                guard !name.isEmpty, !SpeakerLabel.isPlaceholder(name), name != s.speaker else { continue }
                spoke[name, default: 0] += s.text.split(whereSeparator: \.isWhitespace).count
            }
            return Fact(
                id: r.id, title: r.title,
                date: Date(timeIntervalSince1970: TimeInterval(r.createdAtMillis) / 1000),
                folderID: r.folder?.id, folderName: r.folder?.name, tags: r.tags.map(\.name),
                isDictation: r.folder?.isDictation == true, isArchived: r.isArchived, spoke: spoke,
                emails: MeetingContext.decode(r.meetingContextJSON)?.emails ?? [])
        }
    }

    // MARK: - The proposal

    static func propose(facts: [Fact], target: Target, me: String = "") -> Proposal {
        let meKey = fold(me)
        func isMember(_ f: Fact) -> Bool {
            switch target {
            case .folder(let id, _): f.folderID == id
            case .tag(let name): f.tags.contains { fold($0) == fold(name) }
            }
        }
        /// People who said enough, and companies on the invite.
        func signs(_ f: Fact) -> Set<Evidence> {
            var out = Set<Evidence>()
            for (name, words) in f.spoke where words >= minWords && fold(name) != meKey {
                out.insert(Evidence(kind: .voice, value: name))
            }
            for email in f.emails {
                if let d = domain(of: email) { out.insert(Evidence(kind: .domain, value: d)) }
            }
            return out
        }
        // A person's name reads the same in every recording, whatever the case.
        func key(_ e: Evidence) -> String { "\(e.kind == .voice ? "v" : "d"):\(fold(e.value))" }

        let pool = facts.filter { !$0.isDictation }
        let members = pool.filter(isMember)
        // What a recording outside the folder says against it: it is filed
        // elsewhere (folder target) or carries other tags (tag target).
        func counts(against f: Fact) -> Bool {
            switch target {
            case .folder: f.folderID != nil
            case .tag: !f.tags.isEmpty
            }
        }
        let others = pool.filter { !isMember($0) && counts(against: $0) }

        var inside: [String: Int] = [:], outside: [String: Int] = [:], shown: [String: Evidence] = [:]
        for f in members { for e in signs(f) { inside[key(e), default: 0] += 1; shown[key(e)] = shown[key(e)] ?? e } }
        for f in others { for e in signs(f) { outside[key(e), default: 0] += 1 } }
        let needed = max(minMembers, Int((Double(members.count) * minMemberShare).rounded(.up)))
        let qualified = Set(inside.compactMap { k, n -> String? in
            guard n >= needed else { return nil }
            return Double(n) / Double(n + (outside[k] ?? 0)) >= minShare ? k : nil
        })

        var items: [Item] = []
        var elsewhere = 0
        for f in pool where !isMember(f) && !f.isArchived {
            let matched = signs(f).filter { qualified.contains(key($0)) }
                .sorted { ($0.kind == .voice ? 0 : 1, $0.value) < ($1.kind == .voice ? 0 : 1, $1.value) }
            guard !matched.isEmpty else { continue }
            if case .folder = target, f.folderID != nil { elsewhere += 1; continue }
            items.append(Item(id: f.id, title: f.title, date: f.date, evidence: matched,
                              strong: matched.count >= 2, currentFolder: f.folderName))
        }
        items.sort { ($0.strong ? 0 : 1, -$0.date.timeIntervalSince1970) < ($1.strong ? 0 : 1, -$1.date.timeIntervalSince1970) }
        let names = qualified.compactMap { shown[$0] }
        return Proposal(
            target: target, items: items,
            people: names.filter { $0.kind == .voice }.map(\.value).sorted(),
            domains: names.filter { $0.kind == .domain }.map(\.value).sorted(),
            members: members.count, inOtherFolders: elsewhere)
    }

    // MARK: - Reading a request

    /// What a request in the Ask box is for.
    enum Route: Equatable {
        case organize(Target)
        case settings
        case question
    }

    /// Words that ask for a recording to be filed. English, Ukrainian, Dutch.
    /// Whole words; a trailing "*" matches any ending ("organi*" is organise,
    /// organize, organising), so "tag" is not found in "stage".
    private static let fileVerbs = [
        "move", "moves", "moved", "put", "add", "file", "assign", "tag", "tagged", "label", "sort",
        "organi*", "missing", "belong*",
        "додай*", "перемісти*", "познач*", "поклади*", "віднес*", "розклад*", "відсортуй*", "тегни*", "додати",
        "verplaats*", "voeg*", "zet", "sorteer*", "ontbrekend*",
    ]
    /// Phrases that change a setting wherever they stand.
    private static let settingPhrases = [
        "turn on", "turn off", "switch on", "switch off", "enable", "disable",
        "увімкни", "вимкни", "ввімкни", "schakel", "zet aan", "zet uit",
    ]
    /// Phrases that only mean a setting at the start of the request ("change
    /// the pricing" inside a sentence is about the meetings).
    private static let settingStarts = ["set the", "set my", "change the", "change my", "зміни налашт", "wijzig de"]
    private static let politeStarts = ["please ", "can you ", "could you ", "will you ", "would you "]
    private static let questionStarts = [
        "what", "when", "who", "why", "how", "which", "where", "did", "do we", "does", "is there",
        "що", "коли", "хто", "чому", "як", "який", "де", "wat", "wanneer", "wie", "waarom", "hoe", "welke",
    ]

    private static func words(_ text: String) -> [String] {
        fold(text).split { !$0.isLetter && !$0.isNumber }.map(String.init)
    }

    private static func hasVerb(_ list: [String], in words: [String]) -> Bool {
        list.contains { verb in
            let v = fold(verb)
            return v.hasSuffix("*") ? words.contains { $0.hasPrefix(v.dropLast()) } : words.contains(v)
        }
    }

    /// Whether the request is worded as a setting change, question or not.
    static func mentionsSetting(_ request: String) -> Bool {
        let w = words(request)
        let padded = " " + w.joined(separator: " ") + " "
        if settingPhrases.contains(where: { padded.contains(" \(fold($0)) ") }) { return true }
        var text = w.joined(separator: " ") + " "
        for p in politeStarts where text.hasPrefix(p) { text = String(text.dropFirst(p.count)) }
        return settingStarts.contains { text.hasPrefix(fold($0) + " ") }
    }

    static func route(_ request: String, folders: [(id: UUID, name: String)], tags: [String]) -> Route {
        let text = fold(request)
        let w = words(request)
        let startsAsQuestion = questionStarts.contains { w.joined(separator: " ").hasPrefix(fold($0) + " ") }
        if hasVerb(fileVerbs, in: w), !startsAsQuestion || !text.hasSuffix("?"), let target = target(in: text, folders: folders, tags: tags) {
            return .organize(target)
        }
        if mentionsSetting(request), !startsAsQuestion { return .settings }
        return .question
    }

    /// The folder or tag the request names: the longest name that appears as
    /// whole words. A folder wins over a tag of the same length unless the
    /// request says "tag".
    static func target(in text: String, folders: [(id: UUID, name: String)], tags: [String]) -> Target? {
        let padded = " " + fold(text).split { !$0.isLetter && !$0.isNumber }.joined(separator: " ") + " "
        func named(_ name: String) -> Bool {
            let n = fold(name).split { !$0.isLetter && !$0.isNumber }.joined(separator: " ")
            return !n.isEmpty && padded.contains(" \(n) ")
        }
        let asksForTag = padded.contains(" tag ") || padded.contains(" tagged ") || padded.contains(" label ")
        let folder = folders.filter { named($0.name) && $0.name.caseInsensitiveCompare(Folder.dictationName) != .orderedSame }.max { $0.name.count < $1.name.count }
        let tag = tags.filter(named).max { $0.count < $1.count }
        switch (folder, tag) {
        case (let f?, let t?): return asksForTag && t.count >= f.name.count ? .tag(name: t) : .folder(id: f.id, name: f.name)
        case (let f?, nil): return .folder(id: f.id, name: f.name)
        case (nil, let t?): return .tag(name: t)
        default: return nil
        }
    }
}
