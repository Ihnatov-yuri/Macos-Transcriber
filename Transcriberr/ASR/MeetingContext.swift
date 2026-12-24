import AppKit
import EventKit
import Foundation

/// What the calendar knows about a meeting before a word of it is heard:
/// the invite's title, who was invited, the names and terms written in the
/// invite, and the names that keep coming up in earlier meetings with the
/// same people. A run gets these as vocabulary for that run only: the word
/// vote settles a split between the engines in their favour, the vocabulary
/// pass puts the invite's spelling on near misses, and the arbiter
/// is told what meeting it is reading.
nonisolated struct MeetingContext: Codable, Sendable, Equatable {
    var title: String
    /// Display names of the other attendees (not the user).
    var attendees: [String]
    /// Lowercased email addresses of the other attendees: how earlier
    /// meetings with the same people are found.
    var emails: [String]
    /// Names and terms from the invite's title, location and notes.
    var inviteTerms: [String]
    /// Names that recur in the user's earlier recordings of meetings with
    /// these people. Transcribed text, so a hint, never a forced spelling.
    var pastTerms: [String] = []
    var pastMeetings: Int = 0
    /// The words the WORD VOTE may treat as authoritative: single words of
    /// the calendar terms that no dictionary knows. "Kees van der Berg"
    /// gives "Kees" and "Berg", never "van" or "der"; "Will Smith" never
    /// "will". Filled where the context is built (the spell checker runs
    /// on the main thread); optional so older stored contexts decode.
    var voteTerms: [String]? = nil
    var start: Date
    var end: Date

    /// Spellings the invite vouches for: the attendees' names, word by word
    /// as well as whole ("Kees", "van", "Dijk" — engines hear one at a time).
    var calendarTerms: [String] {
        var out: [String] = []
        // An all-hands invite lists people who mostly never speak; forty
        // names as forced spellings only invite false corrections.
        for name in attendees where attendees.count <= Self.maxNamedAttendees {
            out.append(name)
            out += name.split(separator: " ").map(String.init).filter { $0.count >= 3 && $0.first!.isUppercase }
        }
        out += inviteTerms
        return Self.dedup(out)
    }

    /// Everything that goes into the vote and the text model's prompts.
    /// What the vote and the text model treat as authoritative: the calendar's own
    /// spellings only. Past meetings' terms are transcribed text (an old
    /// draft's "Kaico" would cancel the user's "Kaiko" in the vote), so
    /// they reach the text model as a hint and nowhere else.
    var allTerms: [String] { calendarTerms }

    /// The text model's lines for this meeting: who, then the spellings, each list
    /// capped so the user's own vocabulary after it is never crowded out.
    var promptBlock: String {
        var s = promptLine + "\n"
        let spellings = calendarTerms.joined(separator: ", ")
        if !spellings.isEmpty { s += "Spellings from the invite: \(spellings.prefix(250))\n" }
        let past = pastTerms.joined(separator: ", ")
        if !past.isEmpty { s += "Names said in earlier meetings with these people (hints only): \(past.prefix(200))\n" }
        return s
    }

    /// One line for the arbiter's prompt.
    /// Invite text written by whoever sent it, as one short line: it goes
    /// into the text model's prompt and must not carry instructions or layout.
    static func promptSafe(_ s: String, max: Int) -> String {
        String(s.split(whereSeparator: \.isNewline).joined(separator: " ")
            .replacingOccurrences(of: #"[<>{}\[\]`]"#, with: " ", options: .regularExpression)
            .prefix(max)).trimmingCharacters(in: .whitespaces)
    }

    var promptLine: String {
        var s = "Meeting: \(Self.promptSafe(title, max: 80))"
        if !attendees.isEmpty {
            s += ". Attendees: \(attendees.prefix(Self.maxNamedAttendees).map { Self.promptSafe($0, max: 40) }.joined(separator: ", "))"
            if attendees.count > Self.maxNamedAttendees { s += " and \(attendees.count - Self.maxNamedAttendees) more" }
        }
        return s + "."
    }

    static let maxNamedAttendees = 15

    /// See `voteTerms`. Main thread (or it hops there for the checker).
    static func voteTerms(from terms: [String]) -> [String] {
        dedup(terms.flatMap { $0.split(separator: " ").map(String.init) }
            .filter { $0.count >= 3 && !isOrdinaryWord($0) })
    }

    /// An invite name and a person's name are the same person: equal full
    /// names, or one is a single name equal to the other's first name
    /// ("Sean" and "Sean Benson"). Case, accents and punctuation are ignored.
    static func sameName(_ a: String, _ b: String) -> Bool {
        func words(_ s: String) -> [String] {
            s.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
                .split { !$0.isLetter && !$0.isNumber }.map(String.init)
        }
        let x = words(a), y = words(b)
        guard let fx = x.first, let fy = y.first else { return false }
        if x == y { return true }
        return (x.count == 1 || y.count == 1) && fx == fy
    }

    static func dedup(_ terms: [String]) -> [String] {
        var seen = Set<String>()
        return terms.filter { !$0.isEmpty && seen.insert($0.lowercased()).inserted }
    }

    static func encode(_ c: MeetingContext?) -> String? {
        guard let c, let data = try? JSONEncoder().encode(c) else { return nil }
        return String(decoding: data, as: UTF8.self)
    }

    static func decode(_ json: String?) -> MeetingContext? {
        guard let json else { return nil }
        return try? JSONDecoder().decode(MeetingContext.self, from: Data(json.utf8))
    }

    // MARK: - Terms from invite text

    /// Video-call boilerplate every invite carries ("Join Microsoft Teams
    /// Meeting", "Meeting ID", "Passcode") and capitalized ordinary words.
    static let boilerplate: Set<String> = [
        "microsoft", "teams", "zoom", "google", "meet", "webex", "join", "meeting", "passcode", "password",
        "dial", "click", "here", "learn", "more", "help", "options", "phone", "conference", "id", "call",
        "video", "audio", "online", "link", "invite", "invitation", "calendar", "event", "agenda", "notes",
        "please", "hi", "hello", "dear", "thanks", "thank", "regards", "best", "sync", "weekly", "daily",
        "monthly", "catch", "check", "update", "review", "intro", "follow", "kick", "off", "the", "and",
        "for", "with", "about", "from", "this", "that", "your", "our", "you", "will", "can", "are", "not",
        "monday", "tuesday", "wednesday", "thursday", "friday", "saturday", "sunday",
        "january", "february", "march", "april", "may", "june", "july", "august", "september", "october",
        "november", "december", "europe", "amsterdam", "time", "zone", "cet", "cest", "utc", "gmt", "local",
        "organizer", "organiser", "required", "optional", "attendees", "tentative", "accepted", "declined",
        "only", "need", "needed", "skype", "slack", "room", "office", "building", "floor", "teams",
    ]

    /// Names and terms in free invite text: capitalized words that do not
    /// start a sentence, CamelCase and codes ("KimKim", "LLMs4EU"), and runs
    /// of them ("Blits Insurance"). URLs, emails and boilerplate are skipped.
    static func terms(in text: String) -> [String] { dedup(termOccurrences(in: text.prefix(2000))) }

    /// Every name-like occurrence in `text`, repeats included.
    static func termOccurrences(in text: some StringProtocol) -> [String] {
        let cleaned = String(text)
            .replacingOccurrences(of: #"\S*(https?://|www\.|@)\S*"#, with: " . ", options: .regularExpression)
            .replacingOccurrences(of: #"[_=*#<>|\[\](){}"]"#, with: " . ", options: .regularExpression)
        var out: [String] = []
        for sentence in cleaned.split(whereSeparator: { ".!?\n:;".contains($0) }) {
            let words = sentence.split(separator: " ").map { $0.trimmingCharacters(in: .punctuationCharacters) }
                .filter { !$0.isEmpty }
            var run: [String] = []
            func flush() {
                if run.count > 1 { out.append(run.joined(separator: " ")) }
                out += run
                run = []
            }
            for (i, w) in words.enumerated() {
                let key = w.lowercased()
                let hasDigit = w.contains(where: \.isNumber)
                let uppers = w.filter(\.isUppercase).count
                let isTerm = w.count >= 3 && !boilerplate.contains(key) && w.first!.isLetter
                    && (uppers >= 2 || (hasDigit && w.contains(where: \.isLetter))
                        || (uppers == 1 && w.first!.isUppercase && i > 0))
                if isTerm { run.append(w) } else { flush() }
            }
            flush()
        }
        // An all-caps word of 6+ letters is shouting, not an acronym.
        return out.filter { !($0.count >= 6 && $0 == $0.uppercased() && !$0.contains(" ")) }
    }

    // MARK: - Calendar

    /// The pref key; on by default.
    static let enabledKey = "ui.meetingContext"
    static var isEnabled: Bool {
        UserDefaults.standard.object(forKey: enabledKey) as? Bool ?? true
    }

    /// Calendar access. `ask` shows the system prompt when the user has
    /// not answered yet; it is asked when a meeting STARTS (the user is at
    /// the Mac) or when the setting is switched on, never from a run, which
    /// would sit waiting on the prompt.
    static func requestAccess(_ store: EKEventStore, ask: Bool = false) async -> Bool {
        switch EKEventStore.authorizationStatus(for: .event) {
        case .fullAccess: return true
        case .notDetermined where ask: return (try? await store.requestFullAccessToEvents()) ?? false
        default: return false
        }
    }

    /// When a recording was spoken, for recordings made in the app. A
    /// meeting's file name carries its start ("meeting_<ms>_…"); a voice
    /// recording is saved at Stop, so it started `duration` before it was
    /// created. Merged, split and imported files are nil: their timestamps
    /// say when they were made in the library, not when anyone spoke.
    static func recordedInterval(audioPath: String, createdAtMillis: Int64, duration: Double) -> DateInterval? {
        let name = URL(fileURLWithPath: audioPath).lastPathComponent
        // max(NaN, 1) is NaN, and DateInterval traps on a NaN duration.
        let length = duration.isFinite ? max(duration, 1) : 1
        if name.hasPrefix("meeting_") {
            let parts = name.split(separator: "_")
            guard parts.count >= 2, let ms = Double(parts[1]), ms > 1_000_000_000_000 else { return nil }
            return DateInterval(start: Date(timeIntervalSince1970: ms / 1000), duration: length)
        }
        if name.hasPrefix("Recording_") {
            // The row is created at Stop, in UTC: the start is `duration`
            // before it. A recording recovered after a crash had its row made
            // from the file's creation date, which is its START; the name's
            // local-time stamp ("Recording_yyyy-MM-dd_HH-mm-ss-…") tells the
            // two apart. The stamp is never used as the time itself: read in
            // another time zone it is off by the difference.
            let created = Date(timeIntervalSince1970: Double(createdAtMillis) / 1000)
            let stamp = name.dropFirst("Recording_".count).prefix(19)
            if let named = recordingStamp.date(from: String(stamp)), abs(named.timeIntervalSince(created)) < 120 {
                return DateInterval(start: created, duration: length)
            }
            return DateInterval(start: created.addingTimeInterval(-length), duration: length)
        }
        return nil
    }

    /// The start of a recording whose row has none. Where the file name does
    /// not tell either: a split or merged recording's row keeps when the meeting ended, so its
    /// start is its length before that (the gap between merged parts is not
    /// known); an imported file has only the time it was imported.
    static func shownStart(audioPath: String, createdAtMillis: Int64, duration: Double) -> Date {
        if let known = recordedInterval(audioPath: audioPath, createdAtMillis: createdAtMillis, duration: duration) {
            return known.start
        }
        let created = Date(timeIntervalSince1970: Double(createdAtMillis) / 1000)
        let name = URL(fileURLWithPath: audioPath).lastPathComponent
        guard name.hasPrefix("split_") || name.hasPrefix("merged_"), duration.isFinite else { return created }
        return created.addingTimeInterval(-max(0, duration))
    }

    /// One overlapping invite as the pick sees it: plain values, so the
    /// choice is testable without a calendar.
    struct Candidate: Equatable {
        var start: Date
        var end: Date
        /// The user accepted the invite or organised it.
        var accepted: Bool
        /// The invite lists other people.
        var hasPeople: Bool
    }

    /// Which candidate the recording belongs to, or nil. A candidate must
    /// cover most of the recording or ten minutes of it. Among those, the
    /// best match of the two time spans wins (overlap over union), so a
    /// three-hour focus block or an all-day-ish workshop does not beat the
    /// half-hour call that starts and ends with the recording, as it would if
    /// the longest overlap won: a long block overlaps everything inside it.
    /// Double-booked slots match equally; then an accepted invite beats a
    /// tentative or unanswered one, and one with people beats a bare block.
    static func bestCandidate(_ candidates: [Candidate], start: Date, end: Date) -> Int? {
        let duration = end.timeIntervalSince(start)
        guard duration > 0 else { return nil }
        var best: (index: Int, score: Double)?
        for (i, c) in candidates.enumerated() {
            let overlap = min(end, c.end).timeIntervalSince(max(start, c.start))
            guard overlap >= min(600, duration * 0.5) else { continue }
            let union = max(end, c.end).timeIntervalSince(min(start, c.start))
            let match = union > 0 ? overlap / union : 0
            let score = match + (c.accepted ? 0.1 : 0) + (c.hasPeople ? 0.05 : 0)
            if best == nil || score > best!.score { best = (i, score) }
        }
        return best?.index
    }

    /// The user accepted the event or organised it. An event without
    /// attendees is the user's own and counts as accepted.
    static func isAccepted(_ e: EKEvent) -> Bool {
        guard let people = e.attendees, !people.isEmpty else { return true }
        if e.organizer?.isCurrentUser == true { return true }
        return people.first(where: \.isCurrentUser)?.participantStatus == .accepted
    }

    /// The invite the recording belongs to: a timed event with other people
    /// in it (or at least a title), chosen by `bestCandidate`.
    @concurrent
    static func lookup(start: Date, end: Date, store: EKEventStore = EKEventStore(),
                       ask: Bool = false) async -> MeetingContext? {
        guard end.timeIntervalSince(start) >= 60, await requestAccess(store, ask: ask) else { return nil }
        let pred = store.predicateForEvents(withStart: start.addingTimeInterval(-3600),
                                            end: end.addingTimeInterval(3600), calendars: nil)
        let events = store.events(matching: pred)
            .filter { !$0.isAllDay && $0.availability != .free && isUsersMeeting($0) }
        let candidates = events.map { e in
            Candidate(start: e.startDate, end: e.endDate, accepted: isAccepted(e),
                      hasPeople: !(e.attendees ?? []).filter { !$0.isCurrentUser }.isEmpty)
        }
        guard let i = bestCandidate(candidates, start: start, end: end) else { return nil }
        let event = events[i]
        if candidates.count > 1 {
            AppLog.info("context", "\(candidates.count) invites overlap the recording; picked '\(event.title ?? "?")'")
        }
        let mc = context(of: event)
        // A personal block ("Gathering thoughts", "Picking up my daughter")
        // has nobody in it and nothing to spell.
        return mc.attendees.isEmpty && mc.inviteTerms.isEmpty ? nil : mc
    }

    private static let recordingStamp: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd_HH-mm-ss"
        return f
    }()

    /// An invite term worth forcing as a spelling: a code, CamelCase, or a
    /// word no dictionary knows ("Kaiko", "Blits Insurance"). Title words
    /// like "Rollout" or "Planning" are not: given to the vocabulary pass,
    /// "roll out" would become "Rollout" in the text.
    static func isCoined(_ term: String) -> Bool {
        term.split(separator: " ").contains { w in
            let word = String(w)
            return word.filter(\.isUppercase).count >= 2 || word.contains(where: \.isNumber)
                || !isOrdinaryWord(word)
        }
    }

    /// Known to the English or Dutch dictionary (Latin script) or the
    /// Ukrainian one (Cyrillic). Not Polish or German: the Polish checker
    /// accepts "kaiko" and "neona" as inflections.
    static func isOrdinaryWord(_ word: String) -> Bool {
        if !Thread.isMainThread { return DispatchQueue.main.sync { isOrdinaryWord(word) } }
        let w = word.lowercased()
        let cyrillic = w.unicodeScalars.contains { (0x400...0x52F).contains($0.value) }
        let checker = NSSpellChecker.shared
        return (cyrillic ? ["uk"] : ["en", "nl"]).filter { checker.availableLanguages.contains($0) }.contains {
            checker.checkSpelling(of: w, startingAt: 0, language: $0, wrap: false,
                                  inSpellDocumentWithTag: 0, wordCount: nil).location == NSNotFound
        }
    }

    /// An event the user was actually in: not a subscribed or birthday
    /// calendar, not declined, and when it lists people, the user is one of
    /// them (a colleague's shared calendar shows meetings the user is not in).
    static func isUsersMeeting(_ e: EKEvent) -> Bool {
        if let cal = e.calendar, cal.type == .subscription || cal.type == .birthday { return false }
        guard let people = e.attendees, !people.isEmpty else { return true }
        if e.organizer?.isCurrentUser == true { return true }
        guard let me = people.first(where: \.isCurrentUser) else { return false }
        return me.participantStatus != .declined
    }

    static func context(of event: EKEvent) -> MeetingContext {
        var names: [String] = [], emails: [String] = []
        var people = event.attendees ?? []
        if let org = event.organizer, !people.contains(where: { $0.url == org.url }) { people.append(org) }
        for p in people where !p.isCurrentUser {
            let email = p.url.absoluteString.lowercased().replacingOccurrences(of: "mailto:", with: "")
            if email.contains("@") { emails.append(email) }
            // Rooms and groups are participants too; they are not names.
            guard p.participantType == .person || p.participantType == .unknown,
                  let name = p.name?.trimmingCharacters(in: .whitespaces), !name.isEmpty,
                  !name.contains("@") else { continue }
            names.append(name)
        }
        let text = [event.title ?? "", event.location ?? "", event.notes ?? ""].joined(separator: "\n")
        let nameWords = Set(names.flatMap { $0.lowercased().split(separator: " ").map(String.init) })
        return MeetingContext(
            title: event.title ?? "Meeting",
            attendees: dedup(names),
            emails: dedup(emails),
            inviteTerms: terms(in: text).filter { !nameWords.contains($0.lowercased()) && isCoined($0) },
            start: event.startDate, end: event.endDate)
    }

    /// Earlier events (newest first, up to `limit`) that share at least one
    /// attendee with `context`: where to look for the user's past meetings
    /// with the same people.
    static func pastEvents(sharing context: MeetingContext, days: Int = 180, limit: Int = 8,
                           store: EKEventStore = EKEventStore()) -> [DateInterval] {
        guard !context.emails.isEmpty,
              EKEventStore.authorizationStatus(for: .event) == .fullAccess else { return [] }
        let want = Set(context.emails)
        let from = context.start.addingTimeInterval(-Double(days) * 86_400)
        let pred = store.predicateForEvents(withStart: from, end: context.start.addingTimeInterval(-60), calendars: nil)
        return store.events(matching: pred)
            .filter { e in
                !e.isAllDay && (e.attendees ?? []).contains { p in
                    want.contains(p.url.absoluteString.lowercased().replacingOccurrences(of: "mailto:", with: ""))
                }
            }
            .sorted { $0.startDate > $1.startDate }
            .prefix(limit)
            .map { DateInterval(start: $0.startDate, end: max($0.startDate, $0.endDate)) }
    }

    /// Names said in earlier meetings with the same people: name-like words
    /// (`terms(in:)`) found in at least two of the transcripts, or three
    /// times in one. Most meetings first, then most mentions, at most `limit`.
    static func recurringTerms(in transcripts: [String], excluding known: [String], limit: Int = 40) -> [String] {
        let skip = Set(known.map { $0.lowercased() })
        // Known terms and their near misses ("Kaico" beside "Kaiko").
        let knownNorms = known.map { DisputeIndex.norm($0) }.filter { $0.count >= 3 }
        var nearKnown: [String: Bool] = [:]
        var docs: [String: Set<Int>] = [:], count: [String: Int] = [:], spelling: [String: String] = [:]
        for (i, t) in transcripts.enumerated() {
            for term in termOccurrences(in: t) where !term.contains(" ") {
                let k = term.lowercased()
                guard !skip.contains(k) else { continue }
                if nearKnown[k] == nil {
                    let n = DisputeIndex.norm(term)
                    nearKnown[k] = knownNorms.contains { EnsembleBackend.readingsAlike($0, n) }
                }
                guard nearKnown[k] == false else { continue }
                docs[k, default: []].insert(i)
                count[k, default: 0] += 1
                spelling[k] = spelling[k] ?? term
            }
        }
        return count.keys
            .filter { (docs[$0]?.count ?? 0) >= 2 || (count[$0] ?? 0) >= 3 }
            .sorted { (docs[$0]!.count, count[$0]!, $1) > (docs[$1]!.count, count[$1]!, $0) }
            .prefix(limit)
            .compactMap { spelling[$0] }
    }
}

extension Recording {
    /// When it began; `createdAtMillis` is when it stopped.
    var startedAt: Date {
        if let startedAtMillis { return Date(timeIntervalSince1970: Double(startedAtMillis) / 1000) }
        return workedOutStart
    }

    private var workedOutStart: Date {
        MeetingContext.shownStart(audioPath: audioPath, createdAtMillis: createdAtMillis, duration: durationSeconds)
    }
}
