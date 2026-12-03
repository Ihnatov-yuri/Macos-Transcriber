import Foundation

// `transcriberrcli mcp` — Model Context Protocol server over stdio.
//
// Hand-rolled JSON-RPC 2.0: the official swift-sdk needs a Swift 6 toolchain
// manifest while this project builds in Swift 5 language mode, and the
// surface we need is five methods. Newline-delimited requests on stdin,
// single-line responses on stdout. NOTHING else may write to stdout —
// AppLog goes to os_log + file, and every KB code path is print-free;
// diagnostics here go to stderr.
//
// Register with:  claude mcp add transcriberr -- <path>/transcriberrcli mcp

/// Protocol revisions this server speaks, newest first. Per the spec,
/// `initialize` answers with a version we support (the client's if it is
/// one of them, else our latest) and lets the client decide, rather than
/// echoing a revision it has never seen.
private let mcpSupportedProtocols = ["2025-06-18", "2025-03-26", "2024-11-05"]
private let mcpProtocolFallback = mcpSupportedProtocols[0]

func runMCPServer() -> Int32 {
    let server = MCPServer()
    return server.run()
}

final class MCPServer {
    /// Opened lazily at first tool call so `initialize` succeeds even if the
    /// store is missing — the error then surfaces per-call inside the MCP
    /// client, which is friendlier than dying on connect.
    private var kb: KBService?

    private func service() throws -> KBService {
        if let kb { return kb }
        let opened = try KBService.openReadOnly()
        kb = opened
        return opened
    }

    /// This executable as it was when the server started. A client keeps one
    /// server process for as long as it runs (days), so after a release the
    /// old code would go on reading a store whose schema had moved on, and
    /// every call would fail ("Cannot migrate store in-place") until the user
    /// reconnected by hand. When the file on disk changes, the server
    /// re-executes itself in place: same process, same stdin/stdout, so the
    /// client's connection survives, and the unread requests are handed over.
    /// The running binary itself: argv[0] is only a bare name when a client
    /// starts the server through PATH, and would resolve against the cwd.
    private static let executable = (Bundle.main.executableURL
        ?? URL(fileURLWithPath: CommandLine.arguments[0])).resolvingSymlinksInPath()
    private static func stamp() -> Date? {
        (try? FileManager.default.attributesOfItem(atPath: executable.path))?[.modificationDate] as? Date
    }
    private let startedWith = MCPServer.stamp()
    static let replayKey = "TRANSCRIBERR_MCP_REPLAY"

    /// Replaced on disk, and the new file has stopped changing (a build
    /// writes it in steps).
    private var isStale: Bool {
        guard let then = startedWith, let now = Self.stamp() else { return false }
        return now != then && Date().timeIntervalSince(now) > 3
    }

    /// Set when exec failed once: retrying it on every read would leak and log each time.
    private var reexecFailed = false

    private func reexec(handingOver pending: Data) {
        setenv(Self.replayKey, pending.base64EncodedString(), 1)
        FileHandle.standardError.write("transcriberr mcp: binary updated, restarting in place\n".data(using: .utf8)!)
        let path = Self.executable.path
        var argv: [UnsafeMutablePointer<CChar>?] = [strdup(path), strdup("mcp"), nil]
        execv(path, &argv)
        // Only reached when exec failed: carry on with the old code.
        unsetenv(Self.replayKey)
        reexecFailed = true
        FileHandle.standardError.write("transcriberr mcp: restart failed (\(errno)), keeping the running version\n".data(using: .utf8)!)
    }

    func run() -> Int32 {
        let stdin = FileHandle.standardInput
        var buffer = Data()
        // Requests the previous version read but had not answered.
        if let handed = ProcessInfo.processInfo.environment[Self.replayKey], let data = Data(base64Encoded: handed) {
            unsetenv(Self.replayKey)
            buffer = data
        }
        // Dropping the rest of an over-long line, up to its newline.
        var discarding = false
        while true {
            if buffer.firstIndex(of: 0x0A) == nil {
                let chunk = stdin.availableData
                if chunk.isEmpty {   // EOF
                    // A final request with no trailing newline is still a request.
                    if !buffer.isEmpty, !discarding { handleLine(buffer) }
                    return 0
                }
                buffer.append(chunk)
            }
            if discarding {
                guard let nl = buffer.firstIndex(of: 0x0A) else {
                    buffer.removeAll()
                    continue
                }
                buffer.removeSubrange(buffer.startIndex...nl)
                discarding = false
            }
            // A client (or anything else on the pipe) sending bytes with no
            // newline would grow this buffer without bound.
            if buffer.firstIndex(of: 0x0A) == nil, buffer.count > Self.maxRequestBytes {
                rejectOversized()
                buffer.removeAll()
                discarding = true
                continue
            }
            if !reexecFailed, isStale { reexec(handingOver: buffer) }
            while let nl = buffer.firstIndex(of: 0x0A) {
                let lineData = buffer.subdata(in: buffer.startIndex..<nl)
                buffer.removeSubrange(buffer.startIndex...nl)
                guard !lineData.isEmpty else { continue }
                guard lineData.count <= Self.maxRequestBytes else { rejectOversized(); continue }
                handleLine(lineData)
            }
        }
    }

    /// No request this server answers comes near it (tool arguments are a
    /// query and a few ids).
    static let maxRequestBytes = 8 << 20

    private func rejectOversized() {
        FileHandle.standardError.write("transcriberr mcp: request over \(Self.maxRequestBytes >> 20) MB dropped\n".data(using: .utf8)!)
        send(["jsonrpc": "2.0", "id": NSNull(),
              "error": ["code": -32700, "message": "Parse error: request larger than \(Self.maxRequestBytes >> 20) MB"]])
    }

    private func handleLine(_ data: Data) {
        guard let parsed = try? JSONSerialization.jsonObject(with: data) else {
            // Parse error with no usable id — per JSON-RPC, id is null.
            send(["jsonrpc": "2.0", "id": NSNull(),
                  "error": ["code": -32700, "message": "Parse error"]])
            return
        }
        guard let message = parsed as? [String: Any],
              let method = message["method"] as? String else {
            // Valid JSON but not a request object: Invalid Request, echoing
            // the id when there is one so the client can match it.
            let object = parsed as? [String: Any]
            // A response (result/error) is never answered.
            if object?["result"] != nil || object?["error"] != nil { return }
            let id = object?["id"] ?? NSNull()
            send(["jsonrpc": "2.0", "id": id,
                  "error": ["code": -32600, "message": "Invalid Request"]])
            return
        }
        let id = message["id"]
        let params = message["params"] as? [String: Any] ?? [:]

        // Notifications (no id) get no response.
        if id == nil {
            return
        }

        switch method {
        case "initialize":
            let requested = params["protocolVersion"] as? String
            let negotiated = requested.flatMap { mcpSupportedProtocols.contains($0) ? $0 : nil }
                ?? mcpProtocolFallback
            // The CLI's embedded Info.plist carries $(MARKETING_VERSION), so
            // the reported version follows the release; no hard-coded fallback.
            reply(id, result: [
                "protocolVersion": negotiated,
                "capabilities": ["tools": [String: Any]()],
                "serverInfo": ["name": "transcriberr",
                               "version": Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "unknown"],
            ])
        case "ping":
            reply(id, result: [:])
        case "tools/list":
            // Switched off in Settings: nothing is offered at all.
            reply(id, result: ["tools": AssistantAccess.isAllowed ? Self.toolDefinitions : []])
        case "tools/call":
            let name = params["name"] as? String ?? ""
            let arguments = params["arguments"] as? [String: Any] ?? [:]
            // MCP reports an unknown tool as a protocol error, not a tool result.
            guard Self.toolDefinitions.contains(where: { $0["name"] as? String == name }) else {
                send(["jsonrpc": "2.0", "id": id ?? NSNull(),
                      "error": ["code": -32602, "message": "Unknown tool: \(name)"]])
                return
            }
            // Read again on every call: switching access off in Settings
            // stops an assistant that connected while it was on.
            guard AssistantAccess.isAllowed else {
                reply(id, result: toolError(AssistantAccess.refusal))
                return
            }
            let result = callTool(name, arguments)
            if result["isError"] as? Bool != true { AssistantAccess.noteRead() }
            reply(id, result: result)
        default:
            send(["jsonrpc": "2.0", "id": id ?? NSNull(),
                  "error": ["code": -32601, "message": "Method not found: \(method)"]])
        }
    }

    // MARK: - Tools

    /// Every tool returns markdown text content; failures use isError so the
    /// LLM sees an actionable message instead of a protocol fault.
    private func callTool(_ name: String, _ arguments: [String: Any]) -> [String: Any] {
        do {
            let kb = try service()
            let text: String
            switch name {
            case "kb_list":
                var since: Date?
                if let raw = arguments["since"] as? String {
                    since = KBService.parseSince(raw)
                    if since == nil {
                        return toolError("Cannot parse since '\(raw)'. Use ISO8601 or 7d/24h style.")
                    }
                }
                let rows = try kb.list(folder: arguments["folder"] as? String,
                                       tag: arguments["tag"] as? String,
                                       since: since,
                                       limit: limitArg(arguments, 25),
                                       includeArchived: boolArg(arguments, "include_archive"))
                text = KBRender.markdownList(rows)

            case "kb_search":
                guard let query = arguments["query"] as? String, !query.isEmpty else {
                    return toolError("'query' is required.")
                }
                text = KBRender.markdown(
                    try kb.search(query, limit: limitArg(arguments, 20),
                                  includeArchived: boolArg(arguments, "include_archive")).map { $0.styled(styleArg(arguments)) },
                    query: query)

            case "kb_get_transcript":
                guard let id = arguments["id"] as? String, !id.isEmpty else {
                    return toolError("'id' is required (from kb_list or kb_search).")
                }
                text = KBRender.markdown(try kb.transcript(
                    id: id,
                    startSeconds: doubleArg(arguments, "start_seconds"),
                    endSeconds: doubleArg(arguments, "end_seconds"),
                    offset: intArg(arguments, "offset", 0),
                    limit: limitArg(arguments, 200)).styled(styleArg(arguments)))

            case "kb_get_outputs":
                guard let id = arguments["id"] as? String, !id.isEmpty else {
                    return toolError("'id' is required (from kb_list or kb_search).")
                }
                text = KBRender.markdown(
                    try kb.outputs(id: id, presetId: arguments["preset"] as? String))

            case "kb_folders_tags":
                text = KBRender.markdown(folders: try kb.folders(includeArchived: boolArg(arguments, "include_archive")),
                                         tags: try kb.tags(includeArchived: boolArg(arguments, "include_archive")))

            case "kb_stats":
                text = KBRender.markdown(try kb.stats(includeArchived: boolArg(arguments, "include_archive")))

            default:
                return toolError("Unknown tool: \(name)")
            }
            return ["content": [["type": "text", "text": text]]]
        } catch {
            return toolError(error.localizedDescription)
        }
    }

    private func toolError(_ message: String) -> [String: Any] {
        ["content": [["type": "text", "text": message]], "isError": true]
    }

    private func intArg(_ args: [String: Any], _ key: String, _ def: Int) -> Int {
        (args[key] as? NSNumber)?.intValue ?? (args[key] as? String).flatMap(Int.init) ?? def
    }

    /// One response is one line on stdout: an unbounded limit would hand the
    /// client a whole library in a single message. Page with `offset` instead.
    private func limitArg(_ args: [String: Any], _ def: Int) -> Int {
        min(max(intArg(args, "limit", def), 1), 1000)
    }

    private func styleArg(_ args: [String: Any]) -> TranscriptStyle {
        (args["style"] as? String).flatMap { TranscriptStyle(rawValue: $0.lowercased()) } ?? .clean
    }

    /// A flag as clients send it: true/false, 1/0, or "true"/"false" in a string.
    private func boolArg(_ args: [String: Any], _ key: String) -> Bool {
        if let b = args[key] as? Bool { return b }
        if let n = args[key] as? NSNumber { return n.intValue != 0 }
        if let s = (args[key] as? String)?.lowercased() { return ["true", "1", "yes"].contains(s) }
        return false
    }

    private func doubleArg(_ args: [String: Any], _ key: String) -> Double? {
        (args[key] as? NSNumber)?.doubleValue ?? (args[key] as? String).flatMap(Double.init)
    }

    // MARK: - Tool schemas

    static let toolDefinitions: [[String: Any]] = [
        [
            "name": "kb_list",
            "description": "List recordings in the Transcriberr knowledge base, newest first. "
                + "Each row shows the id prefix, title, date, duration, folder, tags, and which "
                + "generated outputs (summary/minutes/…) exist, plus the title of the calendar meeting it was "
                + "matched to, if any. Filter by folder, tag, or recency.",
            "inputSchema": [
                "type": "object",
                "properties": [
                    "folder": ["type": "string", "description": "Only recordings in this folder (case-insensitive name)."],
                    "tag": ["type": "string", "description": "Only recordings with this tag."],
                    "since": ["type": "string", "description": "ISO8601 timestamp or relative like '7d', '24h'."],
                    "limit": ["type": "integer", "description": "Max rows (default 25)."],
                    "include_archive": ["type": "boolean", "description": "Also include recordings the user moved to the Archive (hidden by default)."],
                ],
            ],
        ],
        [
            "name": "kb_search",
            "description": "Full-text search across all transcript segments and titles. Returns "
                + "per-recording hits with up to 5 matching timestamped lines each. Use the returned "
                + "id with kb_get_transcript or kb_get_outputs.",
            "inputSchema": [
                "type": "object",
                "properties": [
                    "query": ["type": "string", "description": "Text to find (case-insensitive)."],
                    "limit": ["type": "integer", "description": "Max recordings returned (default 20)."],
                    "include_archive": ["type": "boolean", "description": "Also include recordings the user moved to the Archive (hidden by default)."],
                    "style": ["type": "string", "enum": ["clean", "verbatim"],
                              "description": "clean (default): hesitation sounds (um, uh, е, мм) and stutters removed, for reading. verbatim: exactly as recognized, for analysing speech habits such as tic words and repeats."],
                ],
                "required": ["query"],
            ],
        ],
        [
            "name": "kb_get_transcript",
            "description": "Read a recording's transcript with speaker names and timestamps. "
                + "The header names the calendar meeting the recording was matched to (title, time, "
                + "other attendees), if any. Paginated (default 200 segments per call — the footer says how to fetch more) and "
                + "sliceable by time range. Ids are accepted as unique prefixes (≥4 chars). "
                + "Transcripts can be long: prefer kb_get_outputs (stored summaries) when a summary suffices.",
            "inputSchema": [
                "type": "object",
                "properties": [
                    "id": ["type": "string", "description": "Recording UUID or unique prefix from kb_list/kb_search."],
                    "start_seconds": ["type": "number", "description": "Only segments ending at/after this time."],
                    "end_seconds": ["type": "number", "description": "Only segments starting at/before this time."],
                    "offset": ["type": "integer", "description": "Segment offset for pagination (default 0)."],
                    "limit": ["type": "integer", "description": "Max segments (default 200)."],
                    "style": ["type": "string", "enum": ["clean", "verbatim"],
                              "description": "clean (default): hesitation sounds (um, uh, е, мм) and stutters removed, for reading. verbatim: exactly as recognized, for analysing speech habits such as tic words and repeats."],
                ],
                "required": ["id"],
            ],
        ],
        [
            "name": "kb_get_outputs",
            "description": "Read the stored LLM-generated documents for a recording: summary, "
                + "minutes, clean transcript, translation, context-rewrite. Much shorter than the raw "
                + "transcript — prefer this first.",
            "inputSchema": [
                "type": "object",
                "properties": [
                    "id": ["type": "string", "description": "Recording UUID or unique prefix."],
                    "preset": ["type": "string", "description": "Only this preset (e.g. 'summary', 'minutes')."],
                ],
                "required": ["id"],
            ],
        ],
        [
            "name": "kb_folders_tags",
            "description": "List all folders and tags with recording counts — the organization "
                + "vocabulary usable as kb_list filters. Archived recordings are not counted unless include_archive is true.",
            "inputSchema": ["type": "object", "properties": ["include_archive": ["type": "boolean", "description": "Count the Archive too."]]],
        ],
        [
            "name": "kb_stats",
            "description": "Knowledge-base overview: recording count, total audio duration, "
                + "languages, folders/tags/outputs counts, date range. Archived recordings are left out unless include_archive is true.",
            "inputSchema": ["type": "object", "properties": ["include_archive": ["type": "boolean", "description": "Count the Archive too."]]],
        ],
    ]

    // MARK: - Transport

    private func reply(_ id: Any?, result: [String: Any]) {
        send(["jsonrpc": "2.0", "id": id ?? NSNull(), "result": result])
    }

    private func send(_ payload: [String: Any]) {
        guard var data = try? JSONSerialization.data(withJSONObject: payload) else {
            FileHandle.standardError.write(Data("mcp: response serialization failed\n".utf8))
            return
        }
        data.append(0x0A)
        FileHandle.standardOutput.write(data)
    }
}
