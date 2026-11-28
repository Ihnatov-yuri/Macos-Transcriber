import Foundation

/// People whose voices the app knows, so a recording names them instead of
/// "Speaker 2". A person is learned from a speaker in one recording (Rename
/// speaker → Remember this voice) and found in later ones: after every run,
/// and on demand from Detail.
///
/// The voices are the same WeSpeaker prints as the user's own (Voiceprint),
/// kept beside it in ~/Library/Application Support/Transcriberr/voice/, out
/// of Time Machine and never copied into ~/Documents: they are biometric
/// data of people who never agreed to be enrolled, and each can be deleted.
nonisolated struct Person: Codable, Identifiable, Equatable {
    var id: UUID
    var name: String
    var created: Date
    var updated: Date
    var print: Voiceprint
    /// Recordings the voice was learned from. Each one adds embeddings, so
    /// a person heard on a call and in a room matches in both.
    var sources: Int
    /// Recordings the voice was learned from (nil in older files),
    /// so the person page can offer the named ones not learned yet.
    var learnedFrom: [UUID]? = nil
    /// Automatic matches, newest last: the track record behind the voice
    /// confidence on the person page.
    var matches: [Hearing]? = nil
    /// Speakers that sounded like this person without clearing the bar,
    /// offered on the person page as "Was this them?".
    var candidates: [Hearing]? = nil
    /// Candidates the user said were someone else, never offered again.
    var dismissed: [String]? = nil
    /// Candidates the user said were this person: named, and not offered
    /// again even when their voice could not be learned.
    var settled: [String]? = nil
    /// Named recordings tried with nothing learnable in them (too little
    /// clean speech), so "Learn from" does not offer them again.
    var triedFrom: [UUID]? = nil
    /// Speakers named after this person only because the calendar invite
    /// said they were there (PeopleNamer's last-invitee fill), as
    /// `Hearing.key` ids. Nil in older files.
    var invited: [String]? = nil
    /// Speakers PeopleNamer named after this person on a voice match, as
    /// `Hearing.key` ids. Kept apart from `matches`, which is a capped track
    /// record that also logs speakers already carrying the name. Nil in
    /// older files: there `matches` is the only evidence.
    var autoNamed: [String]? = nil

    /// For a person from an older file: the last training then. Named
    /// recordings up to it are taken as learned (their source was not kept).
    var legacyCutoff: Date? = nil

    /// Made by the voice model in use (Settings → People → Voice model):
    /// only then can it be matched. A person whose voice is being rebuilt
    /// for a newly picked model belongs to it already, with no voice yet.
    var isComparable: Bool { print.model == VoiceModel.current.rawValue }
    /// Has a voice to compare against (false while it is being rebuilt).
    var hasVoice: Bool { !print.embeddings.isEmpty }
    /// Their voice in the models not in use, kept when the setting changes
    /// so switching back is instant.
    var parked: [String: Parked]? = nil

    struct Parked: Codable, Equatable {
        var print: Voiceprint
        var samples: [Sample]?
        var sources: Int
    }
    /// Where each run of `print.embeddings` came from, in order, so
    /// one bad sample can be forgotten without deleting the person. Nil in
    /// older files: their embeddings are one "earlier" sample.
    var samples: [Sample]? = nil

    /// One learning: a speaker of a recording, or a reading at this Mac.
    struct Sample: Codable, Equatable, Identifiable {
        var id: UUID
        /// Nil for a reading, or for everything learned in an older file.
        var recordingId: UUID?
        var date: Date
        var seconds: Double
        /// How many of the print's embeddings are this sample's.
        var count: Int
        /// Learned before samples were kept apart: source unknown.
        var earlier: Bool? = nil
        /// The recording's speaker keys it was learned from, sorted and
        /// joined; nil for readings and older samples.
        var speakers: String? = nil

        static func speakers(_ keys: some Sequence<String>) -> String { keys.sorted().joined(separator: ",") }
    }

    /// The samples, with an older file's embeddings as one earlier sample.
    var allSamples: [Sample] {
        if let samples { return samples }
        guard !print.embeddings.isEmpty else { return [] }
        return [Sample(id: Self.earlierSampleId(id), recordingId: nil, date: created,
                       seconds: print.seconds, count: print.embeddings.count, earlier: true)]
    }

    /// Stable, so the page can forget the earlier sample by id.
    static func earlierSampleId(_ person: UUID) -> UUID {
        var bytes = person.uuid
        bytes.15 ^= 0xA5
        return UUID(uuid: bytes)
    }

    /// Adds a learning's embeddings as a new sample, then trims to the cap.
    /// The same speakers of a recording learned again replace their earlier
    /// sample, or the same speech would count twice (Add person pressed
    /// twice kept one meeting as 78 s + 100 s). Another
    /// speaker of that recording (one person split in two) is kept beside
    /// it. True when a sample was replaced.
    @discardableResult
    mutating func add(_ learned: Voiceprint, from recording: UUID?, speakers: String? = nil,
                      now: Date, earlier: Bool? = nil) -> Bool {
        if samples == nil, learnedFrom == nil, legacyCutoff == nil { legacyCutoff = updated }
        var list = allSamples
        var replaced = false
        if let recording, let speakers {
            var embeddings = print.embeddings, seconds = print.seconds, start = 0
            var keep: [Sample] = [], kept: [[Float]] = []
            for s in list {
                let end = min(embeddings.count, start + s.count)
                if s.recordingId == recording, s.speakers == speakers {
                    seconds -= s.seconds
                    replaced = true
                } else {
                    keep.append(s)
                    kept += embeddings[start..<end]
                }
                start = end
            }
            if replaced {
                embeddings = kept
                list = keep
                print = Voiceprint(model: print.model, created: print.created, seconds: max(0, seconds), embeddings: embeddings)
            }
        }
        list.append(Sample(id: UUID(), recordingId: recording, date: now,
                           seconds: learned.seconds, count: learned.embeddings.count, earlier: earlier,
                           speakers: speakers))
        print = Voiceprint(model: print.model, created: print.created, seconds: print.seconds + learned.seconds,
                           embeddings: print.embeddings + learned.embeddings)
        samples = list
        trim()
        return replaced
    }

    /// Keeps at most `maxEmbeddings`, taken from every sample in proportion
    /// (and at least `minPerSample` from each), spread evenly through each.
    /// Keeping only the newest lets one long recording push out the voice
    /// heard elsewhere (a 146 s enrollment cut to 7 s by a 147 s learning),
    /// when the mix of microphones is the point.
    mutating func trim() {
        let list = allSamples
        let total = list.map(\.count).reduce(0, +)
        guard total > Self.maxEmbeddings, total == print.embeddings.count else { return }
        var quota = list.map { max(min($0.count, Self.minPerSample), $0.count * Self.maxEmbeddings / total) }
        while quota.reduce(0, +) > Self.maxEmbeddings, let i = quota.indices.max(by: { quota[$0] < quota[$1] }) {
            quota[i] -= 1
        }
        var kept: [[Float]] = [], trimmed: [Sample] = []
        var start = 0
        for (s, q) in zip(list, quota) {
            let own = Array(print.embeddings[start..<(start + s.count)])
            let pick = q >= own.count ? own : (0..<q).map { own[$0 * own.count / q] }
            var t = s
            t.seconds = s.seconds * Double(pick.count) / Double(max(1, s.count))
            t.count = pick.count
            if t.count > 0 { trimmed.append(t); kept += pick }
            start += s.count
        }
        print = Voiceprint(model: print.model, created: print.created,
                           seconds: trimmed.map(\.seconds).reduce(0, +), embeddings: kept)
        samples = trimmed
    }

    /// Removes one sample's embeddings. False when it is the last one: a
    /// person without a voice is deleted, not emptied.
    mutating func forget(sample id: UUID) -> Bool {
        var list = allSamples
        guard list.count > 1, let i = list.firstIndex(where: { $0.id == id }) else { return false }
        let start = list[..<i].map(\.count).reduce(0, +)
        let gone = list.remove(at: i)
        var embeddings = print.embeddings
        embeddings.removeSubrange(start..<min(embeddings.count, start + gone.count))
        print = Voiceprint(model: print.model, created: print.created,
                           seconds: max(0, print.seconds - gone.seconds), embeddings: embeddings)
        samples = list
        sources = max(1, sources - 1)
        if let rec = gone.recordingId, !list.contains(where: { $0.recordingId == rec }) {
            learnedFrom = learnedFrom?.filter { $0 != rec }
            // Forgotten on purpose: "Learn from" must not offer it straight back.
            triedFrom = Array(Set((triedFrom ?? []) + [rec]))
        }
        return true
    }

    /// How much each sample sounds like the rest of the voice: the mean
    /// similarity of its embeddings to the centroid of all the others.
    /// Empty with one sample, which has nothing to be compared with.
    var sampleAgreement: [UUID: Float] {
        let list = allSamples
        guard list.count > 1 else { return [:] }
        var out: [UUID: Float] = [:]
        var start = 0
        for s in list {
            let end = min(print.embeddings.count, start + s.count)
            let own = Array(print.embeddings[start..<end])
            let rest = Array(print.embeddings[..<start] + print.embeddings[end...])
            if !own.isEmpty, !rest.isEmpty {
                let c = VoiceActivity.normalizedMean(rest)
                out[s.id] = own.map { VoiceActivity.cosine($0, c) }.reduce(0, +) / Float(own.count)
            }
            start = end
        }
        return out
    }

    /// The sample least like the rest, when it stands out: under 0.5, or
    /// 0.15 under the others' median.
    var oddSample: UUID? {
        let a = sampleAgreement
        guard let worst = a.min(by: { $0.value < $1.value }) else { return nil }
        let others = a.filter { $0.key != worst.key }.map(\.value)
        let median = ClusterVoice.median(others)
        return worst.value < 0.5 || (!others.isEmpty && worst.value < median - 0.15) ? worst.key : nil
    }

    /// One speaker of one recording scored against this person.
    struct Hearing: Codable, Equatable, Identifiable {
        var recordingId: UUID
        var speaker: String
        var score: Float
        var date: Date
        var id: String { Self.key(recordingId, speaker) }
        static func key(_ recordingId: UUID, _ speaker: String) -> String { "\(recordingId.uuidString)|\(speaker)" }
    }

    /// At most this many embeddings per person (see `trim`): enough to
    /// span a few microphones without the file growing with every save.
    static let maxEmbeddings = 120
    /// Each sample keeps at least this many when trimmed.
    static let minPerSample = 8
    static let maxMatches = 50
    static let maxCandidates = 20
    /// How many invite fills and automatic namings are remembered.
    static let maxNamed = 500

    /// Who said a speaker of `recording` is this person: see `Provenance`.
    func provenance(of key: String, in recording: UUID) -> Provenance {
        if key.hasPrefix(RecordingRepository.taggedKeyPrefix) { return .typed }
        let id = Hearing.key(recording, key)
        if (settled ?? []).contains(id) { return .confirmed }
        let match = (matches ?? []).last { $0.id == id }
        if match == nil, (invited ?? []).contains(id) { return .invite }
        if match != nil || (autoNamed ?? []).contains(id) { return .auto(score: match?.score) }
        return .typed
    }

    /// The strongest provenance among a meeting's speakers carrying their
    /// name. A meeting with no key (none should exist) reads as typed.
    func provenance(in recording: UUID, keys: Set<String>) -> Provenance {
        keys.map { provenance(of: $0, in: recording) }.max { $0.rank < $1.rank } ?? .typed
    }
}

/// How a speaker of a recording came to carry a saved person's name.
nonisolated enum Provenance: Equatable, Sendable {
    /// The user answered Yes to "Was this them?".
    case confirmed
    /// Named by hand: a speaker renamed or a line tagged in the transcript,
    /// or learned from with Remember this voice. Also what an automatic
    /// naming in an older file reads as once its match has aged out.
    case typed
    /// Named by a voice match; the score when the match is still logged.
    case auto(score: Float?)
    /// Named only because the calendar invite left one person unaccounted for.
    case invite

    /// Counted by People → Confirmed only.
    var isConfirmed: Bool {
        switch self {
        case .confirmed, .typed: return true
        case .auto, .invite: return false
        }
    }

    var rank: Int {
        switch self {
        case .confirmed: return 3
        case .typed: return 2
        case .auto: return 1
        case .invite: return 0
        }
    }

    /// The small tag on a meeting row; nil for a name the user gave.
    var tag: String? {
        switch self {
        case .confirmed, .typed: return nil
        case .auto(let score):
            return score.map { s in
                let value = String(format: "%.2f", s)
                return String(localized: "auto \(value)", comment: "Speaker tag: named by a voice match; the value is the match score")
            } ?? String(localized: "auto", comment: "Speaker tag: named by a voice match")
        case .invite: return String(localized: "from invite", comment: "Speaker tag: named from the calendar invite")
        }
    }

    var help: String {
        switch self {
        case .confirmed: return String(localized: "You confirmed this speaker.")
        case .typed: return String(localized: "Named by hand.")
        case .auto: return String(localized: "Named by a voice match, not confirmed by you.")
        case .invite: return String(localized: "Named only because the calendar invite left them as the one person unaccounted for.")
        }
    }
}

nonisolated struct PeopleStore {
    let url: URL
    /// The user's own voice, compared against like any saved person's so a
    /// sample of the user is never filed under someone else.
    var myVoice: @Sendable () -> [Float]? = { PeopleEmbedder.myVoice()?.centroid }

    /// What their meetings said, kept beside the voices and deleted with them.
    var briefs: PersonBriefStore {
        PersonBriefStore(url: url.deletingLastPathComponent().appendingPathComponent("people-briefs.json"))
    }

    static var shared: PeopleStore {
        let path = ProcessInfo.processInfo.environment["TRANSCRIBERR_PEOPLE"]
        return PeopleStore(url: path.map { URL(fileURLWithPath: $0) }
            ?? VoiceprintStore.directory.appendingPathComponent("people.json"))
    }

    static let didChange = Notification.Name("PeopleStore.didChange")

    enum PeopleError: LocalizedError {
        case emptyName, missing, unreadable, lastSample, otherModel
        case nameTaken(String)
        case notSamePerson(name: String, score: Float, closer: String?)
        var errorDescription: String? {
            switch self {
            case .emptyName: return String(localized: "Enter a name for this person.")
            case .missing: return String(localized: "That person is no longer saved.")
            case .lastSample: return String(localized: "This is the only sample of their voice. Delete the person instead.")
            case .nameTaken(let n): return String(localized: "\(n) is already saved. Use Merge into to make them one person.", comment: "Merge into is a button name")
            case .notSamePerson(let name, let score, let closer):
                let value = String(format: "%.2f", score)
                if let closer {
                    return String(localized: "This voice sounds more like \(closer) than like \(name) (\(value)), so it was not added to \(name).")
                }
                let needed = String(format: "%.2f", VoiceGate.sameMin)
                return String(localized: "This voice does not sound like \(name)'s saved voice (\(value), at least \(needed) needed), so it was not added.")
            case .unreadable: return String(localized: "The saved people file cannot be read. It was left as it is.")
            case .otherModel: return String(localized: "The voice model was changed while this voice was read. Nothing was saved; try again.")
            }
        }
    }

    private struct File: Codable {
        var version = 1
        var people: [Person] = []
    }

    /// Everyone saved, by name. A damaged file reads as nobody; the writes
    /// below refuse to replace it.
    func load() -> [Person] {
        (try? read())?.filter(\.isComparable).sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending } ?? []
    }

    private func read() throws -> [Person] {
        guard FileManager.default.fileExists(atPath: url.path) else { return [] }
        // The file is megabytes of embeddings and was decoded on the main
        // actor every time a recording was opened, and several times over
        // at the end of each transcription. Decoded once per version of the
        // file now: the stamp also catches a write by the command-line tool.
        let stamp = Self.stamp(of: url)
        if let stamp, let cached = Self.cache.get(url.path, stamp) { return cached }
        Self.cache.countDecode()
        guard let file = try? JSONDecoder().decode(File.self, from: Data(contentsOf: url)),
              file.version == 1 else { throw PeopleError.unreadable }
        // Everyone, those of another embedding model included: every write
        // goes through here, and they must survive it (their samples can be
        // re-embedded). `load()` leaves them out.
        if let stamp, stamp == Self.stamp(of: url) { Self.cache.set(url.path, stamp, file.people) }
        return file.people
    }

    struct Stamp: Equatable { let modified: Date; let size: Int; let inode: Int }

    static func stamp(of url: URL) -> Stamp? {
        guard let a = try? FileManager.default.attributesOfItem(atPath: url.path),
              let modified = a[.modificationDate] as? Date, let size = a[.size] as? Int,
              let inode = a[.systemFileNumber] as? Int else { return nil }
        return Stamp(modified: modified, size: size, inode: inode)
    }

    private final class Cache: @unchecked Sendable {
        private let lock = NSLock()
        private var entries: [String: (Stamp, [Person])] = [:]
        func get(_ path: String, _ stamp: Stamp) -> [Person]? {
            lock.lock(); defer { lock.unlock() }
            guard let e = entries[path], e.0 == stamp else { return nil }
            return e.1
        }
        func set(_ path: String, _ stamp: Stamp, _ people: [Person]) {
            lock.lock(); entries[path] = (stamp, people); lock.unlock()
        }
        func remove(_ path: String) { lock.lock(); entries[path] = nil; lock.unlock() }
        private(set) var decodes = 0
        func countDecode() { lock.lock(); decodes += 1; lock.unlock() }
        var decodeCount: Int { lock.lock(); defer { lock.unlock() }; return decodes }
    }
    private static let cache = Cache()
    /// How many times a people file has been decoded in this process.
    static var decodeCount: Int { cache.decodeCount }

    private func write(_ people: [Person]) throws {
        let dir = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        var excluded = dir
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        AppLog.attempt("people", "keeping voices out of Time Machine") { try excluded.setResourceValues(values) }
        let data = try JSONEncoder().encode(File(people: people))
        try data.write(to: url, options: .atomic)
        AppLog.attempt("people", "making \(url.lastPathComponent) owner-only") { try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path) }
        // What was just written is what the next read would decode.
        // Only when the file on disk is the one written here: another
        // writer (the command-line tool) may have replaced it since.
        if let stamp = Self.stamp(of: url), stamp.size == data.count {
            Self.cache.set(url.path, stamp, people)
        } else {
            Self.cache.remove(url.path)
        }
        NotificationCenter.default.post(name: Self.didChange, object: nil)
    }

    /// Saves a voice under `name`. A person of that name (any case) gets
    /// the new embeddings added; otherwise a new person is made.
    /// `recording` is where the voice came from, nil for a reading at this
    /// Mac; that recording's suggestions for the person are settled by it.
    @discardableResult
    func remember(_ print: Voiceprint, as name: String, from recording: UUID? = nil,
                  speakers: String? = nil, now: Date = Date()) throws -> Person {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw PeopleError.emptyName }
        var people = try read()
        var p: Person
        let i = people.firstIndex(where: {
            $0.isComparable && $0.name.caseInsensitiveCompare(trimmed) == .orderedSame
        })
        if let i {
            p = people[i]
            try gate(print, onto: p, among: people)
            if !p.add(print, from: recording, speakers: speakers, now: now) { p.sources += 1 }
            p.updated = now
        } else {
            p = Person(id: UUID(), name: trimmed, created: now, updated: now, print: print, sources: 1)
            p.samples = [Person.Sample(id: UUID(), recordingId: recording, date: now,
                                       seconds: print.seconds, count: print.embeddings.count,
                                       speakers: speakers)]
            p.trim()
        }
        if let recording {
            p.learnedFrom = (p.learnedFrom ?? []).filter { $0 != recording } + [recording]
            p.candidates = p.candidates?.filter { $0.recordingId != recording }
        }
        if let i { people[i] = p } else { people.append(p) }
        try write(people)
        return p
    }

    // MARK: Voice model switch

    /// Moves everyone to `model`: each person's voice in the model left is
    /// parked on them, and the one kept for `model` comes back. Returns the
    /// people with no voice in `model` yet, to be rebuilt from their
    /// recordings (`rebuild`). Ids, names, history and briefs stay.
    @discardableResult
    func switchVoices(to model: VoiceModel) throws -> [Person] {
        var people = try read()
        // Already on `model` with no voice: a rebuild that was stopped.
        var pending = people.filter { $0.print.model == model.rawValue && !$0.hasVoice }
        for i in people.indices where people[i].print.model != model.rawValue {
            var p = people[i]
            var parked = p.parked ?? [:]
            if p.hasVoice || p.samples != nil {
                parked[p.print.model] = Person.Parked(print: p.print, samples: p.samples, sources: p.sources)
            }
            if let back = parked.removeValue(forKey: model.rawValue) {
                p.print = back.print
                p.samples = back.samples
                p.sources = back.sources
            } else {
                p.print = Voiceprint(model: model.rawValue, seconds: 0, embeddings: [])
                p.samples = []
                p.sources = 0
            }
            p.parked = parked
            people[i] = p
            // No voice in `model` yet, or only the empty one a stopped
            // rebuild parked. Taken after parking: the voice just parked
            // holds the recordings and speakers to rebuild from.
            if !p.hasVoice { pending.append(p) }
        }
        try write(people)
        return pending
    }

    /// Where a person's voice was learned, in any model: the recordings and
    /// speakers to rebuild it from. Readings (no recording) cannot be.
    static func rebuildSources(_ p: Person) -> [(recording: UUID, speakers: String?)] {
        var seen = Set<String>()
        var out: [(UUID, String?)] = []
        let all = (p.samples ?? []) + (p.parked ?? [:]).values.flatMap { $0.samples ?? [] }
        for s in all {
            guard let rec = s.recordingId, seen.insert("\(rec)|\(s.speakers ?? "")").inserted else { continue }
            out.append((rec, s.speakers))
        }
        // Older people: the recordings they were learned from, speakers found by name.
        for rec in p.learnedFrom ?? [] where !out.contains(where: { $0.0 == rec }) { out.append((rec, nil)) }
        return out
    }

    /// Sets a person's voice in the current model from rebuilt samples,
    /// one per recording, unchecked against each other: each was accepted
    /// by the gate when it was first learned.
    @discardableResult
    func setRebuilt(_ id: UUID, parts: [(recording: UUID, speakers: String?, print: Voiceprint)],
                    now: Date = Date()) throws -> Person {
        var people = try read()
        guard let i = people.firstIndex(where: { $0.id == id }) else { throw PeopleError.missing }
        var p = people[i]
        guard let model = parts.first?.print.model, parts.allSatisfy({ $0.print.model == model }),
              model == p.print.model else { throw PeopleError.otherModel }
        p.print = Voiceprint(model: model, seconds: 0, embeddings: [])
        p.samples = []
        p.sources = 0
        for part in parts {
            p.add(part.print, from: part.recording, speakers: part.speakers, now: now)
            p.sources += 1
        }
        p.updated = now
        people[i] = p
        try write(people)
        return p
    }

    /// Throws unless `print` is clearly the same voice as `person`: see
    /// VoiceGate. Every path that adds to a saved voice comes through here.
    func gate(_ print: Voiceprint, onto person: Person, among people: [Person]) throws {
        guard print.model == person.print.model else { throw PeopleError.otherModel }
        let others = people.filter { $0.id != person.id && $0.isComparable && $0.hasVoice }.map { ($0.name, $0.print.centroid) }
            + (myVoice().map { [("you", $0)] } ?? [])
        // A voice still being rebuilt for a new model has nothing to agree
        // with yet; the sample must still not be anyone else's.
        guard person.hasVoice else {
            if let closer = others.first(where: { VoiceGate.score(print, $0.1) >= VoiceGate.sameMin }) {
                throw PeopleError.notSamePerson(name: person.name, score: 0, closer: closer.0)
            }
            return
        }
        let v = VoiceGate.check(print, against: person.print, others: others)
        guard v.accepted else {
            throw PeopleError.notSamePerson(name: person.name, score: v.score, closer: v.closer?.name)
        }
    }

    /// Whether `print` would be accepted onto saved person `id`.
    func check(_ print: Voiceprint, for id: UUID) throws {
        let people = try read()
        guard let p = people.first(where: { $0.id == id }) else { throw PeopleError.missing }
        try gate(print, onto: p, among: people)
    }

    /// Adds to one saved person by id, never by name: a page that captured
    /// the person before a long learn must not recreate them after a delete
    /// or file the voice under a name that has since changed.
    @discardableResult
    func add(_ print: Voiceprint, to id: UUID, from recording: UUID?, speakers: String? = nil,
             now: Date = Date()) throws -> Person {
        var people = try read()
        guard let i = people.firstIndex(where: { $0.id == id }) else { throw PeopleError.missing }
        var p = people[i]
        try gate(print, onto: p, among: people)
        if !p.add(print, from: recording, speakers: speakers, now: now) { p.sources += 1 }
        p.updated = now
        if let recording {
            p.learnedFrom = (p.learnedFrom ?? []).filter { $0 != recording } + [recording]
            p.candidates = p.candidates?.filter { $0.recordingId != recording }
        }
        people[i] = p
        try write(people)
        return p
    }

    /// A named recording had nothing learnable for this person.
    func tried(_ recording: UUID, for id: UUID) throws {
        var people = try read()
        guard let i = people.firstIndex(where: { $0.id == id }) else { throw PeopleError.missing }
        people[i].triedFrom = Array(Set((people[i].triedFrom ?? []) + [recording]))
        try write(people)
    }

    /// Logs what one matching pass over a recording found: the matches as
    /// each person's track record, the near misses as their candidates.
    /// Everything earlier for that recording is replaced, so a re-run or a
    /// second Find people does not count twice.
    func log(_ found: [String: PeopleMatch.Assessment], in recording: UUID, now: Date = Date()) throws {
        var people = try read()
        guard !people.isEmpty else { return }
        for i in people.indices {
            people[i].matches = people[i].matches?.filter { $0.recordingId != recording }
            people[i].candidates = people[i].candidates?.filter { $0.recordingId != recording }
        }
        for (key, a) in found.sorted(by: { $0.key < $1.key }) {
            guard let i = people.firstIndex(where: { $0.id == a.person.id }) else { continue }
            let hearing = Person.Hearing(recordingId: recording, speaker: key, score: a.score, date: now)
            if a.accepted {
                people[i].matches = Array(((people[i].matches ?? []) + [hearing]).suffix(Person.maxMatches))
            } else if a.isNearMiss, !(people[i].dismissed ?? []).contains(hearing.id),
                      !(people[i].settled ?? []).contains(hearing.id),
                      !(people[i].learnedFrom ?? []).contains(recording) {
                people[i].candidates = Array(((people[i].candidates ?? []) + [hearing]).suffix(Person.maxCandidates))
            }
        }
        try write(people)
    }

    /// The user answered a candidate. Someone else is remembered, so the
    /// same speaker is not offered again after a re-run.
    func resolve(_ hearing: Person.Hearing, for id: UUID, wasThem: Bool) throws {
        var people = try read()
        guard let i = people.firstIndex(where: { $0.id == id }) else { throw PeopleError.missing }
        people[i].candidates = people[i].candidates?.filter { $0.id != hearing.id }
        if wasThem {
            people[i].settled = Array(((people[i].settled ?? []) + [hearing.id]).suffix(200))
        } else {
            people[i].dismissed = Array(((people[i].dismissed ?? []) + [hearing.id]).suffix(200))
        }
        try write(people)
    }

    /// Remembers who gave speakers their names (PeopleNamer): a voice match,
    /// or the invite alone. One write for a whole recording.
    func noteNamed(_ items: [(hearing: String, person: UUID, invited: Bool)]) throws {
        guard !items.isEmpty else { return }
        var people = try read()
        for item in items {
            guard let i = people.firstIndex(where: { $0.id == item.person }) else { continue }
            var auto = (people[i].autoNamed ?? []).filter { $0 != item.hearing }
            var invite = (people[i].invited ?? []).filter { $0 != item.hearing }
            if item.invited { invite.append(item.hearing) } else { auto.append(item.hearing) }
            people[i].autoNamed = Array(auto.suffix(Person.maxNamed))
            people[i].invited = Array(invite.suffix(Person.maxNamed))
        }
        try write(people)
    }

    /// A rebuilt voice replaces the person's samples (Improve on their page):
    /// one per item, in order, then trimmed to the cap. The caller has
    /// already checked that it scores better. `snapshot` is the person the
    /// rebuild started from: samples added since (Find people's keep
    /// learning, Save voice) are kept after the items, not dropped. A voice
    /// model changed meanwhile writes nothing.
    func replaceVoice(of id: UUID, with items: [(recordingId: UUID?, earlier: Bool?, date: Date, print: Voiceprint)],
                      basedOn snapshot: Person? = nil, now: Date = Date()) throws {
        let full: [(recordingId: UUID?, earlier: Bool?, date: Date, print: Voiceprint, speakers: String?)] = items.map {
            (recordingId: $0.recordingId, earlier: $0.earlier, date: $0.date, print: $0.print, speakers: nil)
        }
        try replaceVoice(of: id, samples: full, basedOn: snapshot, now: now)
    }

    /// The same, keeping each item's speaker keys on its sample, so a later
    /// voice model switch rebuilds it from the same speakers.
    func replaceVoice(of id: UUID, samples items: [(recordingId: UUID?, earlier: Bool?, date: Date, print: Voiceprint, speakers: String?)],
                      basedOn snapshot: Person? = nil, now: Date = Date()) throws {
        var people = try read()
        guard let i = people.firstIndex(where: { $0.id == id }), !items.isEmpty else { throw PeopleError.missing }
        var p = people[i]
        // Samples learned while the rebuild ran, with their embeddings.
        var added: [(sample: Person.Sample, embeddings: [[Float]])] = []
        if let snapshot {
            guard p.print.model == snapshot.print.model,
                  items.allSatisfy({ $0.print.model == p.print.model }) else { throw PeopleError.otherModel }
            let known = Set(snapshot.allSamples.map(\.id))
            var start = 0
            for s in p.allSamples {
                let end = min(p.print.embeddings.count, start + s.count)
                if !known.contains(s.id) { added.append((s, Array(p.print.embeddings[start..<end]))) }
                start = end
            }
        }
        // A recording learned again meanwhile: the newer sample stands for
        // it, or the same speech would count twice.
        let newer = Set(added.compactMap(\.sample.recordingId))
        let rebuilt = items.filter { item in item.recordingId.map { !newer.contains($0) } ?? true }
        p.print = Voiceprint(model: p.print.model, created: p.print.created,
                             seconds: rebuilt.map(\.print.seconds).reduce(0, +) + added.map(\.sample.seconds).reduce(0, +),
                             embeddings: rebuilt.flatMap(\.print.embeddings) + added.flatMap(\.embeddings))
        p.samples = rebuilt.map {
            Person.Sample(id: UUID(), recordingId: $0.recordingId, date: $0.date,
                          seconds: $0.print.seconds, count: $0.print.embeddings.count, earlier: $0.earlier,
                          speakers: $0.speakers)
        } + added.map { a -> Person.Sample in
            // Count matches the embeddings actually taken, as trim expects.
            var s = a.sample
            s.count = a.embeddings.count
            return s
        }
        p.trim()
        p.sources = rebuilt.count + added.count
        let recs = items.compactMap(\.recordingId)
        p.learnedFrom = Array(Set((p.learnedFrom ?? []) + recs))
        p.candidates = p.candidates?.filter { !recs.contains($0.recordingId) }
        p.updated = now
        people[i] = p
        try write(people)
    }

    /// Forgets one sample of a person's voice.
    func forget(sample: UUID, of id: UUID) throws {
        var people = try read()
        guard let i = people.firstIndex(where: { $0.id == id }) else { throw PeopleError.missing }
        guard people[i].forget(sample: sample) else { throw PeopleError.lastSample }
        people[i].updated = Date()
        try write(people)
    }

    /// Renames a person and returns the old name, for the caller to carry
    /// into the recordings that use it. A name another person has is a
    /// merge, never a rename.
    @discardableResult
    func rename(_ id: UUID, to name: String) throws -> String {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw PeopleError.emptyName }
        var people = try read()
        guard let i = people.firstIndex(where: { $0.id == id }) else { throw PeopleError.missing }
        if people.contains(where: { $0.id != id && $0.isComparable && $0.name.caseInsensitiveCompare(trimmed) == .orderedSame }) {
            throw PeopleError.nameTaken(trimmed)
        }
        // `updated` stays: it is when the voice last changed (legacyCutoff).
        let old = people[i].name
        people[i].name = trimmed
        try write(people)
        return old
    }

    /// Joins `source` into `target`: one voice, one history. Returns the
    /// source's name, for the caller to rename in recordings. What was read
    /// from the source's meetings, and what was marked done there, moves to
    /// the target; the target's page reads those meetings again under its
    /// name, carrying the done marks over.
    /// `force` skips the voice check: the user was told the two voices
    /// differ and said they are one person anyway.
    @discardableResult
    func merge(_ source: UUID, into target: UUID, force: Bool = false, now: Date = Date()) throws -> String {
        var people = try read()
        guard source != target,
              let si = people.firstIndex(where: { $0.id == source }),
              let ti = people.firstIndex(where: { $0.id == target }) else { throw PeopleError.missing }
        let s = people[si]
        var t = people[ti]
        // Merge is for one person saved twice: never for two voices, unless
        // the user insists.
        if force {
            guard s.print.model == t.print.model else { throw PeopleError.otherModel }
        } else {
            try gate(s.print, onto: t, among: people.filter { $0.id != s.id })
        }
        // Sample by sample, so each stays forgettable after the merge.
        var start = 0
        for sample in s.allSamples {
            let end = min(s.print.embeddings.count, start + sample.count)
            let part = Voiceprint(model: s.print.model, created: sample.date, seconds: sample.seconds,
                                  embeddings: Array(s.print.embeddings[start..<end]))
            // No speakers given: both may have been learned from one
            // meeting, and each keeps its own sample.
            t.add(part, from: sample.recordingId, now: sample.date, earlier: sample.earlier)
            start = end
        }
        t.sources += s.sources
        t.learnedFrom = Array(Set((t.learnedFrom ?? []) + (s.learnedFrom ?? [])))
        let matched = Set((t.matches ?? []).map(\.id))
        t.matches = Array(((t.matches ?? []) + (s.matches ?? []).filter { !matched.contains($0.id) })
            .sorted { $0.date < $1.date }.suffix(Person.maxMatches))
        let learned = Set(t.learnedFrom ?? [])
        let asked = Set((t.candidates ?? []).map(\.id))
        t.candidates = Array(((t.candidates ?? []) + (s.candidates ?? []).filter {
            !asked.contains($0.id) && !learned.contains($0.recordingId)
        }).suffix(Person.maxCandidates))
        t.dismissed = Array(Set((t.dismissed ?? []) + (s.dismissed ?? [])))
        t.settled = Array(Set((t.settled ?? []) + (s.settled ?? [])))
        t.triedFrom = Array(Set((t.triedFrom ?? []) + (s.triedFrom ?? [])))
        if s.invited != nil || t.invited != nil {
            t.invited = Array(Set((t.invited ?? []) + (s.invited ?? [])))
        }
        if s.autoNamed != nil || t.autoNamed != nil {
            t.autoNamed = Array(Set((t.autoNamed ?? []) + (s.autoNamed ?? [])))
        }
        t.updated = now
        people[ti] = t
        people.remove(at: si)
        try write(people)
        briefs.move(from: source, to: target)
        return s.name
    }

    func delete(_ id: UUID) throws {
        var people = try read()
        people.removeAll { $0.id == id }
        try write(people)
        briefs.delete(person: id)
    }

    func deleteAll() throws {
        try? FileManager.default.removeItem(at: url)
        briefs.deleteAll()
        UnknownVoiceStore(url: url.deletingLastPathComponent().appendingPathComponent("unknown-voices.json")).deleteAll()
        NotificationCenter.default.post(name: Self.didChange, object: nil)
    }
}

/// Which saved person each speaker of a recording is. Pure: embeddings in,
/// names out, so the rule is tested without audio.
nonisolated enum PeopleMatch {
    /// Speakers are matched on 3 s clips, the length their voices are
    /// learned from (`VoiceActivity.enrollWindow`). On 1.5 s clips the same
    /// model told two people apart half as well (clip EER 12.5% against
    /// 6.4%, benchmark); the user's own target-speaker gate keeps
    /// 1.5 s, where following a turn matters more.
    static let clipSeconds = 3.0
    /// A speaker is a person when the median similarity of its clips to the
    /// person's voice is at least `onThreshold` and `margin` above the next
    /// person. Two people both close are left unnamed, never guessed.
    /// Calibrated on 3 s clips (381 clips of 23 people from
    /// the user's meetings, empty embedder slots filled): the right person
    /// scored at least 0.52, anyone else at most 0.47, Lana against Iryna
    /// 0.41. On 1.5 s clips these were 0.40 / 0.30 / 0.10.
    static var onThreshold: Float { VoiceModel.current.scale.on }
    /// Under the bar but over this: asked about on their page.
    static var offThreshold: Float { VoiceModel.current.scale.off }
    static var margin: Float { VoiceModel.current.scale.margin }
    /// A match this much over the bar, from at least `learnMinClips` clips,
    /// also adds the meeting to the person's voice (through VoiceGate): the
    /// people met again and again keep getting easier to find.
    static let learnBonus: Float = 0.05
    /// A saved person on the meeting's calendar invite is named this much
    /// under the bar: the invite says they were probably there. The margin
    /// over the next person still applies, and learning still needs the
    /// full bar plus `learnBonus`, so a voice is never trained on the head start.
    static let inviteBonus: Float = 0.05
    /// Naming the last speaker after the last invitee: invites of up to this
    /// many other people (a bigger invite usually has no-shows), and only a
    /// speaker who talked at least this long.
    static let inviteFillMax = 3
    static let inviteFillSeconds: Double = 20
    static let learnMinClips = 5
    /// Settings → People → Keep learning from meetings.
    static let keepLearningKey = "people.keepLearning"
    static var keepLearning: Bool { UserDefaults.standard.object(forKey: keepLearningKey) as? Bool ?? true }

    /// The matches whose clips are worth adding to the person's voice.
    static func learnable(_ found: [String: Assessment], clips: [String: [[Float]]]) -> [String: Assessment] {
        found.filter { key, a in
            a.accepted && a.score >= onThreshold + learnBonus && (clips[key]?.count ?? 0) >= learnMinClips
        }
    }

    static func assign(_ clusters: [String: [[Float]]], people: [Person], invited: Set<UUID> = []) -> [String: Person] {
        assess(clusters, people: people, invited: invited).compactMapValues { $0.accepted ? $0.person : nil }
    }

    /// Saved people whose name is on the invite.
    static func invited(_ attendees: [String], people: [Person]) -> Set<UUID> {
        Set(people.filter { p in attendees.contains { MeetingContext.sameName($0, p.name) } }.map(\.id))
    }

    /// The closest person to one speaker, and whether the rule above names
    /// the speaker after them.
    struct Assessment: Equatable {
        var person: Person
        var score: Float
        var runnerUp: Float?
        var accepted: Bool
        /// Close enough to ask the user, not close enough to decide: over
        /// the off threshold but under the bar, or over it next to someone
        /// just as close.
        var isNearMiss: Bool { !accepted && score >= PeopleMatch.offThreshold }
    }

    /// Every scored speaker's closest person, matched or not.
    static func assess(_ clusters: [String: [[Float]]], people: [Person],
                       invited: Set<UUID> = []) -> [String: Assessment] {
        let people = people.filter(\.hasVoice)
        guard !people.isEmpty else { return [:] }
        var out: [String: Assessment] = [:]
        for (key, clips) in clusters where clips.count >= ClusterVoice.minClips {
            let ranked = people.map { p in
                (p, ClusterVoice.median(clips.map { VoiceActivity.cosine($0, p.print.centroid) }))
            }.sorted { $0.1 > $1.1 }
            guard let best = ranked.first else { continue }
            let second = ranked.count > 1 ? ranked[1].1 : nil
            let bar = invited.contains(best.0.id) ? onThreshold - inviteBonus : onThreshold
            let accepted = best.1 >= bar
                && (second.map { best.1 - $0 >= margin } ?? true)
            out[key] = Assessment(person: best.0, score: best.1, runnerUp: second, accepted: accepted)
        }
        return out
    }

    /// Which matches name a speaker, and the assessments to log. Two rules
    /// on top of `assess`, which judges each speaker alone:
    /// - A speaker already carrying a saved person's name keeps it: a match
    ///   to someone else is only asked about on that person's page (seen:
    ///   a name the user set overwritten by a later Find people).
    /// - One speaker per person per recording. Two speakers named alike are
    ///   folded into one by the repository, so a second match would merge
    ///   two people's lines. The speaker already carrying the name keeps
    ///   it (hand-tagged lines aside); otherwise the best score wins (ties:
    ///   the lower key). The others are asked about instead.
    /// Demoted matches stay in `found` as not accepted, so the log keeps
    /// them as candidates.
    static func plan(_ found: [String: Assessment],
                     names: [String: String?]) -> (found: [String: Assessment], rename: [String: UUID]) {
        func current(_ key: String) -> String? {
            guard let n = names[key] ?? nil, !n.isEmpty else { return nil }
            return n
        }
        func same(_ a: String, _ b: String) -> Bool { a.caseInsensitiveCompare(b) == .orderedSame }
        var out = found
        func demote(_ key: String) {
            guard let a = out[key] else { return }
            out[key] = Assessment(person: a.person, score: a.score, runnerUp: a.runnerUp, accepted: false)
        }
        for (key, a) in found where a.accepted {
            if let name = current(key), !same(name, a.person.name) { demote(key) }
        }
        let accepted = out.filter { $0.value.accepted }
        let byPerson = Dictionary(grouping: accepted.keys.sorted(), by: { accepted[$0]!.person.id })
        for keys in byPerson.values {
            guard let person = keys.first.flatMap({ accepted[$0]?.person }) else { continue }
            // Hand-tagged lines are not a speaker of their own: naming the
            // diarized speaker after them folds the lines in (the repository's
            // same-name fold), as it should.
            let holders = Set(names.keys.filter { k in
                !k.hasPrefix(RecordingRepository.taggedKeyPrefix) && (current(k).map { same($0, person.name) } ?? false)
            })
            if !holders.isEmpty {
                for k in keys where !holders.contains(k) { demote(k) }
            } else {
                let best = keys.max { a, b in
                    let sa = accepted[a]!.score, sb = accepted[b]!.score
                    return sa != sb ? sa < sb : a > b
                }
                for k in keys where k != best { demote(k) }
            }
        }
        var rename: [String: UUID] = [:]
        for (key, a) in out where a.accepted && current(key) != a.person.name {
            rename[key] = a.person.id
        }
        return (out, rename)
    }

    /// Speakers whose name may be set by a match: unnamed ones, and ones
    /// carrying a saved person's name (an earlier match, or a name typed
    /// before the person was saved), which `plan` lets only that same
    /// person's match touch. A name typed by hand that is no person's, and
    /// the user's own, are never touched.
    static func renamable(names: [String: String?], people: [Person], me: String) -> Set<String> {
        let known = Set(people.map { $0.name.lowercased() })
        return Set(names.compactMap { key, name in
            // Lines tagged by hand: the user already said who that is.
            if key.hasPrefix(RecordingRepository.taggedKeyPrefix) { return nil }
            guard let name, !name.isEmpty else { return key }
            if name.lowercased() == me.lowercased() { return nil }
            return known.contains(name.lowercased()) ? key : nil
        })
    }
}

/// The audio side: learn a speaker's voice from a recording, and find saved
/// people in one.
nonisolated enum PeopleVoice {
    /// Who speaks when, as one string: taken before a long await and
    /// compared after, it says whether the transcript was replaced meanwhile
    /// (a re-run reuses keys like SPEAKER_00 for whoever it finds).
    @MainActor
    static func signature(_ recording: Recording) -> String {
        recording.segments.sorted { $0.startSeconds < $1.startSeconds }
            .map { "\($0.speaker ?? "")@\($0.startSeconds)" }.joined(separator: ",")
    }

    enum LearnError: LocalizedError {
        case tooLittleSpeech(seconds: Double)
        var errorDescription: String? {
            switch self {
            case .tooLittleSpeech(let s):
                let needed = Int(PeopleVoice.minLearnSeconds)
                return String(localized: "This speaker has \(Int(s)) s of speech without anyone talking over them; at least \(needed) s are needed to learn a voice.")
            }
        }
    }

    static let minLearnSeconds = 10.0
    static let maxLearnSeconds = 60.0

    /// One region per segment that has a speaker. Segments of the user and
    /// of others alike: overlap with anyone excludes a stretch.
    static func regions(_ segments: [Segment]) -> [DiarizationRunner.SpeakerSegment] {
        segments.compactMap { s in
            guard let key = s.speaker, s.endSeconds > s.startSeconds else { return nil }
            return DiarizationRunner.SpeakerSegment(startSeconds: s.startSeconds, endSeconds: s.endSeconds, speakerId: key)
        }
    }

    /// The speaker's clean stretches (no one else in them, edges trimmed),
    /// joined, at most `maxLearnSeconds`.
    static func cleanSpeech(of key: String, regions: [DiarizationRunner.SpeakerSegment], samples: [Float]) -> [Float] {
        let rate = VoiceActivity.sampleRate
        let others = regions.filter { $0.speakerId != key }
        // The best parts first: the longest stretches with nobody else in
        // them carry the steadiest voice; short ones are mostly edges and
        // back-channel. Taken longest first up to the cap, then in order.
        var stretches: [Range<Int>] = []
        for r in regions where r.speakerId == key {
            let a = r.startSeconds + ClusterVoice.inset, b = r.endSeconds - ClusterVoice.inset
            guard b > a, !others.contains(where: { $0.startSeconds < b && $0.endSeconds > a }) else { continue }
            let lo = max(0, Int(a * rate)), hi = min(samples.count, Int(b * rate))
            if hi > lo { stretches.append(lo..<hi) }
        }
        var chosen: [Range<Int>] = [], total = 0
        for r in stretches.sorted(by: { $0.count > $1.count }) where Double(total) < maxLearnSeconds * rate {
            chosen.append(r)
            total += r.count
        }
        var out: [Float] = []
        for r in chosen.sorted(by: { $0.lowerBound < $1.lowerBound }) { out.append(contentsOf: samples[r]) }
        return out
    }

    /// A voice print of one speaker of a recording.
    ///
    /// The recording is read here, on the main actor, and only plain values
    /// go on: as a non-isolated async function this would run on a
    /// background thread and walk the main context's segments there, which
    /// crashes SwiftData when the person page reloads at the same moment
    /// (Learn from named recordings).
    @MainActor
    static func learn(speaker key: String, in recording: Recording) async throws -> Voiceprint {
        let all = regions(recording.segments.sorted { $0.startSeconds < $1.startSeconds })
        let src = source(for: key, in: recording, regions: all)
        // Every key carrying this speaker's name is them (folded or not).
        let name = recording.segments.first { $0.speaker == key }?.speakerName
        let keys = Set(recording.segments.filter {
            $0.speaker == key || (name != nil && $0.speakerName?.caseInsensitiveCompare(name!) == .orderedSame)
        }.compactMap(\.speaker))
        let merged = src.regions.map { r in
            keys.contains(r.speakerId)
                ? DiarizationRunner.SpeakerSegment(startSeconds: r.startSeconds, endSeconds: r.endSeconds, speakerId: key)
                : r
        }
        return try await learn(speaker: key, regions: merged, audioPath: src.path)
    }

    /// Which audio a speaker's voice is read from. A meeting recorded with
    /// the call on its own track: the microphone's lines are padded across
    /// the call's (your lines ran 1,033 s against Alex's 1,007 s in an 18-min
    /// meeting), so on the mix nobody else ever spoke "without anyone
    /// talking over them" and nothing could be learned. The call side is
    /// read from the call track, where the microphone is not; the user's
    /// own key from the mic track.
    @MainActor
    static func source(for key: String, in recording: Recording,
                       regions: [DiarizationRunner.SpeakerSegment]) -> (path: String, regions: [DiarizationRunner.SpeakerSegment]) {
        let me = TranscriptionRunner.micSpeakerKey
        let main = URL(fileURLWithPath: recording.audioPath)
        guard regions.contains(where: { $0.speakerId == me }) else { return (recording.audioPath, regions) }
        if key == me, let mic = AudioCompressor.sidecarURL(for: main, kind: "mic") {
            return (mic.path, regions.filter { $0.speakerId == me })
        }
        if key != me, let sys = AudioCompressor.sidecarURL(for: main, kind: "sys") {
            return (sys.path, regions.filter { $0.speakerId != me })
        }
        return (recording.audioPath, regions)
    }

    @concurrent
    static func learn(speaker key: String, regions: [DiarizationRunner.SpeakerSegment],
                      audioPath: String) async throws -> Voiceprint {
        let samples = try await AudioDecoder().decodeAll(file: URL(fileURLWithPath: audioPath))
        let speech = cleanSpeech(of: key, regions: regions, samples: samples)
        let seconds = Double(speech.count) / VoiceActivity.sampleRate
        guard seconds >= minLearnSeconds else { throw LearnError.tooLittleSpeech(seconds: seconds) }
        let print = try await PeopleEmbedder.enroll(speech)
        guard print.selfSimilarity >= VoiceprintStore.minSelfSimilarity else {
            throw VoiceprintStore.MixedReading(similarity: print.selfSimilarity)
        }
        return print
    }

    /// A voice print from a reading recorded at this Mac (Settings → People
    /// → Add person → Record them now), held to the same bar as the user's.
    static func learn(reading samples: [Float]) async throws -> Voiceprint {
        let print = try await PeopleEmbedder.enroll(samples)
        guard print.selfSimilarity >= VoiceprintStore.minSelfSimilarity else {
            throw VoiceprintStore.MixedReading(similarity: print.selfSimilarity)
        }
        return print
    }

    /// Seconds each speaker talks in a recording, for picking who to learn.
    static func speakingTime(_ segments: [Segment]) -> [String: Double] {
        var out: [String: Double] = [:]
        for s in segments { if let key = s.speaker { out[key, default: 0] += max(0, s.endSeconds - s.startSeconds) } }
        return out
    }

    /// Each speaker's clip embeddings, as ClusterVoice takes them.
    @concurrent
    static func clusterEmbeddings(samples: [Float], regions: [DiarizationRunner.SpeakerSegment],
                                  only keys: Set<String>, model: VoiceModel = .current) async throws -> [String: [[Float]]] {
        let floor = VoiceActivity.speechFloor(samples)
        let ranges = ClusterVoice.clipRanges(regions, sampleCount: samples.count, window: PeopleMatch.clipSeconds)
            .filter { keys.contains($0.key) }
            .mapValues { $0.filter { VoiceActivity.rms(samples[$0]) >= floor } }
            .filter { $0.value.count >= ClusterVoice.minClips }
        let order = ranges.keys.sorted()
        let embeddings = try await PeopleEmbedder.embed(order.flatMap { ranges[$0]!.map { samples[$0] } }, model: model)
        // One embedding per clip, or the slices below would run past the end
        // (an embedder that dropped a clip): nothing is matched rather than
        // a crash or clips filed under the wrong speaker.
        guard embeddings.count == order.map({ ranges[$0]!.count }).reduce(0, +) else {
            AppLog.warn("people", "embedder returned \(embeddings.count) embeddings for \(order.map({ ranges[$0]!.count }).reduce(0, +)) clips")
            return [:]
        }
        var out: [String: [[Float]]] = [:]
        var i = 0
        for key in order {
            let n = ranges[key]!.count
            out[key] = Array(embeddings[i..<(i + n)])
            i += n
        }
        return out
    }
}

/// Names a recording's speakers after saved people. Runs after every
/// transcription (JobManager, before the run's version is saved) and from
/// Detail → Find people.
@MainActor
enum PeopleNamer {
    /// How many speakers were given a person's name.
    @discardableResult
    static func apply(to recording: Recording, repository: RecordingRepository,
                      store: PeopleStore = .shared, unknown: UnknownVoiceStore = .shared) async -> Int {
        // With no one saved yet it still runs (Find people on the overview):
        // the unnamed voices it reads feed "People you meet often".
        let people = store.load()
        let segments = recording.segments.sorted { $0.startSeconds < $1.startSeconds }
        var names: [String: String?] = [:]
        for s in segments { if let key = s.speaker, names[key] == nil { names[key] = .some(s.speakerName) } }
        let me = TranscriptionRunner.meName(UserDefaults.standard.string(forKey: "ui.myName"))
        let keys = PeopleMatch.renamable(names: names, people: people, me: me)
        guard !keys.isEmpty else {
            // Nothing to match this time: what an earlier run logged for
            // this recording points at speakers that may not exist now.
            AppLog.attempt("people", "clearing the match log") { try store.log([:], in: recording.id) }
            unknown.record([], for: recording.id)
            return 0
        }
        // The other people are read from the call track in a split-track
        // meeting (see PeopleVoice.source); keys never include the user's.
        let src = PeopleVoice.source(for: "", in: recording, regions: PeopleVoice.regions(segments))
        let regions = src.regions
        let path = src.path
        // Read now, before the long await: afterwards the transcript may
        // have been replaced (a new run, a restore) and these rows deleted.
        let withMe = segments.contains {
            $0.speaker == TranscriptionRunner.micSpeakerKey
                || $0.speakerName?.caseInsensitiveCompare(me) == .orderedSame
        }
        let time = PeopleVoice.speakingTime(segments)
        // Who the calendar invite says was there (the user is not on this list).
        let attendees = MeetingContext.decode(recording.meetingContextJSON)?.attendees ?? []
        let signature = segments.map { "\($0.speaker ?? "")@\($0.startSeconds)" }.joined(separator: ",")
        let model = VoiceModel.current
        do {
            let samples = try await AudioDecoder().decodeAll(file: URL(fileURLWithPath: path))
            let clusters = try await PeopleVoice.clusterEmbeddings(samples: samples, regions: regions, only: keys, model: model)
            // The voice model was switched while the audio was read: these
            // embeddings are not comparable with the voices now saved.
            guard VoiceModel.current == model else { return 0 }
            // A speaker already carrying the person's name is not asked about.
            let assessed = PeopleMatch.assess(clusters, people: people, invited: PeopleMatch.invited(attendees, people: people))
                .filter { key, a in
                a.accepted || (names[key] ?? nil)?.caseInsensitiveCompare(a.person.name) != .orderedSame
            }
            // Never over a saved person's name, one speaker per person.
            let planned = PeopleMatch.plan(assessed, names: names)
            let found = planned.found
            // The recording may have been deleted or re-run meanwhile: then
            // these speaker keys may name different people now.
            guard recording.modelContext != nil, !recording.isDeleted,
                  recording.segments.sorted(by: { $0.startSeconds < $1.startSeconds })
                    .map({ "\($0.speaker ?? "")@\($0.startSeconds)" }).joined(separator: ",") == signature
            else {
                AppLog.info("people", "transcript changed while voices were read; matching dropped")
                return 0
            }
            // Unnamed speakers no saved person matched: kept for suggestions.
            let date = Date(timeIntervalSince1970: TimeInterval(recording.createdAtMillis) / 1000)
            unknown.record(clusters.compactMap { key, clips -> UnknownVoiceStore.Entry? in
                guard (names[key] ?? nil)?.isEmpty ?? true, found[key]?.accepted != true,
                      clips.count >= ClusterVoice.minClips else { return nil }
                return .init(recordingId: recording.id, speaker: key, centroid: VoiceActivity.normalizedMean(clips),
                             seconds: time[key] ?? 0, date: date, withMe: withMe, model: model.rawValue)
            }, for: recording.id)
            // People may have been renamed, merged or deleted while the audio
            // was read: name speakers after who they are now, by id.
            let now = Dictionary(store.load().map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
            let matches = planned.rename.compactMapValues { now[$0] }
            do { try store.log(found, in: recording.id) } catch {
                AppLog.warn("people", "match log not saved: \(error.localizedDescription)")
            }
            var named = 0
            var provenance: [(hearing: String, person: UUID, invited: Bool)] = []
            defer {
                do { try store.noteNamed(provenance) } catch {
                    AppLog.warn("people", "naming provenance not saved: \(error.localizedDescription)")
                }
            }
            for (key, person) in matches.sorted(by: { $0.key < $1.key })
            where (names[key] ?? nil) != person.name {
                try repository.setSpeakerName(person.name, for: key, in: recording)
                provenance.append((Person.Hearing.key(recording.id, key), person.id, false))
                named += 1
            }
            // A small call where voices left exactly one speaker and exactly one
            // invited person unaccounted for: that speaker is them. Named only,
            // never learned from: no voice said so.
            if (1...PeopleMatch.inviteFillMax).contains(attendees.count) {
                var current = names.compactMapValues { $0 }.filter { !$0.value.isEmpty }
                for (key, person) in matches { current[key] = person.name }
                let missing = attendees.filter { a in !current.values.contains { MeetingContext.sameName($0, a) } }
                let open = keys.filter { current[$0] == nil && (time[$0] ?? 0) >= PeopleMatch.inviteFillSeconds }
                if missing.count == 1, open.count == 1, let key = open.first {
                    let saved = now.values.first { MeetingContext.sameName($0.name, missing[0]) }
                    try repository.setSpeakerName(saved?.name ?? missing[0], for: key, in: recording)
                    if let saved { provenance.append((Person.Hearing.key(recording.id, key), saved.id, true)) }
                    named += 1
                    AppLog.info("people", "named the one remaining speaker after the one remaining invitee")
                }
            }
            // Clear matches teach the voice too: the same clips, no second read.
            var learned = 0
            if PeopleMatch.keepLearning {
                for (key, a) in PeopleMatch.learnable(found, clips: clusters) {
                    guard let person = now[a.person.id], let clips = clusters[key] else { continue }
                    let print = Voiceprint(model: model.rawValue, seconds: Double(clips.count) * PeopleMatch.clipSeconds,
                                           embeddings: clips)
                    do {
                        try store.add(print, to: person.id, from: recording.id, speakers: Person.Sample.speakers([key]))
                        learned += 1
                    } catch {
                        AppLog.info("people", "not learned from \(key): \(error.localizedDescription)")
                    }
                }
            }
            AppLog.info("people", "\(found.values.filter(\.accepted).count) of \(keys.count) speakers matched a saved person, \(named) renamed, \(learned) learned from")
            return named
        } catch {
            AppLog.warn("people", "matching skipped: \(error.localizedDescription)")
            return 0
        }
    }
}
