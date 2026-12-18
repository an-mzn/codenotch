import Foundation
import CoreServices

/// Reads Claude Code's session transcripts and extracts *only* token counts.
///
/// What it reads, per record, and nothing else:
///   timestamp, cwd, gitBranch, sessionId, requestId, version,
///   message.model, message.usage.{input,output,cache_read,cache_creation}_tokens
///
/// It never touches `message.content`, `toolUseResult`, `attachment` records, or
/// the `tool-results/` and `subagents/` sibling directories. Transcripts can hold
/// secrets an agent read from a project; this feature must never be a way for them
/// to leave the machine — and nothing here is ever sent anywhere.
///
/// Reading is incremental: each file's byte offset is stored, so later passes only
/// parse what was appended. A trailing partial line (Claude Code mid-write) is left
/// unconsumed until its newline arrives.
final class CostIndexer {
    /// Which CLI wrote the transcripts under `root`.
    enum Format { case claude, codex }

    private let store: CostStore
    private let root: URL
    private let format: Format
    /// Codex rollouts carry session id, cwd and model in earlier lines than the
    /// token counts; remember them per file across incremental reads.
    private struct CodexContext {
        var sessionId = ""
        var cwd = ""
        var model = ""
        var totals: [Int]?
        var lastKey: String?
        var rootTurnID: String?
    }
    private static let codexFormatVersion = 3
    private var codexContext: [String: CodexContext] = [:]
    private var codexCleanupKeys: Set<String> = []
    private let queue = DispatchQueue(label: "com.vinz.codenotch.costs.indexer", qos: .utility)
    private var stream: FSEventStreamRef?
    private var gitRootCache: [String: String] = [:]
    /// What the next coalesced pass will read; nil while none is waiting.
    private var pendingPass: Pass?

    /// Called on the indexer queue after a pass that changed something.
    var onChange: (() -> Void)?

    /// The root as FSEvents names the paths under it: every symlink resolved,
    /// so /private/var rather than /var, and wherever a symlinked config
    /// folder really is. `resolvingSymlinksInPath()` is not that — it turns
    /// /private/var back into /var.
    private let resolvedRoot: String

    init?(store: CostStore, root: URL, format: Format = .claude) {
        self.store = store
        self.root = root
        self.format = format
        guard FileManager.default.fileExists(atPath: root.path) else { return nil }
        if let real = realpath(root.path, nil) {
            resolvedRoot = String(cString: real)
            free(real)
        } else {
            resolvedRoot = root.path
        }
    }

    deinit { stopWatching() }

    // MARK: Scanning

    func start() {
        scan()
        startWatching()
    }

    /// What a pass reads: every transcript under the root, or only the ones
    /// FSEvents reported written to.
    ///
    /// Reading everything is what launch does, and what a pass falls back to
    /// whenever FSEvents loses track. It used to be what every write did as
    /// well: with a session running, the whole history — thousands of files
    /// listed, stat()ed and looked up — every few seconds, for the one or two
    /// files that can have anything new.
    enum Pass: Equatable {
        case everything
        case files(Set<String>)

        /// Two batches waiting for the same pass.
        func merged(with other: Pass) -> Pass {
            guard case .files(let mine) = self, case .files(let theirs) = other else { return .everything }
            return .files(mine.union(theirs))
        }
    }

    /// The pass one batch of file-level FSEvents asks for.
    ///
    /// The transcripts written to, created or renamed into place, under the
    /// rules a full pass enumerates by: `.jsonl`, and nothing hidden. A batch
    /// that has lost track of files asks for everything: events dropped, or
    /// coalesced into "look under here yourself", or a folder moved in whole,
    /// which brings its transcripts with no event of their own. A folder
    /// merely created needs nothing — the files written into it report
    /// themselves.
    static func pass(forEventPaths paths: [String], flags: [FSEventStreamEventFlags], root: String) -> Pass {
        let lostTrack = FSEventStreamEventFlags(kFSEventStreamEventFlagMustScanSubDirs
            | kFSEventStreamEventFlagUserDropped | kFSEventStreamEventFlagKernelDropped
            | kFSEventStreamEventFlagRootChanged
            | kFSEventStreamEventFlagMount | kFSEventStreamEventFlagUnmount)
        let isDir = FSEventStreamEventFlags(kFSEventStreamEventFlagItemIsDir)
        let renamed = FSEventStreamEventFlags(kFSEventStreamEventFlagItemRenamed)
        let prefix = root.hasSuffix("/") ? root : root + "/"
        var files: Set<String> = []
        for (path, flag) in zip(paths, flags) {
            if flag & lostTrack != 0 { return .everything }
            if flag & isDir != 0 {
                if flag & renamed != 0 { return .everything }
                continue
            }
            guard path.hasSuffix(".jsonl") else { continue }
            // Hidden as `skipsHiddenFiles` means it: a dot file, or anything
            // inside a dot folder, below the root. Never the folders above
            // it — `~/.claude` is one, and a symlinked config folder can
            // really be under another — so a path that does not start with
            // the root is not judged at all.
            if path.hasPrefix(prefix),
               path.dropFirst(prefix.count).split(separator: "/").contains(where: { $0.hasPrefix(".") }) {
                continue
            }
            files.insert(path)
        }
        // More paths than flags would be a malformed batch: trust none of it.
        return paths.count == flags.count ? .files(files) : .everything
    }

    func scan(_ pass: Pass = .everything) {
        queue.async { [weak self] in self?.performScan(pass) }
    }

    private func performScan(_ pass: Pass) {
        guard case .files(let paths) = pass else { return performScan() }
        var changed = false
        for path in paths where indexFile(URL(fileURLWithPath: path), cursor: store.fileCursor(path)) {
            changed = true
        }
        if changed { onChange?() }
    }

    private func performScan() {
        let keys: [URLResourceKey] = [.contentModificationDateKey, .isRegularFileKey]
        guard let e = FileManager.default.enumerator(at: root, includingPropertiesForKeys: keys,
                                                     options: [.skipsHiddenFiles]) else { return }
        var files: [(url: URL, mtime: Date)] = []
        for case let url as URL in e where url.pathExtension == "jsonl" {
            let m = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
            files.append((url, m ?? .distantPast))
        }
        // Newest first: the current period becomes correct before the backfill finishes.
        files.sort { $0.mtime > $1.mtime }

        // Each file is visited once, so cursors read up front are still
        // current when their file's turn comes.
        let cursors = store.fileCursors()
        var changed = false
        for f in files where indexFile(f.url, cursor: cursors[f.url.path]) { changed = true }
        if changed { onChange?() }
    }

    /// Returns true when new rows were written. `cursor` is the file's stored
    /// one, nil for a file never read.
    @discardableResult
    private func indexFile(_ url: URL, cursor: CostStore.FileCursor?) -> Bool {
        let path = url.path
        // A full pass visits every transcript, so this runs thousands of times
        // on a large history. stat() returns the same size/inode/mtime that
        // attributesOfItem did, without also reading every extended attribute and
        // the catalog info, which was most of the idle CPU (#500).
        var st = stat()
        guard stat(path, &st) == 0 else { return false }
        let size = Int(st.st_size)
        let inode = Int(st.st_ino)
        let mtime = Double(st.st_mtimespec.tv_sec) + Double(st.st_mtimespec.tv_nsec) / 1e9

        var offset = 0
        if let cursor {
            let recent = mtime > Date().timeIntervalSince1970 - 56 * 86_400
            if cursor.inode != inode || size < cursor.offset ||
               (format == .codex && cursor.formatVersion < Self.codexFormatVersion && recent) {
                offset = 0                          // rotated, truncated or recent legacy Codex index
                codexContext.removeValue(forKey: path)
            } else if size == cursor.offset {
                return false                        // nothing appended
            } else {
                offset = cursor.offset
            }
        }
        guard size > offset else { return false }

        guard let handle = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? handle.close() }
        do { try handle.seek(toOffset: UInt64(offset)) } catch { return false }
        guard let data = try? handle.readToEnd(), !data.isEmpty else { return false }

        // The directory name encodes the folder the session was started in, which
        // is a better project key than a deep cwd when the git root is gone.
        let folder = format == .claude ? url.deletingLastPathComponent().lastPathComponent : ""
        if format == .codex {
            codexCleanupKeys.removeAll(keepingCapacity: true)
            if offset == 0 { codexContext.removeValue(forKey: path) }
            else if codexContext[path] == nil { primeCodexContext(url, before: offset) }
        }
        var events: [UsageEvent] = []
        var malformed = 0
        var consumed = 0

        data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            guard let base = raw.bindMemory(to: UInt8.self).baseAddress else { return }
            let buf = UnsafeBufferPointer(start: base, count: raw.count)
            var start = 0
            for i in 0..<buf.count {
                guard buf[i] == 0x0A else { continue }
                if i > start {
                    let slice = UnsafeBufferPointer(rebasing: buf[start..<i])
                    switch format == .claude ? parse(slice, folder: folder) : parseCodex(slice, path: path) {
                    case .event(let e): events.append(e)
                    case .malformed:    malformed += 1
                    case .skip:         break
                    }
                }
                start = i + 1
                consumed = start          // only advance past complete lines
            }
        }

        guard consumed > 0 else { return false }   // no complete line yet
        store.commit(events: events, path: path, inode: inode, size: size,
                     offset: offset + consumed, mtime: mtime,
                     formatVersion: format == .codex ? Self.codexFormatVersion : 0,
                     removeKeys: format == .codex ? codexCleanupKeys : [])
        store.recordParseErrors(path: path, count: malformed, reason: "malformed line")
        return !events.isEmpty || (format == .codex && !codexCleanupKeys.isEmpty)
    }

    // MARK: Parsing

    private enum ParseResult {
        case event(UsageEvent)
        case skip          // not an assistant turn, or synthetic — expected, not an error
        case malformed     // broken JSON or a missing field we require
    }

    private static let marker = Array("\"assistant\"".utf8)

    private lazy var isoWithMillis: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()
    private lazy var isoPlain = ISO8601DateFormatter()

    private func parse(_ line: UnsafeBufferPointer<UInt8>, folder: String) -> ParseResult {
        // Cheap pre-filter: most lines are user turns or attachments and never
        // reach the JSON parser.
        guard Self.contains(line, Self.marker) else { return .skip }
        guard let obj = (try? JSONSerialization.jsonObject(with: Data(line))) as? [String: Any] else {
            return .malformed
        }
        guard obj["type"] as? String == "assistant" else { return .skip }

        guard let message = obj["message"] as? [String: Any],
              let usage = message["usage"] as? [String: Any],
              let model = message["model"] as? String else { return .malformed }
        // Synthetic turns are local error placeholders, not billed requests.
        guard model != "<synthetic>" else { return .skip }

        guard let cwd = obj["cwd"] as? String,
              let sessionId = obj["sessionId"] as? String ?? obj["session_id"] as? String,
              let stamp = obj["timestamp"] as? String,
              let date = isoWithMillis.date(from: stamp) ?? isoPlain.date(from: stamp),
              let input = int(usage["input_tokens"]),
              let output = int(usage["output_tokens"]) else { return .malformed }

        let cacheRead = int(usage["cache_read_input_tokens"]) ?? 0
        let cacheWrite = int(usage["cache_creation_input_tokens"]) ?? 0
        let ts = Int(date.timeIntervalSince1970)

        // Claude Code appends the same turn several times while streaming, each
        // write carrying a larger output count. Collapse them by request id and
        // keep the maximum (see CostStore.commit).
        let key: String
        if let requestId = obj["requestId"] as? String, !requestId.isEmpty {
            key = "r:\(requestId)"
        } else {
            key = "s:\(sessionId):\(ts):\(input):\(output):\(cacheRead):\(cacheWrite)"
        }

        var branch = obj["gitBranch"] as? String
        if branch?.isEmpty ?? false { branch = nil }

        return .event(UsageEvent(
            ts: ts,
            sessionId: sessionId,
            dedupeKey: key,
            project: projectRoot(for: cwd, folder: folder),
            cwd: cwd,
            branch: branch,
            model: model,
            input: input,
            output: output,
            cacheRead: cacheRead,
            cacheWrite: cacheWrite,
            ccVersion: obj["version"] as? String
        ))
    }

    // MARK: Codex rollouts
    //
    // Lines: {"timestamp","type":"session_meta","payload":{"id","cwd",…}},
    //        {"type":"response_item"|"event_msg","payload":{"type":"turn_context","cwd","model"}},
    //        {"type":"event_msg","payload":{"type":"token_count","info":{"last_token_usage":{…}}}}.
    // Only the token counts become events; the other two feed the per-file context.

    private static let codexMarkers: [[UInt8]] = [Array("token_count".utf8), Array("session_meta".utf8), Array("turn_context".utf8), Array("task_started".utf8)]

    /// Recover the last model and cumulative token counter when resuming an
    /// existing rollout. The head carries identity; read backward in bounded
    /// chunks until the recent structured context and usage records are found.
    private func primeCodexContext(_ url: URL, before offset: Int) {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return }
        defer { try? handle.close() }
        var context = CodexContext()
        let head = handle.readData(ofLength: 64 * 1024)
        for line in head.split(separator: 0x0A) {
            guard let record = (try? JSONSerialization.jsonObject(with: Data(line))) as? [String: Any],
                  record["type"] as? String == "session_meta",
                  let payload = record["payload"] as? [String: Any] else { continue }
            context.sessionId = payload["id"] as? String ?? payload["session_id"] as? String ?? url.deletingPathExtension().lastPathComponent
            context.cwd = payload["cwd"] as? String ?? ""
            context.model = payload["model"] as? String ?? ""
            break
        }
        var end = offset
        var foundModel = false
        var foundTotals = false
        var foundRoot = false
        while end > 0 && (!foundModel || !foundTotals || !foundRoot) {
            let start = max(0, end - 1024 * 1024)
            do { try handle.seek(toOffset: UInt64(start)) } catch { break }
            let chunk = handle.readData(ofLength: end - start)
            for line in chunk.split(separator: 0x0A).reversed() {
                let relevant = line.withUnsafeBytes { raw in
                    let buffer = raw.bindMemory(to: UInt8.self)
                    return Self.codexMarkers.contains { Self.contains(buffer, $0) }
                }
                guard relevant, let record = (try? JSONSerialization.jsonObject(with: Data(line))) as? [String: Any],
                      let payload = record["payload"] as? [String: Any] else { continue }
                let type = payload["type"] as? String ?? record["type"] as? String
                if !foundRoot, type == "turn_context" || type == "task_started" {
                    context.rootTurnID = payload["root_turn_id"] as? String ?? payload["turn_id"] as? String
                    foundRoot = true
                }
                if !foundModel, record["type"] as? String == "turn_context" || payload["type"] as? String == "turn_context" {
                    if let model = payload["model"] as? String, !model.isEmpty {
                        context.model = model
                        context.cwd = payload["cwd"] as? String ?? context.cwd
                        foundModel = true
                    }
                }
                if !foundTotals, payload["type"] as? String == "token_count",
                   let info = payload["info"] as? [String: Any],
                   let total = totals(info["total_token_usage"]) {
                    context.totals = total
                    foundTotals = true
                }
                if foundModel && foundTotals && foundRoot { break }
            }
            if start == 0 { break }
            // Overlap a few bytes so a small metadata line crossing a chunk
            // boundary is never lost. The next chunk must still move backward.
            end = min(end - 1, start + 16_384)
        }
        codexContext[url.path] = context
    }

    private func totals(_ value: Any?) -> [Int]? {
        guard let record = value as? [String: Any],
              let input = int(record["input_tokens"]), let output = int(record["output_tokens"]) else { return nil }
        return [input, output, int(record["cached_input_tokens"]) ?? 0,
                int(record["cache_write_input_tokens"]) ?? 0, int(record["reasoning_output_tokens"]) ?? 0]
    }

    private func parseCodex(_ line: UnsafeBufferPointer<UInt8>, path: String) -> ParseResult {
        guard Self.codexMarkers.contains(where: { Self.contains(line, $0) }) else { return .skip }
        guard let obj = (try? JSONSerialization.jsonObject(with: Data(line))) as? [String: Any],
              let payload = obj["payload"] as? [String: Any] else { return .malformed }
        let type = obj["type"] as? String ?? ""
        var context = codexContext[path] ?? CodexContext()
        if type == "session_meta" {
            context.sessionId = payload["id"] as? String ?? payload["session_id"] as? String
                ?? URL(fileURLWithPath: path).deletingPathExtension().lastPathComponent
            context.cwd = payload["cwd"] as? String ?? ""
            context.model = payload["model"] as? String ?? context.model
            codexContext[path] = context
            return .skip
        }
        // Only structured model metadata is authoritative; arbitrary tool
        // output or user text containing a "model" field is not.
        if type == "turn_context" || payload["type"] as? String == "turn_context"
            || payload["type"] as? String == "task_started" {
            if let root = payload["root_turn_id"] as? String ?? payload["turn_id"] as? String,
               !root.isEmpty { context.rootTurnID = root }
            if let cwd = payload["cwd"] as? String, !cwd.isEmpty { context.cwd = cwd }
            if let model = payload["model"] as? String, !model.isEmpty { context.model = model }
            codexContext[path] = context
            return .skip
        }
        guard payload["type"] as? String == "token_count",
              let info = payload["info"] as? [String: Any],
              let last = info["last_token_usage"] as? [String: Any] else { return .skip }
        guard let stamp = obj["timestamp"] as? String,
              let date = isoWithMillis.date(from: stamp) ?? isoPlain.date(from: stamp),
              let inputAll = int(last["input_tokens"]), let rawOutput = int(last["output_tokens"]),
              inputAll >= 0, rawOutput >= 0 else { return .malformed }
        let sessionId = context.sessionId.isEmpty ? URL(fileURLWithPath: path).deletingPathExtension().lastPathComponent : context.sessionId
        let cwd = context.cwd.isEmpty ? FileManager.default.homeDirectoryForCurrentUser.path : context.cwd
        let ts = Int(date.timeIntervalSince1970)
        let total = totals(info["total_token_usage"])
        let legacyKey = "c:\(sessionId):\(ts):\(inputAll):\(rawOutput)"
        let key = total.map { "c2:\(sessionId):\(stamp):\($0.map(String.init).joined(separator: ":"))" } ?? legacyKey
        if key != legacyKey { codexCleanupKeys.insert(legacyKey) }
        if let total, total == context.totals {
            // The CLI sometimes emits the same cumulative counter again
            // alongside quota changes. It represents no additional request.
            if let last = context.lastKey, key != last { codexCleanupKeys.insert(key) }
            return .skip
        }
        if let total { context.totals = total }
        context.lastKey = key
        if let model = payload["model"] as? String, !model.isEmpty { context.model = model }
        codexContext[path] = context
        let cached = min(inputAll, max(0, int(last["cached_input_tokens"]) ?? 0))
        let cacheWrite = min(inputAll - cached, max(0, int(last["cache_write_input_tokens"]) ?? 0))
        let reasoning = max(0, int(last["reasoning_output_tokens"]) ?? 0)
        let output = rawOutput + ((info["last_usage_includes_reasoning"] as? Bool) == false ? reasoning : 0)
        guard inputAll + output > 0 else { return .skip }
        return .event(UsageEvent(
            ts: ts, sessionId: sessionId, dedupeKey: key,
            project: projectRoot(for: cwd, folder: ""), cwd: cwd, branch: nil,
            model: context.model.isEmpty ? "codex" : context.model,
            input: max(0, inputAll - cached - cacheWrite), output: output,
            cacheRead: cached, cacheWrite: cacheWrite, ccVersion: nil, rootTurnID: context.rootTurnID))
    }

    private func int(_ any: Any?) -> Int? {
        if let i = any as? Int { return i }
        if let d = any as? Double { return Int(d) }
        return nil
    }

    private static func contains(_ haystack: UnsafeBufferPointer<UInt8>, _ needle: [UInt8]) -> Bool {
        guard haystack.count >= needle.count, let start = haystack.baseAddress, !needle.isEmpty else { return false }
        return needle.withUnsafeBufferPointer { marker in
            guard let bytes = marker.baseAddress else { return false }
            return memmem(start, haystack.count, bytes, marker.count) != nil
        }
    }

    // MARK: Project grouping

    /// Sessions started from subfolders of one repo should read as one project, so
    /// the cwd is walked up to its git root. A folder in one project directory can
    /// hold dozens of distinct cwds, which would otherwise fill the list with
    /// `Sources`, `windows`, `docs` rows. Falls back to the cwd itself.
    private func projectRoot(for cwd: String, folder: String) -> String {
        let key = folder + "\u{0}" + cwd
        if let cached = gitRootCache[key] { return cached }

        var result: String?

        // 1. The git root, when the project is still on disk.
        var dir = URL(fileURLWithPath: cwd)
        for _ in 0..<12 {
            if FileManager.default.fileExists(atPath: dir.appendingPathComponent(".git").path) {
                result = dir.path
                break
            }
            let parent = dir.deletingLastPathComponent()
            if parent.path == dir.path || parent.path == "/" { break }
            dir = parent
        }

        // 2. Otherwise the transcript's directory name, which Claude Code derives
        //    from where the session started by replacing every non-alphanumeric
        //    character with "-". Matching it against the same transform of the cwd
        //    recovers the real prefix without decoding anything, and rescues
        //    deleted projects that would otherwise show up as a deep subfolder.
        if result == nil, !folder.isEmpty, folder.count < cwd.count {
            let normalized = String(cwd.map { $0.isASCII && ($0.isLetter || $0.isNumber) ? $0 : "-" })
            if normalized.hasPrefix(folder) {
                result = String(cwd.prefix(folder.count))
            }
        }

        let resolved = result ?? cwd
        gitRootCache[key] = resolved
        return resolved
    }

    // MARK: Watching

    private func startWatching() {
        var context = FSEventStreamContext(version: 0,
                                           info: Unmanaged.passUnretained(self).toOpaque(),
                                           retain: nil, release: nil, copyDescription: nil)
        // File-level events, so a batch names the transcripts written to
        // rather than only the folders they are in. Paths come back with
        // symlinks resolved — /private/var, not /var — which is also how the
        // enumerator of a full pass reports them, so both key the same cursor.
        let callback: FSEventStreamCallback = { _, info, count, paths, flags, _ in
            guard let info else { return }
            let indexer = Unmanaged<CostIndexer>.fromOpaque(info).takeUnretainedValue()
            let pass: Pass
            if let reported = unsafeBitCast(paths, to: NSArray.self) as? [String] {
                pass = CostIndexer.pass(forEventPaths: Array(reported.prefix(count)),
                                        flags: Array(UnsafeBufferPointer(start: flags, count: count)),
                                        root: indexer.resolvedRoot)
            } else {
                pass = .everything
            }
            if pass != .files([]) { indexer.coalescedScan(pass) }
        }
        let flags = kFSEventStreamCreateFlagNoDefer | kFSEventStreamCreateFlagFileEvents
            | kFSEventStreamCreateFlagUseCFTypes
        guard let s = FSEventStreamCreate(nil, callback, &context,
                                          [root.path] as CFArray,
                                          FSEventStreamEventId(kFSEventStreamEventIdSinceNow),
                                          2.0,   // latency doubles as debounce
                                          FSEventStreamCreateFlags(flags)) else { return }
        FSEventStreamSetDispatchQueue(s, queue)
        FSEventStreamStart(s)
        stream = s
    }

    private func stopWatching() {
        guard let stream else { return }
        FSEventStreamStop(stream)
        FSEventStreamInvalidate(stream)
        FSEventStreamRelease(stream)
        self.stream = nil
    }

    /// FSEvents can fire repeatedly while a session is being written; collapse
    /// bursts into one pass over everything they named.
    private func coalescedScan(_ pass: Pass) {
        queue.async { [weak self] in
            guard let self else { return }
            if let waiting = self.pendingPass {
                self.pendingPass = waiting.merged(with: pass)
                return
            }
            self.pendingPass = pass
            self.queue.asyncAfter(deadline: .now() + 1.5) { [weak self] in
                guard let self, let pass = self.pendingPass else { return }
                self.pendingPass = nil
                self.performScan(pass)
            }
        }
    }
}
