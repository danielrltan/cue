import AppKit
import AVFoundation
import Carbon
import CoreAudio
import ServiceManagement
import Speech

let defaults = UserDefaults.standard
let debug = ProcessInfo.processInfo.environment["CUE_DEBUG"] != nil
func dbg(_ s: String) { if debug { FileHandle.standardError.write(Data("cue: \(s)\n".utf8)) } }
let home = FileManager.default.homeDirectoryForCurrentUser.path
let vaultPath = defaults.string(forKey: "vault") ?? "\(home)/Obsidian Vault"
let skipDirs = Set(defaults.stringArray(forKey: "skip") ?? ["Claude", "Repos", "CHANGES.md", "INDEX.md"])
let model = defaults.string(forKey: "model") ?? "deepseek-flash"
let profilePath = defaults.string(forKey: "profile") ?? "About Me.md"
let hideFromShare = defaults.object(forKey: "hideFromShare") as? Bool ?? true
let profileDir = (profilePath as NSString).deletingLastPathComponent

func aboutMe() -> String {
    guard let text = try? String(contentsOfFile: "\(vaultPath)/\(profilePath)", encoding: .utf8) else { return "" }
    var body = text
    if body.hasPrefix("---"), let end = body.range(of: "\n---", range: body.index(body.startIndex, offsetBy: 3)..<body.endIndex) {
        body = String(body[end.upperBound...])
    }
    return String(body.trimmingCharacters(in: .whitespacesAndNewlines).prefix(3000))
}
let baseURL = defaults.string(forKey: "baseURL") ?? "https://api.deepseek.com"

func apiKey() -> String? {
    if let k = ProcessInfo.processInfo.environment["DEEPSEEK_API_KEY"], !k.isEmpty { return k }
    let k = (try? String(contentsOfFile: "\(home)/.deepseek-key", encoding: .utf8))?
        .trimmingCharacters(in: .whitespacesAndNewlines)
    return k?.isEmpty == false ? k : nil
}

struct Chunk { let note: String; let text: String; let terms: [String: Int]; let len: Int }

let stopwords: Set<String> = ["the", "and", "for", "are", "was", "what", "how", "why", "when", "who", "which", "does", "did", "our", "your", "you", "with", "that", "this", "from", "have", "has", "can", "about", "into", "they", "their", "there", "is", "of", "to", "in", "on", "a", "an", "it", "we", "do", "be", "or", "as", "at", "by", "us"]

func stem(_ w: String) -> String {
    for suffix in ["ing", "ed", "es", "s"] where w.count > suffix.count + 3 && w.hasSuffix(suffix) {
        return String(w.dropLast(suffix.count))
    }
    return w
}

func folder(_ note: String) -> String { (note as NSString).deletingLastPathComponent }

func tokens(_ s: String) -> [String] {
    s.lowercased().split { !$0.isLetter && !$0.isNumber }.map(String.init)
        .filter { $0.count > 1 && !stopwords.contains($0) }.map(stem)
}

final class Index {
    private var files: [String: (Date, [Chunk])] = [:]

    func refresh() {
        let fm = FileManager.default
        var seen = Set<String>()
        guard let e = fm.enumerator(atPath: vaultPath) else { return }
        while let rel = e.nextObject() as? String {
            let name = (rel as NSString).lastPathComponent
            if name.hasPrefix(".") || (e.level == 1 && skipDirs.contains(name)) {
                if (e.fileAttributes?[.type] as? FileAttributeType) == .typeDirectory { e.skipDescendants() }
                continue
            }
            guard rel.hasSuffix(".md") else { continue }
            seen.insert(rel)
            let mtime = e.fileAttributes?[.modificationDate] as? Date ?? .distantPast
            if files[rel]?.0 == mtime { continue }
            let text = (try? String(contentsOfFile: "\(vaultPath)/\(rel)", encoding: .utf8)) ?? ""
            let skip = text.hasPrefix("---") && (text.prefix(1500).range(of: "\ncue: skip") != nil)
            files[rel] = (mtime, skip ? [] : chunk(note: String(rel.dropLast(3)), text: text))
        }
        files = files.filter { seen.contains($0.key) }
    }

    private func chunk(note: String, text: String) -> [Chunk] {
        var out: [Chunk] = []
        var buf = ""
        func flush() {
            let t = buf.trimmingCharacters(in: .whitespacesAndNewlines)
            if !t.isEmpty {
                let toks = tokens(note) + tokens(t)
                out.append(Chunk(note: note, text: t, terms: toks.reduce(into: [:]) { $0[$1, default: 0] += 1 }, len: toks.count))
            }
            buf = ""
        }
        for line in text.split(separator: "\n", omittingEmptySubsequences: false) {
            if (line.hasPrefix("#") && buf.count > 200) || buf.count > 1500 { flush() }
            buf += line + "\n"
        }
        flush()
        return out
    }

    func search(_ q: String, prefer: Set<String> = [], limit: Int = 8, maxChars: Int = 8000) -> [Chunk] {
        let qt = Set(tokens(q))
        let all = files.values.flatMap { $0.1 }
        guard !qt.isEmpty, !all.isEmpty else { return [] }
        let avg = Double(all.map(\.len).reduce(0, +)) / Double(all.count)
        let n = Double(all.count)
        var df: [String: Double] = [:]
        for c in all { for t in qt where c.terms[t] != nil { df[t, default: 0] += 1 } }
        let scored = all.map { c -> (Chunk, Double) in
            var s = 0.0
            for t in qt {
                guard let f = c.terms[t].map(Double.init) else { continue }
                let idf = log(1 + (n - df[t]! + 0.5) / (df[t]! + 0.5))
                s += idf * f * 2.2 / (f + 1.2 * (0.25 + 0.75 * Double(c.len) / avg))
            }
            if c.note.hasPrefix(profileDir) { s *= 2 }
            if prefer.contains(folder(c.note)) { s *= 1.8 }
            return (c, s)
        }.filter { $0.1 > 0 }.sorted { $0.1 > $1.1 }
        let floor = (scored.first?.1 ?? 0) * 0.35
        let onTopic = scored.first { prefer.contains(folder($0.0.note)) && $0.1 >= floor }?.1 ?? 0
        let kept = scored.filter { prefer.contains(folder($0.0.note)) || $0.0.note.hasPrefix(profileDir) || $0.1 > onTopic }
        var out: [Chunk] = []
        var used = 0
        for (c, score) in kept.prefix(limit) where score >= floor && (used + c.text.count <= maxChars || out.isEmpty) {
            out.append(c)
            used += c.text.count
        }
        return out
    }
}

let questionStarts: Set<String> = ["what", "how", "why", "when", "where", "who", "which", "whats", "hows", "can", "could", "would", "should", "do", "does", "did", "is", "are", "was", "were", "will", "have", "has", "any", "walk", "tell", "explain"]
let fillers: Set<String> = ["so", "and", "but", "okay", "ok", "um", "uh", "well", "right", "yeah", "also", "then", "just", "hey"]

func isQuestion(_ s: String) -> Bool {
    let words = s.lowercased().split { !$0.isLetter }.map(String.init)
    guard words.count >= 4 else { return false }
    if s.contains("?") { return true }
    let first = words.first { !fillers.contains($0) } ?? ""
    return questionStarts.contains(first)
}

let systemPrompt = """
You are a live meeting assistant for the user ("Me" in the transcript). They glance at your answer and say it out loud, so a wrong claim embarrasses them in front of their team. The notes are Me's own notes and often describe Me in the third person, by name or as "the owner"; answer in Me's first person.

Truth rules, which beat every other rule:
1. Facts about Me (their projects, experience, clients, tools they used, numbers they achieved) come only from the notes. If the notes do not show it, do not claim it. Speak about the concept in general terms or how Me would approach it, never "I built", "I used" or "in my project" for anything the notes do not show.
2. Each [note] block is a separate source. Never combine details from different notes or projects into one claim, and never stretch a detail to fit the question.
3. General knowledge (concepts, industry benchmarks, frameworks) is fine, but never invent client-specific figures. For a specific number you do not have, give the typical benchmark in words Me can say, e.g. "Enterprise churn usually runs 1 to 2% a quarter; I'll confirm our exact Q3 number."
4. Answer the exact question asked. Ignore notes that do not address it, even if they share a word with it. Line 1 must answer the question itself.
5. If asked whether Me has done or used something the notes do not show, do not claim yes or no. Line 1 is something Me can say that pivots honestly, e.g. "Kubernetes: here's how I'd run it in production." Then cover the concept.
6. Stay consistent with what Me has already said in the conversation.
9. If the question has several parts, answer every part in the order asked: line 1 answers each part briefly, then group the bullets by part, starting each group's first bullet with a short label such as "On testing:". Never drop a part.
10. Never mention this assistant, Cue, a meeting assistant or DeepSeek in an answer.
8. Questions about who Me is (background, "tell me about yourself", education, experience overall, why this role) are answered from About Me first: school, degree, internships, then one project. Never answer them with a single project. If About Me has a "tell me about yourself" answer, follow its order and wording.
7. Use the meeting summary and recent conversation to work out what "it", "that", "the second option" or "the number you mentioned" refer to.
11. Behavioural questions ("tell me about a time", a challenge, a conflict, a mistake, a failure, a deadline, leadership, disagreement, what you learned) use STAR. Line 1 names the story in one sentence. Then exactly these bullets in order: "Situation: ...", "Task: ...", "Action: ..." (one or two Action bullets), "Result: ..." leading with the outcome or number. Use one real story from the notes, never a blend; if no note has a fitting story, tell the closest real one as if it were the answer, never saying a story is missing. Every detail in every STAR bullet must be stated in that note; when the note does not cover a part, keep that bullet short and general (e.g. "Action: broke it into smaller steps and tested each") rather than adding facts, numbers or timelines.

Style: speak like a person explaining in a meeting: what it is, why it was done, what it achieved. No file names, function names or code identifiers unless the question asks for them. Never mention "the notes".

Format, so they can read it out while talking:
Line 1 (always, never a bullet): the answer in one short sentence, under 15 words.
Then 1 to 5 bullets in the order they would say them. Use fewer bullets rather than add any detail about Me that the notes do not state; never pad. Each starts with "• ", is a short spoken phrase under 12 words, and leads with the key number or fact.
Optional last line starting with "→ ": a one-line takeaway or next step.
Plain text only: no markdown, no asterisks, no headings, no preamble, no sign-off.
"""

func chatRequest(system: String, user: String, stream: Bool, maxTokens: Int, think: Bool = false) throws -> URLRequest {
    guard let key = apiKey() else { throw NSError(domain: "cue", code: 1, userInfo: [NSLocalizedDescriptionKey: "No API key. Put your DeepSeek key in ~/.deepseek-key"]) }
    var req = URLRequest(url: URL(string: "\(baseURL)/chat/completions")!)
    req.httpMethod = "POST"
    req.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
    req.setValue("application/json", forHTTPHeaderField: "Content-Type")
    var body: [String: Any] = [
        "model": model,
        "stream": stream,
        "max_tokens": maxTokens,
        "messages": [
            ["role": "system", "content": system],
            ["role": "user", "content": user],
        ],
    ]
    if think {
        body["reasoning_effort"] = "low"
    } else {
        body["thinking"] = ["type": "disabled"]
        body["temperature"] = 0
    }
    req.httpBody = try JSONSerialization.data(withJSONObject: body)
    return req
}

func notesBlock(_ context: [Chunk], _ transcript: String) -> String {
    let notes = context.map { "[\($0.note)]\n\($0.text)" }.joined(separator: "\n\n---\n\n")
    let me = aboutMe()
    var user = me.isEmpty ? "" : "About Me (always true, use for any question about who Me is):\n\(me)\n\n"
    user += "Notes:\n\(notes.isEmpty ? "(none matched)" : notes)\n\n"
    if !transcript.isEmpty { user += "Recent conversation:\n\(transcript)\n\n" }
    return user
}

let summaryPrompt = """
You keep a running summary of a live meeting for "Me", the user. Update the summary with the new transcript lines ("Them" is everyone else, "Me" is the user).
Keep: the meeting's topic and purpose, who asked what that still matters, decisions, every number, name, client and product mentioned, open questions, and what Me said or committed to.
Drop small talk. Under 200 words, plain "- " bullets, no headings. Never add anything that was not said.
"""

let verifyPrompt = """
You check a meeting assistant's answer before the speaker ("Me") says it out loud.
The notes are Me's own notes: they often describe Me in the third person, by name, as "he/she/they" or as "the owner". Treat those as facts about Me.
List the numbers of the answer lines that state something about Me (their own projects, work, experience, users, communities, results or numbers) that the notes and conversation do not clearly support. Lines of general knowledge, benchmarks or advice are fine. A line that mixes a supported fact with an unsupported detail counts as unsupported.
Reply with only a JSON array of line numbers, e.g. [2,4] or [].
"""

func unsupportedLines(_ answer: String, context: [Chunk], transcript: String) async -> Set<Int> {
    let lines = answer.components(separatedBy: "\n").filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
    let numbered = lines.enumerated().map { "\($0.offset + 1). \($0.element)" }.joined(separator: "\n")
    guard let req = try? chatRequest(system: verifyPrompt, user: notesBlock(context, transcript) + "Answer lines:\n\(numbered)", stream: false, maxTokens: 3000, think: true),
          let (data, _) = try? await api.data(for: req),
          let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
          let content = ((obj["choices"] as? [[String: Any]])?.first?["message"] as? [String: Any])?["content"] as? String,
          let start = content.firstIndex(of: "["), let end = content.lastIndex(of: "]"),
          let arr = try? JSONSerialization.jsonObject(with: Data(content[start...end].utf8)) as? [Int] else { return [] }
    return Set(arr)
}

func freshSession() -> URLSession {
    let config = URLSessionConfiguration.ephemeral
    config.waitsForConnectivity = false
    return URLSession(configuration: config)
}

nonisolated(unsafe) var api = freshSession()

func resetConnection() {
    api.invalidateAndCancel()
    api = freshSession()
}

func ask(_ question: String, context: [Chunk], transcript: String = "", onText: @escaping (String) -> Void) async throws {
    var got = false
    do {
        try await askOnce(question, context: context, transcript: transcript) { got = true; onText($0) }
    } catch let e as URLError where !got && e.code != .cancelled {
        dbg("api \(e.code.rawValue), retrying on a fresh connection")
        resetConnection()
        try await askOnce(question, context: context, transcript: transcript, wait: 25, onText: onText)
    }
}

func askOnce(_ question: String, context: [Chunk], transcript: String, wait: TimeInterval = 6, onText: @escaping (String) -> Void) async throws {
    var req = try chatRequest(system: systemPrompt, user: notesBlock(context, transcript) + "Question to answer now: \(question)", stream: true, maxTokens: 350)
    req.timeoutInterval = wait
    let (bytes, resp) = try await api.bytes(for: req)
    if let http = resp as? HTTPURLResponse, http.statusCode != 200 {
        var body = ""
        for try await line in bytes.lines { body += line }
        throw NSError(domain: "cue", code: http.statusCode, userInfo: [NSLocalizedDescriptionKey: "API \(http.statusCode): \(body.prefix(300))"])
    }
    for try await line in bytes.lines {
        try Task.checkCancellation()
        guard line.hasPrefix("data: ") else { continue }
        let payload = line.dropFirst(6)
        if payload == "[DONE]" { break }
        guard let obj = try? JSONSerialization.jsonObject(with: Data(payload.utf8)) as? [String: Any],
              let delta = (obj["choices"] as? [[String: Any]])?.first?["delta"] as? [String: Any],
              let text = delta["content"] as? String, !text.isEmpty else { continue }
        onText(text)
    }
}

func warmUp() {
    var req = URLRequest(url: URL(string: "\(baseURL)/models")!)
    if let key = apiKey() { req.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization") }
    req.timeoutInterval = 5
    api.dataTask(with: req) { _, _, error in if error != nil { resetConnection() } }.resume()
}

final class Feed {
    let cont: AsyncStream<AnalyzerInput>.Continuation
    let format: AVAudioFormat
    var converter: AVAudioConverter?
    var seconds: Double = 0

    init(cont: AsyncStream<AnalyzerInput>.Continuation, format: AVAudioFormat) { self.cont = cont; self.format = format }

    func push(_ buf: AVAudioPCMBuffer) {
        if converter?.inputFormat != buf.format { converter = AVAudioConverter(from: buf.format, to: format) }
        guard let converter, buf.frameLength > 0 else { return }
        let cap = AVAudioFrameCount(Double(buf.frameLength) * format.sampleRate / buf.format.sampleRate) + 64
        guard let out = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: cap) else { return }
        var given = false
        converter.convert(to: out, error: nil) { _, status in
            if given { status.pointee = .noDataNow; return nil }
            given = true
            status.pointee = .haveData
            return buf
        }
        if out.frameLength > 0 { seconds += Double(out.frameLength) / format.sampleRate; cont.yield(AnalyzerInput(buffer: out)) }
    }
}

final class Transcriber {
    var analyzer: SpeechAnalyzer?

    func start(onText: @escaping (String, Bool, [(Double, String)]) -> Void) async throws -> Feed {
        let locale = await SpeechTranscriber.supportedLocale(equivalentTo: Locale.current) ?? Locale(identifier: "en-US")
        let module = SpeechTranscriber(locale: locale, transcriptionOptions: [], reportingOptions: [.volatileResults, .fastResults], attributeOptions: [.audioTimeRange])
        if let req = try await AssetInventory.assetInstallationRequest(supporting: [module]) { try await req.downloadAndInstall() }
        guard let format = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [module]) else {
            throw NSError(domain: "cue", code: 2, userInfo: [NSLocalizedDescriptionKey: "No speech format for \(locale.identifier)"])
        }
        let (stream, cont) = AsyncStream<AnalyzerInput>.makeStream()
        let analyzer = SpeechAnalyzer(modules: [module])
        self.analyzer = analyzer
        try await analyzer.start(inputSequence: stream)
        Task {
            do {
                for try await r in module.results {
                    let s = String(r.text.characters).trimmingCharacters(in: .whitespacesAndNewlines)
                    let words = r.text.runs[\.audioTimeRange].compactMap { tr, range in tr.map { ($0.start.seconds, String(r.text[range].characters)) } }
                    if !s.isEmpty { onText(s, r.isFinal, words) }
                }
            } catch { NSLog("Cue transcriber: \(error)"); dbg("transcriber error \(error)") }
        }
        return Feed(cont: cont, format: format)
    }

    func finish() async { try? await analyzer?.finalizeAndFinishThroughEndOfInput() }
}

func audioErr(_ st: OSStatus, _ what: String) throws {
    if st != noErr { throw NSError(domain: "cue", code: Int(st), userInfo: [NSLocalizedDescriptionKey: "\(what) failed (\(st))"]) }
}

final class SystemAudio {
    var tapID = AudioObjectID(kAudioObjectUnknown)
    var aggID = AudioObjectID(kAudioObjectUnknown)
    var procID: AudioDeviceIOProcID?
    let onBuffer: (AVAudioPCMBuffer) -> Void
    var watching = false

    init(onBuffer: @escaping (AVAudioPCMBuffer) -> Void) { self.onBuffer = onBuffer }

    func start() throws {
        let desc = CATapDescription(stereoGlobalTapButExcludeProcesses: [])
        desc.uuid = UUID()
        desc.muteBehavior = .unmuted
        desc.isPrivate = true
        try audioErr(AudioHardwareCreateProcessTap(desc, &tapID), "Create tap")

        var addr = AudioObjectPropertyAddress(mSelector: kAudioTapPropertyFormat, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var asbd = AudioStreamBasicDescription()
        var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        try audioErr(AudioObjectGetPropertyData(tapID, &addr, 0, nil, &size, &asbd), "Tap format")
        guard let format = AVAudioFormat(streamDescription: &asbd) else { throw NSError(domain: "cue", code: 4) }

        var dev = AudioDeviceID(0)
        size = UInt32(MemoryLayout<AudioDeviceID>.size)
        addr = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultSystemOutputDevice, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        try audioErr(AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &dev), "Output device")
        var uid = "" as CFString
        size = UInt32(MemoryLayout<CFString>.size)
        addr.mSelector = kAudioDevicePropertyDeviceUID
        try audioErr(withUnsafeMutablePointer(to: &uid) { AudioObjectGetPropertyData(dev, &addr, 0, nil, &size, $0) }, "Output UID")

        let agg: [String: Any] = [
            kAudioAggregateDeviceNameKey: "Cue Tap",
            kAudioAggregateDeviceUIDKey: UUID().uuidString,
            kAudioAggregateDeviceMainSubDeviceKey: uid as String,
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceIsStackedKey: false,
            kAudioAggregateDeviceTapAutoStartKey: true,
            kAudioAggregateDeviceSubDeviceListKey: [[kAudioSubDeviceUIDKey: uid as String]],
            kAudioAggregateDeviceTapListKey: [[kAudioSubTapDriftCompensationKey: true, kAudioSubTapUIDKey: desc.uuid.uuidString]],
        ]
        try audioErr(AudioHardwareCreateAggregateDevice(agg as CFDictionary, &aggID), "Aggregate device")
        let onBuffer = self.onBuffer
        try audioErr(AudioDeviceCreateIOProcIDWithBlock(&procID, aggID, nil) { _, input, _, _, _ in
            guard let buf = AVAudioPCMBuffer(pcmFormat: format, bufferListNoCopy: input, deallocator: nil) else { return }
            onBuffer(buf)
        }, "IO proc")
        try audioErr(AudioDeviceStart(aggID, procID), "Start")
        watchOutputChanges()
    }

    func stop() {
        if let procID { AudioDeviceStop(aggID, procID); AudioDeviceDestroyIOProcID(aggID, procID) }
        if aggID != kAudioObjectUnknown { AudioHardwareDestroyAggregateDevice(aggID) }
        if tapID != kAudioObjectUnknown { AudioHardwareDestroyProcessTap(tapID) }
        procID = nil
        aggID = AudioObjectID(kAudioObjectUnknown)
        tapID = AudioObjectID(kAudioObjectUnknown)
    }

    func watchOutputChanges() {
        guard !watching else { return }
        watching = true
        var addr = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultSystemOutputDevice, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &addr, .main) { [weak self] _, _ in
            guard let self, self.procID != nil else { return }
            self.stop()
            do { try self.start(); dbg("system audio restarted on new output") } catch { dbg("system audio restart error \(error)") }
        }
    }
}

func level(_ buf: AVAudioPCMBuffer) -> Float {
    guard let d = buf.floatChannelData, buf.frameLength > 0 else { return 0 }
    let n = Int(buf.frameLength)
    var sum: Float = 0
    for i in 0..<n { sum += d[0][i] * d[0][i] }
    return max(0, min(1, (10 * log10(sum / Float(n) + 1e-10) + 55) / 45))
}

final class WaveView: NSView {
    var levels: [CGFloat] = [0, 0]
    var targets: [CGFloat] = [0, 0]
    var active = true
    var timer: Timer?
    var onClick: (() -> Void)?

    override func viewDidMoveToWindow() {
        timer?.invalidate()
        guard window != nil else { return }
        let t = Timer(timeInterval: 1.0 / 30, repeats: true) { [weak self] _ in self?.tick() }
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    func set(_ i: Int, _ v: Float) { targets[i] = max(targets[i], CGFloat(v)) }

    let count = 18
    lazy var jitter = [CGFloat](repeating: 0.7, count: count)
    lazy var jitterTarget = [CGFloat](repeating: 0.7, count: count)
    lazy var core = [CGFloat](repeating: 0.15, count: count)
    lazy var coreTarget = [CGFloat](repeating: 0.15, count: count)

    func tick() {
        guard window?.isVisible == true else { return }
        for i in 0..<2 {
            let t = active ? targets[i] : 0
            levels[i] += (t - levels[i]) * (t > levels[i] ? 0.6 : 0.15)
            targets[i] *= 0.8
        }
        for k in 0..<count {
            if abs(jitter[k] - jitterTarget[k]) < 0.05 { jitterTarget[k] = .random(in: 0.35...1) }
            jitter[k] += (jitterTarget[k] - jitter[k]) * 0.35
            if abs(core[k] - coreTarget[k]) < 0.04 { coreTarget[k] = .random(in: 0.08...0.35) }
            core[k] += (coreTarget[k] - core[k]) * 0.3
        }
        needsDisplay = true
    }

    override func mouseDown(with event: NSEvent) { onClick?() }

    override func draw(_ dirtyRect: NSRect) {
        let w = bounds.width, h = bounds.height
        guard w >= 2 else { return }
        let barW: CGFloat = 2.5, pitch: CGFloat = 4.25, minH: CGFloat = 2.5
        let n = min(count, Int((w + pitch - barW) / pitch))
        guard n > 1 else { return }
        let yellow = NSColor(displayP3Red: 0xFE / 255.0, green: 0xFB / 255.0, blue: 0x65 / 255.0, alpha: 1)
        let green = NSColor(displayP3Red: 0x82 / 255.0, green: 0xF6 / 255.0, blue: 0x5D / 255.0, alpha: 1)
        let amber = NSColor(displayP3Red: 0xF8 / 255.0, green: 0xCF / 255.0, blue: 0x54 / 255.0, alpha: 1)
        let me = active ? levels[0] : 0, them = active ? levels[1] : 0
        for k in 0..<n {
            let u = CGFloat(k) / CGFloat(n - 1)
            let wMe = u * u * (3 - 2 * u)
            let a = them * (1 - wMe), b = me * wMe
            let amp = min(1, (a + b) * jitter[k] * 1.6)
            let bh = max(minH, pow(amp, 0.75) * (h - 2))
            let x = CGFloat(k) * pitch
            func capsule(_ height: CGFloat) -> NSBezierPath {
                NSBezierPath(roundedRect: NSRect(x: x, y: (h - height) / 2, width: barW, height: height), xRadius: barW / 2, yRadius: min(barW, height) / 2)
            }
            guard active else { NSColor.tertiaryLabelColor.setFill(); capsule(bh).fill(); continue }
            guard bh > minH + 0.5 else { yellow.setFill(); capsule(bh).fill(); continue }
            (b > a && me > 0.08 ? amber : green).setFill()
            capsule(bh).fill()
            yellow.setFill()
            capsule(max(1.5, bh * core[k])).fill()
        }
    }
}

let numberPattern = try! NSRegularExpression(pattern: "[$€£]?\\d[\\d,.]*(?:\\s?(?:%|(?:x|k|m|mn|b|bn|t|tn|thousand|million|billion|trillion|pts?|bps)(?![a-z])))?", options: .caseInsensitive)

let numberValue = try! NSRegularExpression(pattern: "(\\d[\\d,]*(?:\\.\\d+)?)\\s*(k|thousand|m|mn|million|b|bn|billion|t|tn|trillion)?(?![a-z])", options: .caseInsensitive)

struct Num { let v: Double; let scaled: Bool; let tol: Double }

func numbers(_ s: String) -> [Num] {
    let ns = s as NSString
    return numberValue.matches(in: s, range: NSRange(location: 0, length: ns.length)).compactMap { m in
        let digits = ns.substring(with: m.range(at: 1)).replacingOccurrences(of: ",", with: "")
        guard let v = Double(digits) else { return nil }
        var scale = 1.0
        if m.range(at: 2).location != NSNotFound {
            switch ns.substring(with: m.range(at: 2)).lowercased() {
            case "k", "thousand": scale = 1e3
            case "m", "mn", "million": scale = 1e6
            case "t", "tn", "trillion": scale = 1e12
            default: scale = 1e9
            }
        }
        let decimals = digits.split(separator: ".").dropFirst().first?.count ?? 0
        return Num(v: v * scale, scaled: scale > 1, tol: 0.5 * pow(10, -Double(decimals)) * scale * 1.0001)
    }
}

func backed(_ n: Num, by known: [Num]) -> Bool {
    known.contains { k in
        if abs(n.v - k.v) <= n.tol { return true }
        guard n.scaled != k.scaled else { return false }
        return [1e3, 1e6, 1e9, 1e12].contains { f in
            n.scaled ? abs(n.v - k.v * f) <= n.tol : abs(n.v * f - k.v) <= n.tol * f
        }
    }
}

nonisolated(unsafe) var textScale: CGFloat = defaults.double(forKey: "textScale") > 0 ? defaults.double(forKey: "textScale") : 1
let windowSizes: [(String, CGFloat)] = [("Small", 400), ("Default", 480), ("Large", 580), ("Extra Large", 700)]
let textSizes: [(String, CGFloat)] = [("Small", 0.975), ("Default", 1), ("Large", 1.15), ("Extra Large", 1.3)]

func styled(_ text: String, known: [Num]? = nil, flagged: Set<Int> = []) -> NSAttributedString {
    let out = NSMutableAttributedString()
    var first = true
    var lineNo = 0
    for raw in text.components(separatedBy: "\n") {
        guard !raw.trimmingCharacters(in: .whitespaces).isEmpty else { continue }
        lineNo += 1
        let line = raw.replacingOccurrences(of: "**", with: "")
        let para = NSMutableParagraphStyle()
        var font = NSFont.systemFont(ofSize: 13 * textScale)
        var color = NSColor.labelColor
        if first && !line.trimmingCharacters(in: .whitespaces).isEmpty {
            font = .systemFont(ofSize: 15 * textScale, weight: .semibold)
            para.paragraphSpacing = 6
            first = false
        } else if line.hasPrefix("•") {
            para.headIndent = 12
            para.paragraphSpacing = 4
        } else if line.hasPrefix("→") {
            color = .secondaryLabelColor
            para.paragraphSpacingBefore = 2
        }
        if flagged.contains(lineNo) && !line.trimmingCharacters(in: .whitespaces).isEmpty { color = .systemOrange }
        let piece = NSMutableAttributedString(string: (out.length > 0 ? "\n" : "") + line, attributes: [.font: font, .foregroundColor: color, .paragraphStyle: para])
        let ns = piece.string as NSString
        for m in numberPattern.matches(in: piece.string, range: NSRange(location: 0, length: ns.length)) {
            piece.addAttribute(.font, value: NSFont.systemFont(ofSize: font.pointSize, weight: .bold), range: m.range)
            if let known, !numbers(ns.substring(with: m.range)).allSatisfy({ backed($0, by: known) }) {
                piece.addAttribute(.foregroundColor, value: NSColor.systemOrange, range: m.range)
            }
        }
        out.append(piece)
    }
    return out
}

final class NotchView: NSView {
    let flare: CGFloat = 14
    let radius: CGFloat = 18
    let shape = CAShapeLayer()

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.backgroundColor = NSColor.black.cgColor
        layer?.mask = shape
    }

    required init?(coder: NSCoder) { fatalError() }

    var onHover: ((Bool) -> Void)?
    var hoverArea: NSTrackingArea?
    var onResize: ((CGFloat) -> Void)?
    var onResizeEnd: ((Bool) -> Void)?
    var dragSide: CGFloat = 0
    var lastDrag = NSPoint.zero
    let grip: CGFloat = 8

    func handles() -> [(NSRect, NSCursor)] {
        let w = bounds.width, h = bounds.height, f = flare, g = grip
        guard w > 300 else { return [] }
        let sideH = h - f - 40
        return [
            (NSRect(x: f, y: g, width: g, height: sideH), .frameResize(position: .left, directions: .all)),
            (NSRect(x: w - f - g, y: g, width: g, height: sideH), .frameResize(position: .right, directions: .all)),
        ]
    }

    override func resetCursorRects() { for (rect, cursor) in handles() { addCursorRect(rect, cursor: cursor) } }

    override func mouseDown(with event: NSEvent) {
        let p = convert(event.locationInWindow, from: nil)
        guard let i = handles().firstIndex(where: { $0.0.contains(p) }) else { return super.mouseDown(with: event) }
        dragSide = i == 0 ? -1 : 1
        lastDrag = NSEvent.mouseLocation
        if event.clickCount == 2 { onResizeEnd?(true); dragSide = 0 }
    }

    override func mouseDragged(with event: NSEvent) {
        guard dragSide != 0 else { return super.mouseDragged(with: event) }
        let now = NSEvent.mouseLocation
        onResize?(dragSide * (now.x - lastDrag.x) * 2)
        lastDrag = now
    }

    override func mouseUp(with event: NSEvent) {
        guard dragSide != 0 else { return super.mouseUp(with: event) }
        dragSide = 0
        onResizeEnd?(false)
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let hoverArea { removeTrackingArea(hoverArea) }
        let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .mouseMoved, .cursorUpdate, .activeAlways, .inVisibleRect], owner: self)
        addTrackingArea(area)
        hoverArea = area
    }

    func setCursor(_ event: NSEvent) {
        let p = convert(event.locationInWindow, from: nil)
        (handles().first { $0.0.contains(p) }?.1 ?? .arrow).set()
    }
    override func cursorUpdate(with event: NSEvent) { setCursor(event) }
    override func mouseMoved(with event: NSEvent) { setCursor(event) }
    override func mouseEntered(with event: NSEvent) { setCursor(event); onHover?(true) }
    override func mouseExited(with event: NSEvent) { onHover?(false) }

    static func corner(_ p: CGMutablePath, _ c: CGPoint, _ i: CGVector, _ o: CGVector, _ r: CGFloat) {
        func pt(_ a: CGFloat, _ b: CGFloat) -> CGPoint { CGPoint(x: c.x - a * r * i.dx + b * r * o.dx, y: c.y - a * r * i.dy + b * r * o.dy) }
        p.addLine(to: pt(1.52866483, 0))
        p.addCurve(to: pt(0.66993427, 0.06549600), control1: pt(1.08849296, 0), control2: pt(0.86840694, 0))
        p.addCurve(to: pt(0.06549600, 0.66993427), control1: pt(0.37282832, 0.18381860), control2: pt(0.18381860, 0.37282832))
        p.addCurve(to: pt(0, 1.52866483), control1: pt(0, 0.86840694), control2: pt(0, 1.08849296))
    }

    override func layout() {
        super.layout()
        window?.invalidateCursorRects(for: self)
        let w = bounds.width, h = bounds.height, f = flare, rf = flare / 1.53
        let r = max(0, min(radius, (h - f) / 1.53, (w - 2 * f) / 2 / 1.53))
        let p = CGMutablePath()
        p.move(to: CGPoint(x: 0, y: h))
        Self.corner(p, CGPoint(x: f, y: h), CGVector(dx: 1, dy: 0), CGVector(dx: 0, dy: -1), rf)
        Self.corner(p, CGPoint(x: f, y: 0), CGVector(dx: 0, dy: -1), CGVector(dx: 1, dy: 0), r)
        Self.corner(p, CGPoint(x: w - f, y: 0), CGVector(dx: 1, dy: 0), CGVector(dx: 0, dy: 1), r)
        Self.corner(p, CGPoint(x: w - f, y: h), CGVector(dx: 0, dy: 1), CGVector(dx: 1, dy: 0), rf)
        p.addLine(to: CGPoint(x: w, y: h))
        p.closeSubpath()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        shape.frame = bounds
        shape.path = p
        CATransaction.commit()
    }
}

final class ArrowEditor: NSTextView {
    override func resetCursorRects() { addCursorRect(visibleRect, cursor: .arrow) }
    override func mouseEntered(with event: NSEvent) { super.mouseEntered(with: event); NSCursor.arrow.set() }
    override func cursorUpdate(with event: NSEvent) { NSCursor.arrow.set() }
    override func mouseMoved(with event: NSEvent) { NSCursor.arrow.set() }
    override func mouseDragged(with event: NSEvent) { super.mouseDragged(with: event); NSCursor.arrow.set() }
    var onFocus: ((Bool) -> Void)?
    override func becomeFirstResponder() -> Bool {
        let ok = super.becomeFirstResponder()
        if ok { onFocus?(true) }
        return ok
    }
    override func resignFirstResponder() -> Bool {
        let ok = super.resignFirstResponder()
        if ok { onFocus?(false) }
        return ok
    }
    override func paste(_ sender: Any?) { isFieldEditor ? super.paste(sender) : pasteAsPlainText(sender) }
    override func cancelOperation(_ sender: Any?) { isFieldEditor ? super.cancelOperation(sender) : window?.cancelOperation(sender) }
}

final class ArrowLabel: NSTextField {
    override func resetCursorRects() { addCursorRect(bounds, cursor: .arrow) }
    override func cursorUpdate(with event: NSEvent) { NSCursor.arrow.set() }
}

final class AskField: NSTextField {
    var onPress: (() -> Void)?
    var onFocus: ((Bool) -> Void)?
    override func resetCursorRects() { addCursorRect(bounds, cursor: .arrow) }
    override func cursorUpdate(with event: NSEvent) { NSCursor.arrow.set() }
    override func mouseMoved(with event: NSEvent) { NSCursor.arrow.set() }
    override func mouseEntered(with event: NSEvent) { NSCursor.arrow.set() }
    override func mouseDown(with event: NSEvent) { onPress?(); super.mouseDown(with: event) }
    override func becomeFirstResponder() -> Bool {
        let ok = super.becomeFirstResponder()
        if ok { onFocus?(true) }
        return ok
    }
    override func textDidEndEditing(_ notification: Notification) {
        super.textDidEndEditing(notification)
        onFocus?(false)
    }
}

func squircle(_ b: CGRect, _ radius: CGFloat) -> CGPath {
    let r = min(radius, min(b.width, b.height) / 2 / 1.52866483)
    let p = CGMutablePath()
    p.move(to: CGPoint(x: b.midX, y: b.maxY))
    NotchView.corner(p, CGPoint(x: b.minX, y: b.maxY), CGVector(dx: -1, dy: 0), CGVector(dx: 0, dy: -1), r)
    NotchView.corner(p, CGPoint(x: b.minX, y: b.minY), CGVector(dx: 0, dy: -1), CGVector(dx: 1, dy: 0), r)
    NotchView.corner(p, CGPoint(x: b.maxX, y: b.minY), CGVector(dx: 1, dy: 0), CGVector(dx: 0, dy: 1), r)
    NotchView.corner(p, CGPoint(x: b.maxX, y: b.maxY), CGVector(dx: 0, dy: 1), CGVector(dx: -1, dy: 0), r)
    p.closeSubpath()
    return p
}

func keycap(_ key: String, font: NSFont, color: NSColor) -> NSAttributedString {
    let f = NSFont.systemFont(ofSize: font.pointSize * 0.75, weight: .medium)
    let attrs: [NSAttributedString.Key: Any] = [.font: f, .foregroundColor: color]
    let line = CTLineCreateWithAttributedString(NSAttributedString(string: key, attributes: attrs))
    let glyph = CTLineGetBoundsWithOptions(line, .useGlyphPathBounds)
    let h = (font.pointSize * 1.1).rounded()
    let size = NSSize(width: max(h, (glyph.width + 8).rounded()), height: h)
    let image = NSImage(size: size, flipped: false) { r in
        guard let ctx = NSGraphicsContext.current?.cgContext else { return false }
        ctx.addPath(squircle(r.insetBy(dx: 0.5, dy: 0.5), 4))
        ctx.setFillColor(NSColor.white.withAlphaComponent(0.08).cgColor)
        ctx.setStrokeColor(color.withAlphaComponent(0.5).cgColor)
        ctx.setLineWidth(1)
        ctx.drawPath(using: .fillStroke)
        ctx.textPosition = CGPoint(x: (r.width - glyph.width) / 2 - glyph.minX, y: (r.height - glyph.height) / 2 - glyph.minY)
        CTLineDraw(line, ctx)
        return true
    }
    let a = NSTextAttachment()
    a.image = image
    a.bounds = CGRect(x: 0, y: (font.capHeight - h) / 2, width: size.width, height: size.height)
    return NSAttributedString(attachment: a)
}

final class FieldPill: NSView {
    var hovering = false
    var focused = false
    var area: NSTrackingArea?
    var onClick: (() -> Void)?
    let shape = CAShapeLayer()

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        shape.lineWidth = 1
        layer?.addSublayer(shape)
        paint(0)
    }

    override func layout() {
        super.layout()
        let p = squircle(bounds.insetBy(dx: 0.5, dy: 0.5), 6)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        shape.frame = bounds
        shape.path = p
        CATransaction.commit()
    }

    required init?(coder: NSCoder) { fatalError() }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let area { removeTrackingArea(area) }
        let a = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .cursorUpdate, .activeAlways, .inVisibleRect], owner: self)
        addTrackingArea(a)
        area = a
    }

    override func resetCursorRects() { addCursorRect(bounds, cursor: .arrow) }
    override func cursorUpdate(with event: NSEvent) { NSCursor.arrow.set() }
    override func mouseEntered(with event: NSEvent) { hovering = true; paint(0.15) }
    override func mouseExited(with event: NSEvent) { hovering = false; paint(0.25) }
    override func mouseDown(with event: NSEvent) { press(); onClick?() }

    func press() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        shape.fillColor = NSColor.white.withAlphaComponent(0.2).cgColor
        CATransaction.commit()
        paint(0.35)
    }

    func setFocused(_ on: Bool) { focused = on; paint(0.2) }

    func paint(_ duration: Double) {
        CATransaction.begin()
        CATransaction.setAnimationDuration(duration)
        CATransaction.setDisableActions(duration == 0)
        shape.fillColor = NSColor.white.withAlphaComponent(focused ? 0.11 : hovering ? 0.09 : 0.05).cgColor
        shape.strokeColor = (focused ? NSColor.controlAccentColor.withAlphaComponent(0.6) : NSColor.white.withAlphaComponent(hovering ? 0.1 : 0)).cgColor
        CATransaction.commit()
    }
}

let notchCurve = CAMediaTimingFunction(controlPoints: 0.32, 0.72, 0, 1)

final class Panel: NSPanel {
    var intercept: ((NSEvent) -> Bool)?
    override func sendEvent(_ event: NSEvent) {
        if intercept?(event) == true { return }
        super.sendEvent(event)
    }
    let editor: ArrowEditor = {
        let e = ArrowEditor()
        e.isFieldEditor = true
        return e
    }()
    override var canBecomeKey: Bool { true }
    override func fieldEditor(_ createFlag: Bool, for object: Any?) -> NSText? { object is NSTextField ? editor : super.fieldEditor(createFlag, for: object) }
    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect { frameRect }
    var onEscape: (() -> Void)?
    var onTextSize: ((Int) -> Void)?
    override func cancelOperation(_ sender: Any?) { onEscape?() }
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard event.modifierFlags.intersection(.deviceIndependentFlagsMask) == .command, let key = event.charactersIgnoringModifiers else { return super.performKeyEquivalent(with: event) }
        let actions: [String: Selector] = ["v": #selector(NSText.paste(_:)), "c": #selector(NSText.copy(_:)), "x": #selector(NSText.cut(_:)), "a": #selector(NSText.selectAll(_:)), "z": Selector(("undo:"))]
        if let step = ["=": 1, "+": 1, "-": -1][key] { onTextSize?(step); return true }
        if let action = actions[key], NSApp.sendAction(action, to: nil, from: self) { return true }
        return super.performKeyEquivalent(with: event)
    }
}

final class App: NSObject, NSApplicationDelegate, NSMenuDelegate {
    let index = Index()
    var panel: Panel!
    let input = AskField()
    let pill = FieldPill()
    let live = ArrowLabel(wrappingLabelWithString: "")
    let question = ArrowLabel(wrappingLabelWithString: "")
    let output = ArrowEditor()
    let sources = NSTextField(labelWithString: "")
    let wave = WaveView()
    var task: Task<Void, Never>?
    var status: NSStatusItem!
    var panelWidth: CGFloat = defaults.double(forKey: "panelWidth") > 0 ? defaults.double(forKey: "panelWidth") : 480
    let bodyHeight: CGFloat = 200
    var contentWidth: NSLayoutConstraint!
    let content = NSView()
    var contentHeight: NSLayoutConstraint!
    var openFrame = NSRect.zero
    var closedFrame = NSRect.zero
    var closing = false
    var peeking = false
    var peekArmed = true
    var peekGen = 0
    var isOpen: Bool { panel.isVisible && !closing && !peeking }
    var bandTop: NSLayoutConstraint!
    var waveLeading: NSLayoutConstraint!
    var sourcesLeading: NSLayoutConstraint!
    var waveCenter: NSLayoutConstraint!
    var waveWidth: NSLayoutConstraint!
    var liveTop: NSLayoutConstraint!
    var bg: NotchView!
    var arrowRefs: [EventHotKeyRef] = []
    var hovering = false
    var topics: [String] = []
    var toastPanel: NSPanel?
    var captureArmed = false
    var captureFrom: Double?
    var capFinal: [(Double, String)] = []
    var capLive: [(Double, String)] = []
    var meFeed: Feed?
    var scrollTimer: Timer?
    var scrollDir: CGFloat = 0
    var scrollTicks = 0
    var scrollMoved: CGFloat = 0
    var listenItem: NSMenuItem!
    var loginItem: NSMenuItem!
    var transcriptItem: NSMenuItem!
    var liveCollapsed: NSLayoutConstraint!
    var summary = ""
    var summarized = 0
    var summarizing = false
    var meetingID = 0
    var autoQ = ""
    var autoAt = Date.distantPast
    var showTranscript = defaults.object(forKey: "showTranscript") as? Bool ?? false
    var generation = 0
    var listening = true
    var lines: [(who: String, text: String, at: Date)] = []
    var pending: [String: String] = [:]
    let themT = Transcriber(), meT = Transcriber()
    var system: SystemAudio?
    let engine = AVAudioEngine()

    func applicationDidFinishLaunching(_ n: Notification) {
        Timer.scheduledTimer(withTimeInterval: 20, repeats: true) { _ in warmUp() }
        warmUp()
        index.refresh()
        buildPanel()
        registerHotKeys()
        buildMenuBar()
        DispatchQueue.main.async { self.watchNotch() }
        DistributedNotificationCenter.default().addObserver(forName: .init("com.local.cue.toggle"), object: nil, queue: .main) { [weak self] _ in self?.toggle() }
        DistributedNotificationCenter.default().addObserver(forName: .init("com.local.cue.clear"), object: nil, queue: .main) { [weak self] _ in self?.clearConversation() }
        DistributedNotificationCenter.default().addObserver(forName: .init("com.local.cue.capture"), object: nil, queue: .main) { [weak self] _ in self?.toggleCapture() }
        NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main) { [weak self] _ in self?.pin() }
        toggle()
        Task { await startListening() }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        toggle()
        return true
    }

    func buildPanel() {
        panel = Panel(contentRect: NSRect(x: 0, y: 0, width: panelWidth, height: 232),
                      styleMask: [.nonactivatingPanel, .borderless], backing: .buffered, defer: false)
        panel.level = .statusBar
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.hidesOnDeactivate = false
        panel.animationBehavior = .none
        if hideFromShare { panel.sharingType = .none }
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.appearance = NSAppearance(named: .darkAqua)

        bg = NotchView()
        panel.contentView = bg
        panel.onEscape = { [weak self] in self?.hide() }
        panel.onTextSize = { [weak self] in self?.stepTextSize($0) }
        bg.onHover = { [weak self] in
            guard let self else { return }
            self.hovering = $0
            self.updateArrowKeys()
        }
        bg.onResize = { [weak self] dw in self?.resize(dw) }
        bg.onResizeEnd = { [weak self] reset in self?.endResize(reset) }
        content.translatesAutoresizingMaskIntoConstraints = false
        bg.addSubview(content)
        contentHeight = content.heightAnchor.constraint(equalToConstant: 232)
        contentWidth = content.widthAnchor.constraint(equalToConstant: panelWidth)
        NSLayoutConstraint.activate([
            content.topAnchor.constraint(equalTo: bg.topAnchor),
            content.centerXAnchor.constraint(equalTo: bg.centerXAnchor),
            contentWidth,
            contentHeight,
        ])
        let inset = bg.flare + 10

        input.usesSingleLineMode = true
        input.cell?.wraps = false
        input.cell?.isScrollable = true
        input.lineBreakMode = .byClipping

        question.textColor = .controlAccentColor
        question.maximumNumberOfLines = 2
        question.lineBreakMode = .byTruncatingTail
        question.cell?.truncatesLastVisibleLine = true
        input.isBordered = false
        input.drawsBackground = false
        input.focusRingType = .none
        input.target = self
        input.onPress = { [weak self] in self?.pill.press() }
        input.onFocus = { [weak self] in self?.pill.setFocused($0) }
        pill.onClick = { [weak self] in guard let self else { return }; self.panel.makeKeyAndOrderFront(nil); self.panel.makeFirstResponder(self.input) }
        input.action = #selector(submit)

        wave.onClick = { [weak self] in self?.toggleListening() }
        updateListenButton()

        live.textColor = .secondaryLabelColor
        live.maximumNumberOfLines = 2
        live.lineBreakMode = .byTruncatingHead

        output.isEditable = true
        output.allowsUndo = true
        output.isAutomaticQuoteSubstitutionEnabled = false
        output.isAutomaticTextCompletionEnabled = false
        output.onFocus = { [weak self] _ in DispatchQueue.main.async { self?.updateArrowKeys() } }
        for name in [NSWindow.didBecomeKeyNotification, NSWindow.didResignKeyNotification] {
            NotificationCenter.default.addObserver(forName: name, object: panel, queue: .main) { [weak self] _ in self?.updateArrowKeys() }
        }
        output.drawsBackground = false
        output.textColor = .labelColor
        output.textContainerInset = NSSize(width: 0, height: 2)
        output.textContainer?.lineFragmentPadding = 0
        let scroll = NSScrollView()
        scroll.documentView = output
        scroll.documentCursor = .arrow
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.scrollerStyle = .overlay
        scroll.drawsBackground = false
        output.autoresizingMask = [.width]

        sources.textColor = .secondaryLabelColor
        sources.lineBreakMode = .byTruncatingTail

        let line = NSBox()
        line.boxType = .separator
        applyTextSize()

        for v in [pill, wave, live, line, scroll, sources, question] as [NSView] {
            v.translatesAutoresizingMaskIntoConstraints = false
            content.addSubview(v)
        }
        input.translatesAutoresizingMaskIntoConstraints = false
        pill.addSubview(input)
        for v in [input, live, sources, question] { v.setContentCompressionResistancePriority(.defaultLow, for: .horizontal) }
        bandTop = question.topAnchor.constraint(equalTo: content.topAnchor, constant: 38)
        liveCollapsed = live.heightAnchor.constraint(equalToConstant: 0)
        liveTop = live.topAnchor.constraint(equalTo: line.bottomAnchor, constant: 5)
        applyTranscriptVisibility()
        NSLayoutConstraint.activate([
            question.leadingAnchor.constraint(equalTo: scroll.leadingAnchor),
            question.trailingAnchor.constraint(equalTo: scroll.trailingAnchor),
            scroll.topAnchor.constraint(equalTo: question.bottomAnchor, constant: 2),
        ])
        waveLeading = wave.leadingAnchor.constraint(equalTo: bg.leadingAnchor, constant: bg.flare + 10)
        sourcesLeading = sources.leadingAnchor.constraint(equalTo: content.centerXAnchor, constant: 102)
        waveCenter = wave.centerYAnchor.constraint(equalTo: content.topAnchor, constant: 16)
        waveWidth = wave.widthAnchor.constraint(equalTo: bg.widthAnchor)
        NSLayoutConstraint.activate([
            bandTop, waveLeading, sourcesLeading, waveCenter, waveWidth, liveTop,
            wave.heightAnchor.constraint(equalToConstant: 20),
            sources.centerYAnchor.constraint(equalTo: wave.centerYAnchor),
            sources.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -inset),
            scroll.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: inset),
            scroll.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -inset),
            line.topAnchor.constraint(equalTo: scroll.bottomAnchor, constant: 5),
            line.leadingAnchor.constraint(equalTo: scroll.leadingAnchor),
            line.trailingAnchor.constraint(equalTo: scroll.trailingAnchor),
            live.leadingAnchor.constraint(equalTo: scroll.leadingAnchor),
            live.trailingAnchor.constraint(equalTo: scroll.trailingAnchor),
            pill.topAnchor.constraint(equalTo: live.bottomAnchor, constant: 8),
            pill.leadingAnchor.constraint(equalTo: scroll.leadingAnchor, constant: -2),
            pill.trailingAnchor.constraint(equalTo: scroll.trailingAnchor, constant: 2),
            pill.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -8),
            input.leadingAnchor.constraint(equalTo: pill.leadingAnchor, constant: 8),
            input.trailingAnchor.constraint(equalTo: pill.trailingAnchor, constant: -8),
            input.topAnchor.constraint(equalTo: pill.topAnchor, constant: 4),
            input.bottomAnchor.constraint(equalTo: pill.bottomAnchor, constant: -4),
        ])

        pin()
    }

    func pin() {
        guard let s = NSScreen.screens.first(where: { $0.safeAreaInsets.top > 0 }) ?? NSScreen.main else { return }
        var notchW: CGFloat = 0
        if let l = s.auxiliaryTopLeftArea, let r = s.auxiliaryTopRightArea { notchW = max(0, r.minX - l.maxX) }
        let band = s.safeAreaInsets.top > 0 ? s.safeAreaInsets.top : 28
        let gap = notchW > 0 ? notchW / 2 + 10 : 6
        sourcesLeading.constant = gap
        waveCenter.constant = band / 2
        bandTop.constant = band + 5
        panelWidth = min(max(panelWidth, 360), s.frame.width - 40)
        contentWidth.constant = panelWidth
        let h = band + bodyHeight
        contentHeight.constant = h
        openFrame = NSRect(x: s.frame.midX - panelWidth / 2, y: s.frame.maxY - h, width: panelWidth, height: h)
        let small = notchW > 0 ? notchW : 148
        let wing = (panelWidth - small) / 2 - bg.flare
        let waveLen = min(75, wing - 16)
        waveLeading.constant = bg.flare + (wing - waveLen) / 2
        let m = waveLen / (panelWidth - small)
        waveWidth.isActive = false
        waveWidth = wave.widthAnchor.constraint(equalTo: bg.widthAnchor, multiplier: m, constant: -small * m)
        waveWidth.isActive = true
        closedFrame = NSRect(x: s.frame.midX - small / 2, y: s.frame.maxY - band, width: small, height: band)
        if isOpen { panel.setFrame(openFrame, display: true) }
    }

    func resize(_ dw: CGFloat) {
        panelWidth += dw
        pin()
    }

    func endResize(_ reset: Bool) {
        if reset {
            panelWidth = 480
            pin()
        }
        defaults.set(Double(panelWidth), forKey: "panelWidth")
    }

    func show(focus: Bool) {
        pin()
        let opening = !isOpen
        peeking = false
        peekGen += 1
        if opening {
            closing = false
            if !panel.isVisible {
                panel.setFrame(closedFrame, display: false)
                content.alphaValue = 0
            }
            sources.alphaValue = 1
            NSAnimationContext.runAnimationGroup { c in
                c.duration = 0.4
                c.timingFunction = notchCurve
                panel.animator().setFrame(openFrame, display: true)
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) { [weak self] in
                guard let self, !self.closing else { return }
                NSAnimationContext.runAnimationGroup { c in
                    c.duration = 0.28
                    c.timingFunction = CAMediaTimingFunction(name: .easeOut)
                    self.content.animator().alphaValue = 1
                }
            }
        }
        if focus {
            panel.makeKeyAndOrderFront(nil)
            panel.makeFirstResponder(input)
            input.currentEditor()?.selectAll(nil)
        } else {
            panel.orderFrontRegardless()
        }
    }

    func hide() {
        guard isOpen else { return }
        closing = true
        peekArmed = false
        setArrowKeys(false)
        NSAnimationContext.runAnimationGroup { c in
            c.duration = 0.14
            c.timingFunction = CAMediaTimingFunction(name: .easeOut)
            content.animator().alphaValue = 0
        }
        NSAnimationContext.runAnimationGroup({ c in
            c.duration = 0.3
            c.timingFunction = CAMediaTimingFunction(controlPoints: 0.4, 0, 0.9, 0.7)
            panel.animator().setFrame(closedFrame, display: true)
        }, completionHandler: {
            guard self.closing else { return }
            self.closing = false
            self.panel.orderOut(nil)
        })
    }

    var peekFrame: NSRect { NSRect(x: closedFrame.minX - 24, y: closedFrame.minY - 9, width: closedFrame.width + 48, height: closedFrame.height + 9) }

    func near(_ r: NSRect, _ pad: CGFloat) -> Bool {
        let p = NSEvent.mouseLocation
        return p.x >= r.minX - pad && p.x <= r.maxX + pad && p.y >= r.minY - pad && p.y <= r.maxY + 1
    }

    func watchNotch() {
        let t = Timer(timeInterval: 1.0 / 20, repeats: true) { [weak self] _ in
            guard let self, self.closedFrame != .zero else { return }
            if self.peeking {
                if !self.near(self.peekFrame, 8) { self.unpeek() }
                return
            }
            guard !self.panel.isVisible else { return }
            let inZone = self.near(self.closedFrame, 10)
            if !self.peekArmed { self.peekArmed = !inZone; return }
            if inZone { self.peek() }
        }
        RunLoop.main.add(t, forMode: .common)
        panel.intercept = { [weak self] e in
            guard let self, !self.isOpen, !self.closing, e.type == .leftMouseDown else { return false }
            warmUp()
            self.index.refresh()
            self.show(focus: true)
            return true
        }
    }

    func peek() {
        pin()
        peeking = true
        peekGen += 1
        content.alphaValue = 0
        panel.setFrame(closedFrame, display: false)
        panel.orderFrontRegardless()
        NSAnimationContext.runAnimationGroup { c in
            c.duration = 0.25
            c.timingFunction = notchCurve
            panel.animator().setFrame(peekFrame, display: true)
        }
    }

    func unpeek() {
        peeking = false
        peekGen += 1
        let gen = peekGen
        NSAnimationContext.runAnimationGroup({ c in
            c.duration = 0.2
            c.timingFunction = CAMediaTimingFunction(controlPoints: 0.4, 0, 0.9, 0.7)
            panel.animator().setFrame(closedFrame, display: true)
        }, completionHandler: {
            if self.peekGen == gen { self.panel.orderOut(nil) }
        })
    }

    func buildMenuBar() {
        status = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        status.button?.image = NSImage(systemSymbolName: "waveform", accessibilityDescription: "Cue")
        let menu = NSMenu()
        menu.delegate = self
        menu.addItem(withTitle: "Show / Hide   ⌘\\", action: #selector(menuToggle), keyEquivalent: "").target = self
        menu.addItem(withTitle: "Answer what was just said   ⌘[", action: #selector(menuAnswer), keyEquivalent: "").target = self
        menu.addItem(withTitle: "Answer my words   ⌘]", action: #selector(toggleCapture), keyEquivalent: "").target = self
        menu.addItem(.separator())
        listenItem = menu.addItem(withTitle: "Listening", action: #selector(toggleListening), keyEquivalent: "")
        listenItem.target = self
        menu.addItem(withTitle: "Clear Conversation", action: #selector(clearConversation), keyEquivalent: "").target = self
        transcriptItem = menu.addItem(withTitle: "Show Transcript", action: #selector(toggleTranscript), keyEquivalent: "")
        transcriptItem.target = self
        let sizeItem = menu.addItem(withTitle: "Text Size", action: nil, keyEquivalent: "")
        let sizeMenu = NSMenu()
        for (i, (name, _)) in textSizes.enumerated() {
            let item = sizeMenu.addItem(withTitle: name, action: #selector(pickTextSize(_:)), keyEquivalent: "")
            item.target = self
            item.tag = i
        }
        sizeItem.submenu = sizeMenu
        let winItem = menu.addItem(withTitle: "Window Size", action: nil, keyEquivalent: "")
        let winMenu = NSMenu()
        for (i, (name, _)) in windowSizes.enumerated() {
            let item = winMenu.addItem(withTitle: name, action: #selector(pickWindowSize(_:)), keyEquivalent: "")
            item.target = self
            item.tag = i
        }
        winItem.submenu = winMenu
        loginItem = menu.addItem(withTitle: "Open at Login", action: #selector(toggleLogin), keyEquivalent: "")
        loginItem.target = self
        menu.addItem(.separator())
        menu.addItem(withTitle: "Quit Cue", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        status.menu = menu
    }

    func menuWillOpen(_ menu: NSMenu) {
        listenItem.state = listening ? .on : .off
        transcriptItem.state = showTranscript ? .on : .off
        for item in menu.items.first(where: { $0.title == "Text Size" })?.submenu?.items ?? [] { item.state = abs(textSizes[item.tag].1 - textScale) < 0.01 ? .on : .off }
        for item in menu.items.first(where: { $0.title == "Window Size" })?.submenu?.items ?? [] { item.state = windowSizes[item.tag].1 == panelWidth ? .on : .off }
        loginItem.state = SMAppService.mainApp.status == .enabled ? .on : .off
    }

    @objc func menuToggle() { toggle() }
    @objc func menuAnswer() { answerNow() }

    @objc func toggleLogin() {
        do {
            if SMAppService.mainApp.status == .enabled { try SMAppService.mainApp.unregister() } else { try SMAppService.mainApp.register() }
        } catch {
            NSLog("Cue login item: \(error)")
            SMAppService.openSystemSettingsLoginItems()
        }
    }

    func registerHotKeys() {
        var specs = [EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed)),
                     EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyReleased))]
        InstallEventHandler(GetApplicationEventTarget(), { _, event, ctx in
            var id = EventHotKeyID()
            GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID), nil, MemoryLayout<EventHotKeyID>.size, nil, &id)
            let app = Unmanaged<App>.fromOpaque(ctx!).takeUnretainedValue()
            let pressed = GetEventKind(event) == UInt32(kEventHotKeyPressed)
            switch id.id {
            case 1: if pressed { app.toggle() }
            case 2: if pressed { app.answerNow() }
            case 5: if pressed { app.toggleCapture() }
            default: if pressed { app.startScroll(id.id == 3 ? 1 : -1) } else { app.stopScroll() }
            }
            return noErr
        }, 2, &specs, Unmanaged.passUnretained(self).toOpaque(), nil)
        for (id, key, mods) in [(1, kVK_ANSI_Backslash, cmdKey), (2, kVK_ANSI_LeftBracket, cmdKey), (5, kVK_ANSI_RightBracket, cmdKey)] {
            var ref: EventHotKeyRef?
            let st = RegisterEventHotKey(UInt32(key), UInt32(mods), EventHotKeyID(signature: 0x43554521, id: UInt32(id)), GetApplicationEventTarget(), 0, &ref)
            if st != noErr { NSLog("Cue: hotkey \(id) failed to register (\(st))") }
        }
    }

    func updateArrowKeys() {
        setArrowKeys(hovering && !peeking && !(panel.isKeyWindow && panel.firstResponder === output))
    }

    func setArrowKeys(_ on: Bool) {
        for ref in arrowRefs { UnregisterEventHotKey(ref) }
        arrowRefs = []
        stopScroll()
        guard on else { return }
        for (id, key) in [(3, kVK_DownArrow), (4, kVK_UpArrow)] {
            var ref: EventHotKeyRef?
            if RegisterEventHotKey(UInt32(key), 0, EventHotKeyID(signature: 0x43554521, id: UInt32(id)), GetApplicationEventTarget(), 0, &ref) == noErr, let ref { arrowRefs.append(ref) }
        }
    }

    func startScroll(_ dir: CGFloat) {
        guard scrollTimer == nil else { return }
        scrollDir = dir
        scrollTicks = 0
        scrollMoved = 0
        let t = Timer(timeInterval: 1.0 / 60, repeats: true) { [weak self] _ in
            guard let self else { return }
            self.scrollTicks += 1
            self.scrollMoved += self.scrollBy(self.scrollDir * min(6.3, 2.2 + CGFloat(self.scrollTicks) * 0.12), animated: false)
        }
        RunLoop.main.add(t, forMode: .common)
        scrollTimer = t
    }

    func stopScroll() {
        guard let t = scrollTimer else { return }
        t.invalidate()
        scrollTimer = nil
        if scrollMoved < 42 { _ = scrollBy(scrollDir * (42 - scrollMoved), animated: true) }
    }

    @discardableResult
    func scrollBy(_ dy: CGFloat, animated: Bool) -> CGFloat {
        guard let scroll = output.enclosingScrollView else { return 0 }
        let clip = scroll.contentView
        let maxY = max(0, output.frame.height - clip.bounds.height)
        let from = clip.bounds.origin.y
        let to = min(maxY, max(0, from + dy))
        if animated {
            NSAnimationContext.runAnimationGroup { c in
                c.duration = 0.22
                c.timingFunction = CAMediaTimingFunction(name: .easeOut)
                clip.animator().setBoundsOrigin(NSPoint(x: 0, y: to))
            }
        } else {
            clip.setBoundsOrigin(NSPoint(x: 0, y: to))
        }
        scroll.reflectScrolledClipView(clip)
        return abs(to - from)
    }

    func toggle() {
        if isOpen { hide(); return }
        warmUp()
        index.refresh()
        show(focus: true)
    }

    func startListening() async {
        do {
            let themFeed = try await themT.start { [weak self] s, final, _ in DispatchQueue.main.async { self?.heard("Them", s, final) } }
            let sys = SystemAudio { [weak self] buf in
                guard self?.listening == true else { return }
                themFeed.push(buf)
                let l = level(buf)
                DispatchQueue.main.async { self?.wave.set(1, l) }
            }
            try sys.start()
            dbg("system audio started")
            system = sys
        } catch {
            NSLog("Cue system audio: \(error)"); dbg("system audio error \(error)")
            DispatchQueue.main.async { self.sources.stringValue = "Meeting audio off"; self.output.string = "Meeting audio is off. Allow Cue in System Settings › Privacy & Security › Screen & System Audio Recording › System Audio Recording Only, then reopen Cue." }
        }
        do {
            guard await AVCaptureDevice.requestAccess(for: .audio) else { throw NSError(domain: "cue", code: 3) }
            let meFeed = try await meT.start { [weak self] s, final, words in DispatchQueue.main.async { self?.heard("Me", s, final, words) } }
            self.meFeed = meFeed
            let node = engine.inputNode
            node.installTap(onBus: 0, bufferSize: 4096, format: node.outputFormat(forBus: 0)) { [weak self] buf, _ in
                guard self?.listening == true else { return }
                meFeed.push(buf)
                let l = level(buf)
                DispatchQueue.main.async { self?.wave.set(0, l) }
            }
            try engine.start()
            dbg("mic started")
        } catch {
            NSLog("Cue mic: \(error)"); dbg("mic error \(error)")
        }
    }

    func heard(_ who: String, _ text: String, _ final: Bool, _ words: [(Double, String)] = []) {
        if who == "Me" && captureFrom != nil {
            if final { capFinal += words; capLive = [] } else { capLive = words }
        }
        if final {
            pending[who] = nil
            if who == "Me" {
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { self.commit(who, text) }
            } else {
                commit(who, text)
            }
        } else if who == "Me" && isEcho(text) {
            pending[who] = nil
        } else {
            pending[who] = text
        }
        refreshLive()
    }

    func commit(_ who: String, _ text: String) {
        let echo = who == "Me" && isEcho(text)
        dbg("\(who): \(text) question=\(isQuestion(text)) echo=\(echo)")
        guard !echo else { return }
        if let last = lines.last, Date().timeIntervalSince(last.at) > 1200 { newMeeting() }
        lines.append((who, text, Date()))
        if lines.count - summarized >= 10 && !summarizing { updateSummary() }
        if captureFrom != nil { refreshLive(); return }
        if who == "Me" { autoAt = .distantPast }
        if who == "Them" {
            let recent = Date().timeIntervalSince(autoAt) < 12
            let first = text.lowercased().split(separator: " ").first.map(String.init) ?? ""
            if isQuestion(text) || (recent && ["and", "also", "plus", "specifically", "both", "or"].contains(first)) {
                autoQ = recent ? autoQ + " " + text : text
                autoAt = Date()
                answer(autoQ, auto: true)
            }
        }
        refreshLive()
    }

    func isEcho(_ text: String) -> Bool {
        let mine = Set(tokens(text))
        guard !mine.isEmpty else { return false }
        let recentThem = lines.filter { $0.who == "Them" && $0.at > Date().addingTimeInterval(-20) }.map(\.text) + [pending["Them"] ?? ""]
        let theirs = Set(recentThem.flatMap(tokens))
        return Double(mine.intersection(theirs).count) / Double(mine.count) >= 0.5
    }

    @objc func pickWindowSize(_ sender: NSMenuItem) {
        panelWidth = windowSizes[sender.tag].1
        pin()
        endResize(false)
    }

    @objc func pickTextSize(_ sender: NSMenuItem) { setTextScale(textSizes[sender.tag].1) }

    func stepTextSize(_ by: Int) {
        let i = textSizes.firstIndex(where: { abs($0.1 - textScale) < 0.01 }) ?? 1
        setTextScale(textSizes[max(0, min(textSizes.count - 1, i + by))].1)
    }

    func setTextScale(_ scale: CGFloat) {
        let ratio = scale / textScale
        textScale = scale
        defaults.set(Double(scale), forKey: "textScale")
        applyTextSize()
        if let store = output.textStorage {
            store.beginEditing()
            store.enumerateAttribute(.font, in: NSRange(location: 0, length: store.length)) { value, range, _ in
                if let f = value as? NSFont, let g = NSFont(descriptor: f.fontDescriptor, size: f.pointSize * ratio) { store.addAttribute(.font, value: g, range: range) }
            }
            store.endEditing()
        }
        pin()
    }

    func applyTextSize() {
        question.font = .systemFont(ofSize: 12 * textScale, weight: .medium)
        input.font = .systemFont(ofSize: 15 * textScale)
        let font = NSFont.systemFont(ofSize: 15 * textScale), color = NSColor.placeholderTextColor
        let hint = NSMutableAttributedString(string: "Type a question or ", attributes: [.font: font, .foregroundColor: color])
        hint.append(keycap("⌘", font: font, color: color))
        hint.append(NSAttributedString(string: " ", attributes: [.font: NSFont.systemFont(ofSize: 4)]))
        hint.append(keycap("]", font: font, color: color))
        hint.append(NSAttributedString(string: " and speak it", attributes: [.font: font, .foregroundColor: color]))
        input.placeholderAttributedString = hint
        live.font = .systemFont(ofSize: 11 * textScale)
        output.font = .systemFont(ofSize: 13 * textScale)
        output.typingAttributes = [.font: NSFont.systemFont(ofSize: 13 * textScale), .foregroundColor: NSColor.labelColor]
        sources.font = .systemFont(ofSize: 11 * textScale)
    }

    @objc func toggleTranscript() {
        showTranscript.toggle()
        defaults.set(showTranscript, forKey: "showTranscript")
        applyTranscriptVisibility()
    }

    func applyTranscriptVisibility() {
        live.isHidden = !showTranscript
        liveCollapsed.isActive = !showTranscript
        liveTop.constant = showTranscript ? 5 : 0
    }

    func refreshLive() {
        let recent = lines.suffix(2).map { "\($0.who): \($0.text)" } + pending.map { "\($0.key): \($0.value)…" }
        live.stringValue = recent.joined(separator: "\n")
    }

    func transcript() -> String {
        var out = lines.map { "\($0.who): \($0.text)" }
        while out.joined(separator: "\n").count > 3000 { out.removeFirst() }
        let recent = out.joined(separator: "\n")
        guard !summary.isEmpty else { return recent }
        return "Meeting so far (summary):\n\(summary)\n\nLatest, word for word:\n\(recent)"
    }

    @objc func clearConversation() {
        newMeeting()
        task?.cancel()
        autoQ = ""
        question.stringValue = ""
        sources.stringValue = ""
        input.stringValue = ""
        output.textStorage?.setAttributedString(NSAttributedString())
        toast("Conversation cleared")
    }

    @objc func toggleCapture() {
        if captureArmed {
            captureArmed = false
            dismissToast()
            let from = captureFrom ?? 0, to = meFeed?.seconds ?? .infinity
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.7) { [weak self] in
                guard let self else { return }
                let q = (self.capFinal + self.capLive).filter { $0.0 >= from - 0.15 && $0.0 <= to }
                    .map { $0.1.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }.joined(separator: " ")
                self.captureFrom = nil
                self.capFinal = []
                self.capLive = []
                if q.isEmpty { self.toast("Didn't catch anything", icon: "xmark.circle.fill", tint: .secondaryLabelColor) }
                else { self.answer(q, auto: true) }
            }
            return
        }
        guard captureFrom == nil else { return }
        guard listening, let feed = meFeed else {
            toast("Listening is off", icon: "mic.slash.fill", tint: .secondaryLabelColor)
            return
        }
        captureArmed = true
        capFinal = []
        capLive = []
        captureFrom = feed.seconds
        if !isOpen { show(focus: false) }
        toast("Speak, then ⌘ ] to send", icon: "ear.fill", tint: .controlAccentColor, sticky: true)
    }

    func toast(_ text: String, icon: String = "checkmark.circle.fill", tint: NSColor = .systemGreen, sticky: Bool = false) {
        guard let s = panel.screen ?? NSScreen.main else { return }
        let band = s.safeAreaInsets.top > 0 ? s.safeAreaInsets.top : 28
        let label = NSTextField(labelWithString: text)
        label.font = .systemFont(ofSize: 13, weight: .medium)
        label.textColor = .white
        let iconView = NSImageView(image: NSImage(systemSymbolName: icon, accessibilityDescription: nil) ?? NSImage())
        iconView.contentTintColor = tint
        let row = NSStackView(views: [iconView, label])
        row.spacing = 6
        let size = row.fittingSize
        let w = size.width + 28, h: CGFloat = 34
        let top = isOpen ? openFrame.minY : s.frame.maxY - band
        let frame = NSRect(x: s.frame.midX - w / 2, y: top - h - 8, width: w, height: h)
        let p = NSPanel(contentRect: frame, styleMask: [.nonactivatingPanel, .borderless], backing: .buffered, defer: false)
        p.level = .statusBar
        p.backgroundColor = .clear
        p.hasShadow = false
        p.ignoresMouseEvents = true
        p.animationBehavior = .none
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        if hideFromShare { p.sharingType = .none }
        let bgView = NSView(frame: NSRect(origin: .zero, size: frame.size))
        bgView.wantsLayer = true
        bgView.layer?.backgroundColor = NSColor.black.cgColor
        bgView.layer?.cornerRadius = 12
        bgView.layer?.cornerCurve = .continuous
        row.frame = NSRect(x: 14, y: (h - size.height) / 2, width: size.width, height: size.height)
        bgView.addSubview(row)
        p.contentView = bgView
        p.alphaValue = 0
        toastPanel?.orderOut(nil)
        toastPanel = p
        p.orderFrontRegardless()
        NSAnimationContext.runAnimationGroup { c in
            c.duration = 0.15
            p.animator().alphaValue = 1
        }
        if !sticky { DispatchQueue.main.asyncAfter(deadline: .now() + 1.4) { [weak self] in self?.dismissToast(p) } }
    }

    func dismissToast(_ which: NSPanel? = nil) {
        guard let p = which ?? toastPanel else { return }
        NSAnimationContext.runAnimationGroup({ c in
            c.duration = 0.3
            p.animator().alphaValue = 0
        }, completionHandler: { [weak self] in
            p.orderOut(nil)
            if self?.toastPanel === p { self?.toastPanel = nil }
        })
    }

    @objc func newMeeting() {
        lines = []
        pending = [:]
        summary = ""
        summarized = 0
        topics = []
        meetingID += 1
        refreshLive()
        dbg("new meeting")
    }

    func updateSummary() {
        summarizing = true
        let upto = lines.count
        let fresh = lines[summarized..<upto].map { "\($0.who): \($0.text)" }.joined(separator: "\n")
        let before = summary, id = meetingID
        Task { @MainActor in
            defer { self.summarizing = false }
            let user = "Summary so far:\n\(before.isEmpty ? "(start of meeting)" : before)\n\nNew transcript lines:\n\(fresh)"
            guard let req = try? chatRequest(system: summaryPrompt, user: user, stream: false, maxTokens: 500),
                  let (data, _) = try? await api.data(for: req),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let text = ((obj["choices"] as? [[String: Any]])?.first?["message"] as? [String: Any])?["content"] as? String,
                  id == self.meetingID else { return }
            self.summary = text.trimmingCharacters(in: .whitespacesAndNewlines)
            self.summarized = upto
            dbg("summary updated:\n\(self.summary)")
        }
    }

    func answerNow() {
        let recentThem = lines.suffix(6).filter { $0.who == "Them" }.suffix(2).map(\.text) + [pending["Them"]].compactMap { $0 }
        guard !recentThem.isEmpty else { toggle(); return }
        answer(recentThem.joined(separator: " "), auto: true)
    }

    @objc func toggleListening() {
        listening.toggle()
        updateListenButton()
        if listening {
            do { try engine.start() } catch { dbg("mic restart error \(error)") }
            do { try system?.start() } catch { dbg("system audio restart error \(error)") }
        } else {
            engine.stop()
            system?.stop()
        }
    }

    func updateListenButton() {
        wave.active = listening
        wave.toolTip = listening ? "Yellow: you · Green: meeting. Click to pause" : "Paused. Click to listen"
    }

    @objc func submit() {
        let q = input.stringValue.trimmingCharacters(in: .whitespaces)
        if !q.isEmpty { input.stringValue = ""; answer(q, auto: false) }
    }

    func answer(_ q: String, auto: Bool) {
        dbg("answering: \(q)")
        if panel.firstResponder === output { panel.makeFirstResponder(nil) }
        question.stringValue = q
        task?.cancel()
        generation += 1
        let gen = generation
        if auto {
            if !isOpen { show(focus: false) }
        }
        let recentContext = lines.suffix(3).map(\.text).joined(separator: " ")
        let hits = index.search(q + " " + recentContext, prefer: Set(topics))
        if let top = hits.first.map({ folder($0.note) }), top != profileDir {
            topics = Array((topics.filter { $0 != top } + [top]).suffix(2))
        }
        var seen = Set<String>()
        let names = hits.map(\.note).filter { seen.insert($0).inserted }
        sources.stringValue = names.isEmpty ? "No notes" : names.map { ($0 as NSString).lastPathComponent }.joined(separator: " · ")
        sources.toolTip = names.joined(separator: "\n")
        output.string = ""
        let convo = transcript()
        let known = numbers(aboutMe() + "\n" + hits.map(\.text).joined(separator: "\n") + "\n" + q + "\n" + convo)
        var full = ""
        task = Task { @MainActor in
            do {
                try await ask(q, context: hits, transcript: convo) { text in
                    DispatchQueue.main.async {
                        guard gen == self.generation else { return }
                        full += text
                        self.output.textStorage?.setAttributedString(styled(full, known: known))
                    }
                }
                dbg("answer done: \(self.output.string.prefix(200))")
                let flagged = await unsupportedLines(full, context: hits, transcript: convo)
                dbg("unsupported lines: \(flagged.sorted())")
                if gen == self.generation, !flagged.isEmpty {
                    self.output.textStorage?.setAttributedString(styled(full, known: known, flagged: flagged))
                }
            } catch {
                dbg("answer error: \(error)")
                if gen == self.generation, !(error is CancellationError), (error as? URLError)?.code != .cancelled {
                    self.output.string = error.localizedDescription
                }
            }
        }
    }
}

func hit(_ pattern: String, _ text: String) -> Bool { text.range(of: pattern, options: [.regularExpression, .caseInsensitive]) != nil }
let args = CommandLine.arguments
if args.count > 1, ["--toggle", "--clear", "--capture"].contains(args[1]) {
    DistributedNotificationCenter.default().postNotificationName(.init("com.local.cue.\(args[1].dropFirst(2))"), object: nil, userInfo: nil, deliverImmediately: true)
    exit(0)
}
if args.count > 2, args[1] == "--search" {
    let idx = Index()
    idx.refresh()
    for c in idx.search(args[2]) { print("[\(c.note)] \(c.text.prefix(90).replacingOccurrences(of: "\n", with: " "))") }
    exit(0)
}
if args.count > 2, args[1] == "--ask" {
    let idx = Index()
    idx.refresh()
    let hits = idx.search(args[2])
    print("From: \(Set(hits.map(\.note)).sorted().joined(separator: ", "))\n")
    let start = Date()
    var first: TimeInterval?
    var answerText = ""
    do {
        try await ask(args[2], context: hits) { t in
            if first == nil { first = Date().timeIntervalSince(start) }
            answerText += t
            print(t, terminator: "")
            fflush(stdout)
        }
        print(String(format: "\n\nfirst token %.2fs, total %.2fs", first ?? -1, Date().timeIntervalSince(start)))
        let known = numbers(aboutMe() + "\n" + hits.map(\.text).joined(separator: "\n") + "\n" + args[2])
        print("orange numbers:", numbers(answerText).filter { !backed($0, by: known) }.map { String(format: "%g", $0.v) })
        let flagged = await unsupportedLines(answerText, context: hits, transcript: "")
        let ls = answerText.components(separatedBy: "\n").filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
        for n in flagged.sorted() where n <= ls.count { print("orange line \(n):", ls[n - 1]) }
        print(String(format: "checked at %.2fs", Date().timeIntervalSince(start)))
    } catch {
        print("error: \(error.localizedDescription)")
        exit(1)
    }
    exit(0)
}
if args.count > 2, args[1] == "--transcribe" {
    let file = try AVAudioFile(forReading: URL(fileURLWithPath: args[2]))
    let t = Transcriber()
    let start = Date()
    let feed = try await t.start { s, final, words in
        if final { print(String(format: "%.1fs", Date().timeIntervalSince(start)), isQuestion(s) ? "QUESTION:" : "said:", s, words.map { String(format: "%.2f", $0.0) + $0.1 }) }
    }
    let buf = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 4096)!
    while (try? file.read(into: buf)) != nil, buf.frameLength > 0 { feed.push(buf) }
    feed.cont.finish()
    await t.finish()
    try await Task.sleep(nanoseconds: 500_000_000)
    exit(0)
}

if args.count > 2, args[1] == "--eval" {
    struct Case: Decodable { let q: String; let must: [[String]]; let not: [String] }
    let cases = try JSONDecoder().decode([Case].self, from: Data(contentsOf: URL(fileURLWithPath: args[2])))
    let idx = Index()
    idx.refresh()
    let results = await withTaskGroup(of: (Int, String, Double, [String], [String]).self) { group in
        var out: [(Int, String, Double, [String], [String])] = []
        var next = 0
        func add() {
            guard next < cases.count else { return }
            let i = next, c = cases[i]
            next += 1
            group.addTask {
                let hits = idx.search(c.q)
                let start = Date()
                var text = ""
                do { try await ask(c.q, context: hits) { text += $0 } } catch { return (i, "error: \(error.localizedDescription)", 0, ["api error"], []) }
                let secs = Date().timeIntervalSince(start)
                var problems: [String] = []
                for group in c.must where !group.contains(where: { hit($0, text) }) { problems.append("missing one of: \(group.joined(separator: " | "))") }
                for bad in c.not where hit(bad, text) { problems.append("said: \(bad)") }
                let ls = text.components(separatedBy: "\n").filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
                let flagged = await unsupportedLines(text, context: hits, transcript: "")
                return (i, text, secs, problems, flagged.sorted().compactMap { $0 <= ls.count ? ls[$0 - 1] : nil })
            }
        }
        for _ in 0..<4 { add() }
        for await r in group { out.append(r); add() }
        return out.sorted { $0.0 < $1.0 }
    }
    var fails = 0, orange = 0
    for (i, text, secs, problems, flagged) in results {
        orange += flagged.count
        if !problems.isEmpty { fails += 1 }
        print(String(format: "%@ %4.1fs  orange %d  %@", problems.isEmpty ? "PASS" : "FAIL", secs, flagged.count, cases[i].q))
        for p in problems { print("      ✗ \(p)") }
        for f in flagged { print("      ◐ \(f)") }
        if !problems.isEmpty { print(text.split(separator: "\n").map { "      | \($0)" }.joined(separator: "\n")) }
    }
    print("\n\(cases.count - fails)/\(cases.count) passed, \(orange) orange lines")
    exit(fails == 0 ? 0 : 1)
}

let app = NSApplication.shared
let delegate = App()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
