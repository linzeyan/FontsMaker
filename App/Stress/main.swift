import CoreGraphics
import FontsMakerKit
import Foundation
import os

// Stress driver for the engine and the app's models, without a window. One
// phase per process, so a phase's peak footprint is its own. Only the
// FontsMakerStress scheme builds it. Prints one `PERF {json}` line per
// measurement.
//
//   FontsMakerStress <phase> <fixtures directory>

func footprint() -> (current: Double, peak: Double) {
    var info = task_vm_info_data_t()
    var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
    _ = withUnsafeMutablePointer(to: &info) {
        $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
            task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
        }
    }
    return (Double(info.phys_footprint) / 1_048_576, Double(info.ledger_phys_footprint_peak) / 1_048_576)
}

func cpuSeconds() -> Double {
    var usage = rusage()
    getrusage(RUSAGE_SELF, &usage)
    func seconds(_ t: timeval) -> Double { Double(t.tv_sec) + Double(t.tv_usec) / 1e6 }
    return seconds(usage.ru_utime) + seconds(usage.ru_stime)
}

func emit(_ name: String, _ values: [String: Any]) {
    var values = values
    values["name"] = name
    values["footprintMB"] = footprint().current.rounded()
    values["peakMB"] = footprint().peak.rounded()
    let data = try! JSONSerialization.data(withJSONObject: values, options: [.sortedKeys])
    print("PERF \(String(decoding: data, as: UTF8.self))")
    fflush(stdout)
}

func round1(_ value: Double) -> Double { (value * 10).rounded() / 10 }

func time<T>(_ body: () throws -> T) rethrows -> (T, Double) {
    let clock = ContinuousClock()
    let start = clock.now
    let value = try body()
    return (value, round1((clock.now - start).milliseconds))
}

/// Pings the main queue every 5 ms from its own thread; the longest wait is
/// how long the main thread was held.
final class MainStall: Sendable {
    private let state = OSAllocatedUnfairLock(initialState: (running: true, worst: 0.0, over50: 0))
    init() {
        // At the engine's own priority the ping itself waits for a core during a build.
        let thread = Thread { [state] in
            let clock = ContinuousClock()
            while state.withLock({ $0.running }) {
                let sent = clock.now
                let done = DispatchSemaphore(value: 0)
                DispatchQueue.main.async { done.signal() }
                done.wait()
                let waited = (clock.now - sent).milliseconds
                state.withLock {
                    $0.worst = max($0.worst, waited)
                    if waited > 50 { $0.over50 += 1 }
                }
                usleep(5_000)
            }
        }
        thread.qualityOfService = .userInteractive
        thread.start()
    }
    func stop() -> [String: Any] {
        let (worst, over50) = state.withLock {
            $0.running = false
            return ($0.worst, $0.over50)
        }
        return ["stallMs": round1(worst), "stallsOver50": over50]
    }
}

let arguments = CommandLine.arguments
guard arguments.count == 3 else {
    print("usage: FontsMakerStress <phase> <fixtures directory>")
    exit(2)
}
let fixtures = URL(fileURLWithPath: arguments[2], isDirectory: true)

func fixture(_ name: String) -> URL { fixtures.appendingPathComponent(name) }
func bytes(_ name: String) -> Data { try! Data(contentsOf: fixture(name)) }

let kai = "GuanKiapTsingKhai.ttf"
let wenkai = "LXGWWenKaiTC-Medium.ttf"

// MARK: Engine

func phaseLoad() throws {
    for (name, face, axes) in [
        (kai, 0, [:]), (wenkai, 0, [:]), ("GenSenRounded2TC-R.otf", 0, [:]), ("GenSenRounded2-R.ttc", 2, [:]),
        ("Inter-VF.ttf", 0, ["wght": 700.0]), ("Literata-VF.ttf", 0, ["wght": 700.0]), ("CrimsonText-Regular.ttf", 0, [:]),
    ] as [(String, Int, [String: Double])] {
        let data = bytes(name)
        for run in 1...3 {
            let before = footprint().current
            let (font, ms) = try time { try Font(data: data, faceIndex: face, variation: axes) }
            emit("load", ["font": name, "run": run, "ms": ms, "glyphs": font.glyphs.count, "keptMB": round1(footprint().current - before)])
            withExtendedLifetime(font) {}
        }
        let (_, facesMs) = try time { try Font.faces(in: [UInt8](data)) }
        emit("faces", ["font": name, "ms": facesMs])
    }
}

func recipes(replacement: String, replacementSHA: String) throws -> [(String, [Recipe.Step])] {
    let bold = Recipe.Step.embolden(EmboldenStep(weight: 12))
    let s2t = Recipe.Step.s2t(S2TOptions(mode: .single, taiwanVariants: true, phrases: true))
    let vertical = Recipe.Step.pseudoVertical(PseudoVerticalOptions(punctuation: .centered))
    let replace = Recipe.Step.replace(
        ReplaceStep(
            font: Recipe.Source(file: replacement, sha256: replacementSHA), sets: RecipeDraft.replacementSets,
            match: .xHeight, size: 1))
    return [
        ("bold12", [bold]), ("bold30-widen", [.embolden(EmboldenStep(weight: 30, widen: true))]),
        ("tracking", [.tracking(TrackingOptions(units: 20))]), ("lineHeight", [.lineHeight(LineHeightOptions(units: 1500))]),
        ("s2t-phrases", [s2t]), ("pseudoVertical", [vertical]), ("replace-latin", [replace]),
        ("all", [replace, bold, .tracking(TrackingOptions(units: 20)), s2t, vertical]),
    ]
}

func phaseBuild() throws {
    let latin = "CrimsonText-Regular.ttf"
    let latinData = bytes(latin)
    let latinSHA = sha256Hex(latinData)
    for name in [kai, "GenSenRounded2TC-R.otf", "Literata-VF.ttf"] {
        let data = bytes(name)
        let sha = sha256Hex(data)
        for (label, steps) in try recipes(replacement: latin, replacementSHA: latinSHA) {
            if name.hasPrefix("Literata"), label.hasPrefix("replace") || label == "all" { continue }
            let recipe = Recipe(
                source: Recipe.Source(file: name, sha256: sha),
                output: Recipe.Output(familyName: "Stress Kai", styleName: "Medium"), steps: steps)
            let cpu = cpuSeconds()
            do {
                let (result, ms) = try time {
                    try RecipeBuilder.build(
                        recipe, sourceData: data, replacementData: [latinSHA: latinData], options: BuildOptions(iHaveRights: true))
                }
                emit(
                    "build",
                    ["font": name, "steps": label, "ms": ms, "cpuS": round1(cpuSeconds() - cpu), "bytes": result.fontData.count])
                if label == "bold30-widen" {
                    for case .embolden(_, let report) in result.reports {
                        let snapshots = result.emboldenSnapshots!
                        let (pages, sheetMs) = try time {
                            try report.riskSheet(source: snapshots.before, emboldened: snapshots.after, title: "t")
                        }
                        let (csv, csvMs) = time { report.csv() }
                        emit("riskSheet", ["font": name, "pages": pages.count, "ms": sheetMs, "csvMs": csvMs, "csvBytes": csv.utf8.count])
                    }
                }
            } catch {
                emit("build", ["font": name, "steps": label, "error": error.localizedDescription])
            }
        }
    }
}

// MARK: Models

/// A copy of `data` under another sha256: bytes past the last table, which
/// no reader looks at.
func variant(_ data: Data, _ index: Int) -> Data {
    var copy = data
    withUnsafeBytes(of: UInt64(index + 1)) { copy.append(contentsOf: $0) }
    return copy
}

@MainActor
func makeApp(_ files: [(String, Data)]) async -> (app: AppModel, ids: [LibraryEntry.ID], root: URL) {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("fontsmaker-stress-\(UUID().uuidString)")
    let defaults = UserDefaults(suiteName: "fontsmaker-stress")!
    defaults.removePersistentDomain(forName: "fontsmaker-stress")
    let app = AppModel(root: root, defaults: defaults)
    let ids = await app.library.importDownloaded(
        files.map { LibraryModel.IncomingFont(fileName: $0.0, data: $0.1) }, licenseText: "OFL")
    return (app, ids, root)
}

@MainActor
func phaseImport() async {
    let data = bytes(kai)
    let stall = MainStall()
    let clock = ContinuousClock()
    let start = clock.now
    let (app, _, root) = await makeApp((0..<20).map { ("Kai\($0).ttf", variant(data, $0)) })
    var values = stall.stop()
    values["ms"] = round1((clock.now - start).milliseconds)
    values["fonts"] = app.library.entries.count
    emit("import", values)
    let (_, ms) = time { AppModel(root: root, defaults: UserDefaults(suiteName: "fontsmaker-stress")!) }
    emit("launchModel", ["ms": ms])
    try? FileManager.default.removeItem(at: root)
}

/// Opens one font after another, as someone comparing fonts does.
@MainActor
func phaseSwitch() async {
    let data = bytes(kai)
    let (app, ids, root) = await makeApp((0..<12).map { ("Kai\($0).ttf", variant(data, $0)) })
    emit("switch", ["opened": 0])
    for (index, id) in ids.enumerated() {
        app.open(id)
        let editor = app.currentEditor!
        await editor.load()
        await editor.previewSettled()
        emit("switch", ["opened": index + 1])
    }
    try? FileManager.default.removeItem(at: root)
}

/// The same, building each one: the review keeps the fonts before and after.
@MainActor
func phaseSwitchBuilt() async {
    let data = bytes(kai)
    let (app, ids, root) = await makeApp((0..<6).map { ("Kai\($0).ttf", variant(data, $0)) })
    for (index, id) in ids.enumerated() {
        app.open(id)
        let editor = app.currentEditor!
        await editor.load()
        editor.draft.emboldenWeight = 12
        editor.startBuild()
        await editor.buildSettled()
        await editor.previewSettled()
        emit("switchBuilt", ["opened": index + 1, "built": editor.outcome != nil])
    }
    try? FileManager.default.removeItem(at: root)
}

@MainActor
func drag(_ name: String, _ editor: EditorModel, count: Int = 120, _ change: (Int) -> Void) async {
    let stall = MainStall()
    let cpu = cpuSeconds()
    let clock = ContinuousClock()
    let start = clock.now
    var worst = 0.0
    for index in 0..<count {
        let (_, ms) = time { change(index) }
        worst = max(worst, ms)
        try? await Task.sleep(for: .milliseconds(16))
    }
    let dragged = (clock.now - start).milliseconds
    await editor.previewSettled()
    var values = stall.stop()
    values["changeMaxMs"] = worst
    values["ms"] = round1(dragged)
    values["settleMs"] = round1((clock.now - start).milliseconds - dragged)
    values["cpuS"] = round1(cpuSeconds() - cpu)
    values["problem"] = editor.previewProblem ?? ""
    emit(name, values)
}

@MainActor
func phaseSliders() async {
    let (app, ids, root) = await makeApp([(kai, bytes(kai)), ("CrimsonText-Regular.ttf", bytes("CrimsonText-Regular.ttf"))])
    let editor = app.editor(for: ids[0])!
    await editor.load()
    await editor.previewSettled()
    await drag("drag.weight", editor) { editor.draft.emboldenWeight = Double(1 + $0 % 30) }
    // A pause between values, so every one is previewed.
    for (name, change) in [
        ("step.weight", { editor.draft.emboldenWeight = Double(1 + $0 % 30) }),
        ("step.s2t", { editor.draft.s2t = $0 % 2 == 0 ? RecipeDraft.defaultS2T : nil }),
        ("step.vertical", { editor.draft.pseudoVertical = $0 % 2 == 0 ? PseudoVerticalOptions(punctuation: .centered) : nil }),
        ("step.replace", {
            editor.draft.replacement =
                $0 % 2 == 0 ? RecipeDraft.Replacement(sha256: ids[1], fileName: "CrimsonText-Regular.ttf") : nil
        }),
    ] as [(String, (Int) -> Void)] {
        let stall = MainStall()
        let cpu = cpuSeconds()
        var total = 0.0
        var worst = 0.0
        for index in 0..<30 {
            change(index)
            await editor.secondFontsSettled()
            let clock = ContinuousClock()
            let start = clock.now
            await editor.previewSettled()
            let ms = (clock.now - start).milliseconds
            total += ms
            worst = max(worst, ms)
        }
        var values = stall.stop()
        values["meanMs"] = round1(total / 30)
        values["worstMs"] = round1(worst)
        values["cpuS"] = round1(cpuSeconds() - cpu)
        emit(name, values)
    }
    let (_, nameMs) = time { for _ in 0..<100 { _ = editor.nameProblem } }
    emit("nameProblem", ["msEach": nameMs / 100])
    try? FileManager.default.removeItem(at: root)
}

@MainActor
func phaseText() async {
    let (app, ids, root) = await makeApp([(kai, bytes(kai))])
    let editor = app.editor(for: ids[0])!
    await editor.load()
    await editor.previewSettled()
    editor.draft.emboldenWeight = 12
    await editor.previewSettled()
    let han = editor.sourceFont!.font.characterMap.mappings.keys.filter { (0x4E00...0x9FFF).contains($0) }.sorted()
    for count in [1_000, 10_000, 100_000, 1_000_000] {
        var text = String.UnicodeScalarView()
        for index in 0..<count { text.append(Unicode.Scalar(han[index % han.count])!) }
        let stall = MainStall()
        let cpu = cpuSeconds()
        let clock = ContinuousClock()
        let start = clock.now
        editor.sampleText = String(text)
        await editor.previewSettled()
        var values = stall.stop()
        values["chars"] = count
        values["ms"] = round1((clock.now - start).milliseconds)
        values["cpuS"] = round1(cpuSeconds() - cpu)
        let page = editor.previewPage!
        let (placed, layoutMs) = time {
            PageLayout.layout(page, fontSize: 12, lineSpacing: 0.8, lineLength: 1000, pageDepth: 1400)
        }
        values["layoutMs"] = layoutMs
        values["placed"] = placed.count
        values["accessibilityMs"] = time { page.text }.1
        emit("sampleText", values)
        // The weight slider dragged over this text.
        await drag("sampleText.drag", editor, count: 60) { editor.draft.emboldenWeight = Double(1 + $0 % 30) }
    }
    try? FileManager.default.removeItem(at: root)
}

@MainActor
func phaseBuildModel() async {
    let (app, ids, root) = await makeApp([(kai, bytes(kai))] + (0..<4).map { ("Wen\($0).ttf", variant(bytes(wenkai), $0)) })
    let editor = app.editor(for: ids[0])!
    await editor.load()
    await editor.previewSettled()
    emit("model.loaded", [:])
    for index in 0..<8 {
        editor.draft.emboldenWeight = Double(12 + index)
        editor.draft.s2t = RecipeDraft.defaultS2T
        let stall = MainStall()
        let clock = ContinuousClock()
        let start = clock.now
        editor.startBuild()
        await editor.buildSettled()
        var values = stall.stop()
        values["ms"] = round1((clock.now - start).milliseconds)
        values["review"] = editor.review.items.count
        values["run"] = index + 1
        emit("model.build", values)
    }
    let out = root.appendingPathComponent("out.ttf")
    let stall = MainStall()
    let clock = ContinuousClock()
    let start = clock.now
    let check = await editor.writeExport(to: out)
    var values = stall.stop()
    values["ms"] = round1((clock.now - start).milliseconds)
    values["mismatches"] = check?.mismatches.count ?? -1
    values["problem"] = editor.exportProblem ?? ""
    emit("model.export", values)

    // The review as its grid drives it.
    editor.draft.emboldenWeight = 30
    editor.startBuild()
    await editor.buildSettled()
    let probe = MainStall()
    let probeStart = clock.now
    await editor.findBorrowCandidates()
    var found = probe.stop()
    found["ms"] = round1((clock.now - probeStart).milliseconds)
    found["fonts"] = editor.borrowCandidates.count
    emit("review.findBorrow", found)
    let items = editor.review.items
    let (_, menusMs) = time { for item in items.prefix(200) { _ = editor.borrowCandidates(for: item) } }
    let (_, staleMs) = time { for _ in 0..<20 { _ = editor.outcomeIsStale } }
    emit("review.cell", ["items": items.count, "menuMsEach": menusMs / 200, "staleMsEach": staleMs / 20])
    var worst = 0.0
    var total = 0.0
    for item in items.prefix(1000) {
        let (_, ms) = time { editor.setDecision(.skip, for: item) }
        worst = max(worst, ms)
        total += ms
    }
    emit("review.decide", ["count": min(1000, items.count), "totalMs": round1(total), "worstMs": worst])
    let (_, staleManyMs) = time { for _ in 0..<20 { _ = editor.outcomeIsStale } }
    let (_, listMs) = time { for item in items { _ = editor.decision(for: item) } }
    emit("review.afterDecisions", ["staleMsEach": staleManyMs / 20, "decisionsMs": listMs])
    let (_, borrowMs) = time {
        for item in items.dropFirst(1000).prefix(200) {
            guard let font = editor.borrowCandidates(for: item).first else { continue }
            editor.setDecision(.borrow(RecipeDraft.BorrowedFont(sha256: font.id, fileName: font.fileName)), for: item)
        }
    }
    await editor.secondFontsSettled()
    await editor.previewSettled()
    emit("review.borrow", ["ms": borrowMs, "problem": editor.previewProblem ?? ""])
    try? FileManager.default.removeItem(at: root)
}

@MainActor
func phaseGlyphEditor() async {
    for name in ["CrimsonText-Regular.ttf", kai, "Literata-VF.ttf"] {
        let (app, ids, root) = await makeApp([(name, bytes(name))])
        let editor = app.editor(for: ids[0])!
        await editor.load()
        await editor.previewSettled()
        let (created, initMs) = time { GlyphEditorModel(editor: editor) }
        let model = created!
        let (_, selectMs) = time { for group in model.groups { for character in group.characters { model.select(character) } } }
        emit("glyph.open", ["font": name, "initMs": initMs, "characters": model.groups.flatMap(\.characters).count, "selectAllMs": selectMs])
        // Redraw every letter, then drag one node.
        for group in model.groups {
            for character in group.characters {
                model.select(character)
                model.setAdvance((model.working?.advance ?? 500) + 7)
            }
        }
        model.select("g")
        await model.previewSettled()
        model.beginDrag(GlyphEditorModel.Target(contour: 0, index: 0, part: .node))
        let stall = MainStall()
        let cpu = cpuSeconds()
        var worst = 0.0
        for index in 0..<180 {
            let (_, ms) = time { model.drag(by: index % 40, index % 25) }
            worst = max(worst, ms)
            try? await Task.sleep(for: .milliseconds(16))
        }
        let (_, endMs) = time { model.endDrag() }
        let clock = ContinuousClock()
        let start = clock.now
        await model.previewSettled()
        var values = stall.stop()
        values["font"] = name
        values["edited"] = model.editedCount
        values["dragMaxMs"] = worst
        values["endMs"] = endMs
        values["stripMs"] = round1((clock.now - start).milliseconds)
        values["cpuS"] = round1(cpuSeconds() - cpu)
        emit("glyph.drag", values)
        let before = footprint().current
        for index in 0..<2000 { model.setAdvance(500 + index % 100) }
        await editor.previewSettled()
        emit("glyph.undo2000", ["font": name, "grewMB": round1(footprint().current - before)])
        let (_, undoMs) = time { while model.canUndo { model.undo() } }
        emit("glyph.undoAll", ["font": name, "ms": undoMs])
        try? FileManager.default.removeItem(at: root)
    }
}

@MainActor
func phaseStyleSet() async {
    let files = ["CrimsonText-Regular.ttf", "CrimsonText-Italic.ttf", "CrimsonText-Bold.ttf", "CrimsonText-BoldItalic.ttf"]
    for names in [files, ["Literata-VF.ttf"], ["Inter-VF.ttf"]] {
        let (app, ids, root) = await makeApp(names.map { ($0, bytes($0)) })
        let editor = app.editor(for: ids[0])!
        await editor.load()
        editor.draft.emboldenWeight = 12
        editor.draft.widen = true
        await editor.previewSettled()
        let set = app.styleSet(for: editor)
        let clock = ContinuousClock()
        var start = clock.now
        await set.search()
        let searchMs = round1((clock.now - start).milliseconds)
        let stall = MainStall()
        start = clock.now
        let ok = await set.buildIfNeeded(draft: editor.draft, rightsConfirmed: true)
        let buildMs = round1((clock.now - start).milliseconds)
        let out = root.appendingPathComponent("out", isDirectory: true)
        try? FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        start = clock.now
        let checks = await set.writeExport(to: out, text: editor.sampleText)
        var values = stall.stop()
        values["font"] = names[0]
        values["sources"] = set.sources.count
        values["searchMs"] = searchMs
        values["buildMs"] = buildMs
        values["exportMs"] = round1((clock.now - start).milliseconds)
        values["ok"] = ok
        values["files"] = checks?.count ?? -1
        emit("styleSet", values)
        let (_, staleMs) = time { for _ in 0..<20 { _ = set.isStale(draft: editor.draft) } }
        emit("styleSet.stale", ["msEach": staleMs / 20])
        try? FileManager.default.removeItem(at: root)
    }
}

/// Serves a body from memory, so the download measures the app, not a network.
final class StubProtocol: URLProtocol {
    nonisolated(unsafe) static var body = Data()
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        let response = HTTPURLResponse(
            url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["Content-Length": "\(StubProtocol.body.count)"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        var offset = 0
        while offset < StubProtocol.body.count {
            let end = min(offset + 65_536, StubProtocol.body.count)
            client?.urlProtocol(self, didLoad: StubProtocol.body.subdata(in: offset..<end))
            offset = end
        }
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

@MainActor
func phaseDownload() async {
    let configuration = URLSessionConfiguration.ephemeral
    configuration.protocolClasses = [StubProtocol.self]
    let fetcher = Fetcher(session: URLSession(configuration: configuration))
    let url = URL(string: "https://example.invalid/font.ttf")!
    let data = bytes(kai)
    for copies in [1, 4] {
        StubProtocol.body = (0..<copies).reduce(into: Data()) { all, _ in all.append(data) }
        let stall = MainStall()
        let cpu = cpuSeconds()
        let clock = ContinuousClock()
        let start = clock.now
        let hops = OSAllocatedUnfairLock(initialState: 0)
        let received = try! await fetcher.data(from: url) { _, _ in hops.withLock { $0 += 1 } }
        var values = stall.stop()
        values["bytes"] = received.count
        values["ms"] = round1((clock.now - start).milliseconds)
        values["cpuS"] = round1(cpuSeconds() - cpu)
        values["progressCalls"] = hops.withLock { $0 }
        emit("download", values)
    }
    let zips = (try? FileManager.default.contentsOfDirectory(at: fixtures, includingPropertiesForKeys: nil)) ?? []
    for zip in zips where zip.pathExtension == "zip" {
        let archive = try! Data(contentsOf: zip)
        let (members, listMs) = time { try! FontArchive.fonts(in: archive) }
        let (_, extractMs) = time { for member in members { _ = try! FontArchive.extract(member.path, from: archive) } }
        emit("zip", ["file": zip.lastPathComponent, "members": members.count, "listMs": listMs, "extractMs": extractMs])
    }
}

/// Nothing asked for: the process must use no CPU.
@MainActor
func phaseIdle() async {
    let (app, ids, root) = await makeApp([(kai, bytes(kai))])
    let editor = app.editor(for: ids[0])!
    await editor.load()
    editor.draft.emboldenWeight = 12
    editor.startBuild()
    await editor.buildSettled()
    await editor.previewSettled()
    await editor.draftSettled()
    let cpu = cpuSeconds()
    try? await Task.sleep(for: .seconds(10))
    emit("idle", ["seconds": 10, "cpuS": cpuSeconds() - cpu])
    // Cards flipped for a long session: memory must level off.
    for round in 1...10 {
        for index in 0..<20 {
            editor.draft.emboldenWeight = Double(1 + index)
            editor.draft.s2t = index % 2 == 0 ? RecipeDraft.defaultS2T : nil
            editor.draft.pseudoVertical = index % 3 == 0 ? PseudoVerticalOptions(punctuation: .centered) : nil
            await editor.previewSettled()
        }
        emit("soak", ["previews": round * 20])
    }
    try? FileManager.default.removeItem(at: root)
}

emit("start", ["phase": arguments[1], "cores": ProcessInfo.processInfo.activeProcessorCount])
switch arguments[1] {
case "load": try phaseLoad()
case "build": try phaseBuild()
case "import": await phaseImport()
case "switch": await phaseSwitch()
case "switch-built": await phaseSwitchBuilt()
case "sliders": await phaseSliders()
case "text": await phaseText()
case "model": await phaseBuildModel()
case "glyph": await phaseGlyphEditor()
case "styles": await phaseStyleSet()
case "download": await phaseDownload()
case "idle": await phaseIdle()
default:
    print("unknown phase \(arguments[1])")
    exit(2)
}
emit("end", ["phase": arguments[1], "cpuS": round1(cpuSeconds())])
