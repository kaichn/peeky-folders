// Checks for the file readers and the browser view, run with `./build.sh test`.
// Builds real archives, disk images and packages in a temporary folder. Shows no windows.
import AppKit

setvbuf(stdout, nil, _IOLBF, 0)
var failures = 0
func check(_ ok: Bool, _ what: String) {
    print(ok ? "  ✓" : "  ✗ FAILED:", what)
    if !ok { failures += 1 }
}
func fails(_ what: String, _ body: () throws -> Void) {
    do { try body(); check(false, what) } catch { check(true, what) }
}

let fm = FileManager.default
let tmp = fm.temporaryDirectory.appendingPathComponent("peeky-\(UUID().uuidString)")
try fm.createDirectory(at: tmp, withIntermediateDirectories: true)

@discardableResult
func sh(_ script: String) -> Bool {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/bin/bash")
    p.arguments = ["-ec", script]
    p.currentDirectoryURL = tmp
    p.standardOutput = FileHandle.nullDevice
    try! p.run(); p.waitUntilExit()
    return p.terminationStatus == 0
}
func file(_ name: String) -> URL { tmp.appendingPathComponent(name) }
func flat(_ e: Entry, _ prefix: String = "") -> [String: Int64?] {
    var out: [String: Int64?] = [:]
    for c in e.children ?? [] {
        out.updateValue(c.size, forKey: prefix + c.name)
        out.merge(flat(c, prefix + c.name + "/")) { a, _ in a }
    }
    return out
}
func wait(_ seconds: Double = 10, until done: () -> Bool) -> Bool {
    let end = Date().addingTimeInterval(seconds)
    while !done(), Date() < end { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
    return done()
}
func le<T: FixedWidthInteger>(_ d: inout Data, _ o: Int, _ v: T) { withUnsafeBytes(of: v.littleEndian) { d.replaceSubrange(o..<o + $0.count, with: $0) } }
func be<T: FixedWidthInteger>(_ d: inout Data, _ o: Int, _ v: T) { withUnsafeBytes(of: v.bigEndian) { d.replaceSubrange(o..<o + $0.count, with: $0) } }

/// A UDIF chunk table with one chunk.
func table(type: UInt32 = 1, start: UInt64 = 0, sectors: UInt64, count: UInt64? = nil, length: UInt64) -> Data {
    var t = Data(count: 244)
    t.replaceSubrange(0..<4, with: Data("mish".utf8))
    be(&t, 16, count ?? sectors); be(&t, 200, UInt32(1))
    be(&t, 204, type); be(&t, 212, start); be(&t, 220, sectors); be(&t, 236, length)
    return t
}

print("Archives")
check(ArchiveReader.repairEncoding("Año nº 1.pdf") == "Año nº 1.pdf", "correct accented names stay as they are")
check(ArchiveReader.repairEncoding("Größe 20°C «x».txt") == "Größe 20°C «x».txt", "symbols in names stay as they are")
check(ArchiveReader.repairEncoding("Gr├╝├ƒe.txt") == "Grüße.txt", "garbled UTF-8 names are still repaired")
sh("mkdir -p z/1/11/1 z/ab/cab z/test/test && echo x > z/1/11/1/f && echo x > z/ab/cab/c && (cd z && zip -qr ../n.zip .)")
let nested = flat(try ArchiveReader.list(url: file("n.zip"), showHidden: false))
check(["1/11/1/f", "ab/cab/c", "test/test"].allSatisfy { nested.keys.contains($0) }, "repeating paths in a zip are kept")
let deep = ArchiveReader.buildTree([.init(path: String(repeating: "a/", count: 5000) + "f", isDir: false, size: 1, mtime: nil),
                                    .init(path: "ok", isDir: false, size: 1, mtime: nil)], rootName: "r", showHidden: false)
check(deep.children?.map(\.name) == ["ok"], "absurdly deep paths are skipped")
let huge = ArchiveReader.buildTree(["a", "b"].map { .init(path: $0, isDir: false, size: .max, mtime: nil) }, rootName: "r", showHidden: false)
check(huge.size == .max, "absurd sizes don't overflow")
sh("head -c 3000000 /dev/urandom > big.bin && gzip -k big.bin && head -c 1500000 big.bin.gz > cut.bin.gz")
check(flat(try ArchiveReader.list(url: file("big.bin.gz"), showHidden: false))["big.bin"] == 3_000_000, "size of a gz file")
check(flat(try ArchiveReader.list(url: file("cut.bin.gz"), showHidden: false))["cut.bin"] == .some(nil), "a truncated gz has no size")
fails("a cancelled listing stops") { _ = try ArchiveReader.list(url: file("n.zip"), showHidden: false) { true } }

print("Disk images")
sh("""
mkdir -p src/sub && head -c 5000 /dev/zero > src/one && ln src/one src/two && ln src/one src/sub/three
echo hello > src/A:B.txt && head -c 500000 /dev/zero > plain && ditto --hfsCompression plain src/packed
hdiutil create -quiet -fs APFS -srcfolder src -format ULFO apfs.dmg
hdiutil create -quiet -fs HFS+ -srcfolder src -format UDZO hfs.dmg
hdiutil create -quiet -fs HFS+ -srcfolder src -format UDRO raw.dmg
""")
for name in ["apfs.dmg", "hfs.dmg", "raw.dmg"] {
    let f = flat(try DiskImageReader.read(file(name), showHidden: false).0)
    check(["one", "two", "sub/three"].allSatisfy { f[$0] == 5000 }, "\(name): every hard link is listed with its size")
    check(f["A:B.txt"] == 6, "\(name): a name with a slash is one file")
    check(f["packed"].map { $0 != 0 } == true, "\(name): a compressed file isn't shown as empty")
}
try Data(repeating: 1, count: 1 << 16).write(to: file("raw"))
let raw = try FileHandle(forReadingFrom: file("raw"))
func partition(_ t: Data, _ offset: UInt64 = 0) throws -> PartitionReader { try PartitionReader(file: raw, table: t, dataForkOffset: offset) }
fails("absurd chunk start") { _ = try partition(table(start: 1 << 60, sectors: 8, length: 4096)) }
fails("absurd data offset") { _ = try partition(table(sectors: 8, length: 4096), .max) }
fails("absurd sector count") { _ = try partition(table(sectors: 8, count: 1 << 60, length: 4096)) }
fails("absurd compressed chunk") { _ = try partition(table(type: 0x8000_0005, sectors: 1 << 40, length: 4096)) }
let zeros = try partition(table(type: 0, sectors: 1 << 30, length: 0)).read(1 << 38, 4096)
check(zeros == Data(count: 4096), "a 512 GB empty chunk is read piece by piece")

// An APFS object map whose tree node points to itself 16 times.
var loop = Data(count: 4096 * 3)
le(&loop, 32, UInt32(0x4253_584E)); le(&loop, 36, UInt32(4096)); le(&loop, 160, UInt64(1))
le(&loop, 4096 + 48, UInt64(2))
let node = 8192
le(&loop, node + 32, UInt16(5)); le(&loop, node + 34, UInt16(1)); le(&loop, node + 36, UInt32(16)); le(&loop, node + 42, UInt16(64))
for i in 0..<16 { le(&loop, node + 56 + i * 4 + 2, UInt16(8)) }
le(&loop, node + 4096 - 40 - 8, UInt64(2))
try loop.write(to: file("loop"))
let loopReader = try PartitionReader(file: FileHandle(forReadingFrom: file("loop")), table: table(sectors: 24, length: 12288), dataForkOffset: 0)
fails("a looping APFS tree ends") { _ = try APFSReader(loopReader).items() }

print("Installer packages")
sh("mkdir bomsrc && mkfile -n 5g bomsrc/large && echo hi > bomsrc/small && mkbom bomsrc t.bom && rm -rf bomsrc")
let bom = Dictionary(try BomReader.items(Data(contentsOf: file("t.bom"))).map { ($0.path, $0.size) }) { a, _ in a }
check(bom["./large"] == 5 << 30 && bom["./small"] == 3, "sizes above 4 GB are right")
sh("mkdir -p pk && echo hi > pk/f && pkgbuild --quiet --root pk --identifier a.b --install-location /Applications ok.pkg")
check(flat(try PackageReader.read(file("ok.pkg"), showHidden: false).0)["Applications/f"] == 3, "a normal package lists its files")

print("Browser")
_ = NSApplication.shared
NSApp.setActivationPolicy(.prohibited)
let settings = Settings.shared
settings.calculateFolderSizes = true; settings.viewMode = 0; settings.showHidden = false
settings.sortKey = "size"; settings.sortAscending = false; settings.foldersOnTop = false
sh("""
mkdir -p f/a f/b f/c f/locked f/many && head -c 1000 /dev/zero > f/a/x && head -c 900000 /dev/zero > f/b/x && head -c 50000 /dev/zero > f/c/x
echo x > f/locked/x && chmod 000 f/locked && cd f/many && seq 1 5000 | xargs touch
""")
func outline(in v: NSView) -> NSOutlineView? { v as? NSOutlineView ?? v.subviews.lazy.compactMap(outline(in:)).first }
func labels(in v: NSView) -> [String] { (v.isHidden ? [] : [(v as? NSTextField)?.stringValue].compactMap { $0 }) + v.subviews.flatMap(labels(in:)) }
let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 860, height: 560), styleMask: [.borderless], backing: .buffered, defer: false)
let browser = BrowserView(frame: NSRect(x: 0, y: 0, width: 860, height: 560))
window.contentView = browser
let list = outline(in: browser)!
func rows() -> [String] { (0..<list.numberOfRows).compactMap { (list.item(atRow: $0) as? Entry)?.name } }

browser.load(url: file("f"))
check(wait { rows().prefix(3) == ["b", "c", "a"] }, "folders are sorted by size once sizes are known: \(rows())")
let locked = (0..<list.numberOfRows).compactMap { list.item(atRow: $0) as? Entry }.first { $0.name == "locked" }!
check(locked.size == nil, "an unreadable folder has no size")
let many = (0..<list.numberOfRows).compactMap { list.item(atRow: $0) as? Entry }.first { $0.name == "many" }!
let began = Date()
list.expandItem(many)
let blocked = Date().timeIntervalSince(began)
check(blocked < 0.2, "opening a folder with 5,000 files doesn't block (\(Int(blocked * 1000)) ms)")
check(wait { list.numberOfRows > 5000 } && list.isItemExpanded(many), "and its files appear")

browser.load(url: file("f/locked"))
_ = wait(3) { labels(in: browser).contains { $0.contains("permission") } }
check(!labels(in: browser).contains("This folder is empty."), "an unreadable folder isn't called empty")

// A slow archive, then a folder: the folder must stay.
sh("""
/usr/bin/python3 -c "
import tarfile
with tarfile.open('slow.tar.gz', 'w:gz', compresslevel=1) as t:
    for i in range(60000): t.addfile(tarfile.TarInfo('s/%d' % i))"
""")
var finished = 0
browser.load(url: file("slow.tar.gz")) { _ in finished += 1 }
browser.load(url: file("f")) { _ in finished += 1 }
check(wait(30) { finished == 2 } && rows().contains("b"), "an older, slower load doesn't replace a newer one")

browser.load(url: URL(fileURLWithPath: "/System/Applications/Calculator.app"))
check(wait { rows().contains("MacOS") }, "apps open at their first real level")

print("Usage count")
let sent: [UsageCount.Signal: String] = [.install: "2026-11-30", .day: "2026-12-26", .month: "2026-12-01"]
check(UsageCount.due(today: "2026-12-27") { _ in nil } == [.install, .day, .month], "a new install sends all three")
check(UsageCount.due(today: "2026-12-26") { sent[$0] } == [], "nothing twice on one day")
check(UsageCount.due(today: "2026-12-27") { sent[$0] } == [.day], "a new day sends only the day")
check(UsageCount.due(today: "2027-01-01") { sent[$0] } == [.day, .month], "a new month sends day and month")
check(!UsageCount.enabled, "off by default")

sh("chmod 700 f/locked")
try? fm.removeItem(at: tmp)
print(failures == 0 ? "All checks passed" : "\(failures) FAILED")
exit(failures == 0 ? 0 : 1)
