import Foundation

struct CopyStep {
    var from: Location
    var to: String            // destination folder (full path)
    var toHost: HostID
    var list: String?         // name of a list file in the job folder; nil = whole folder
    var backup: String        // recycle folder on the receiving side for overwritten files
    var update: Bool          // never overwrite newer destination files
    var flat = false          // Ingest: listed card files land directly in `to`, checked by file name
    var card: String? = nil   // Ingest: card name for the ledger
}

struct RecycleStep {
    var host: HostID
    var root: String          // folder the list is relative to (or the folder to recycle)
    var dest: String
    var list: String?         // nil = recycle `root` itself
    var contents = false      // recycle everything inside `root` (for a share root, which can't move itself)
}

/// Retire: files copied into a staging folder, then placed beside the live ones as "name<suffix>.ext".
struct BesideStep {
    var host: HostID
    var staging: String
    var dest: String
    var suffix: String
    var list: String          // list file in the job folder
}

/// Retire: before recycling, the stale folder must still match what was checked.
struct RetireCheck {
    var host: HostID
    var root: String
    var expected: [String: FileEntry]
}

struct JobSpec {
    var id: String
    var title: String
    var runner: HostID
    var copies: [CopyStep] = []
    var recycles: [RecycleStep] = []
    var verify: Bool = true
    var totalFiles: Int = 0
    var totalBytes: Int64 = 0
    var lists: [String: [String]] = [:]
    /// Verify Folder job: folder (on `runner`) to check against its ASC MHL history.
    var verifyFolder: String?
    /// Empty job: absolute paths inside a _NAS Mover Recycle folder to delete permanently.
    var purge: [String] = []
    /// Checksum job: MD5 every file in both folders.
    var audit: (a: Location, b: Location)?
    var beside: BesideStep?
    var retireCheck: RetireCheck?
    /// Ingest: the shoot folder; verified card files are recorded in the ingest ledger.
    var ingestShoot: String?
    /// Card check job: card files to look for (by name and MD5) in `search`.
    var cardCheck: (card: Card, list: String, search: Location)?

    /// The NAS boxes this job reads or writes. Jobs that share one run one after another (see QUEUE_KEYS in runner.sh).
    /// Emptying the recycle bin is quick and never waits.
    var queueKeys: [HostID] {
        guard purge.isEmpty else { return [] }
        var h = Set<HostID>()
        for c in copies { h.insert(c.from.host); h.insert(c.toHost) }
        for r in recycles { h.insert(r.host) }
        if let (a, b) = audit { h.insert(a.host); h.insert(b.host) }
        if let b = beside { h.insert(b.host) }
        if let r = retireCheck { h.insert(r.host) }
        if cardCheck != nil || ingestShoot != nil { h.insert(.qnap) }
        if h.isEmpty { h.insert(runner) }
        return h.map { $0 }.sorted { $0.rawValue < $1.rawValue }
    }
}

struct FileEntry {
    var size: Int64
    var mtime: Int64
}

enum NAS {
    static var settings: AppSettings { .shared }
    private static var homes: [HostID: String] = [:]

    static func target(_ h: HostID) -> String { settings.target(h) }

    /// Forget cached NAS home folders (after the connection settings change).
    static func resetCache() { homes = [:] }

    /// Jobs run on the QNAP whenever it's involved (it holds the key to the UNAS).
    static func runner(_ a: HostID, _ b: HostID) -> HostID { (a == .qnap || b == .qnap) ? .qnap : .unas }

    static let rsh = "ssh -o BatchMode=yes -o ServerAliveInterval=30 -c aes128-gcm@openssh.com"

    /// rsync path for `path` on `host`, as seen from `runner` (unquoted).
    /// Remote paths are backslash-escaped rather than sent with -s: the UNAS runs rsync through
    /// rrsync (unas-gate.sh), which must see the paths, and escaping also works without the gate.
    static func spec(_ host: HostID, _ path: String, runner: HostID) -> String {
        host == runner ? path : settings.unasFromQnap + ":" + rsyncEscape(path)
    }

    static func rsyncEscape(_ path: String) -> String {
        let special = Set(" !\"#$&'()*,;<=>?[\\]^`{|}~")
        var out = ""
        for c in path { if special.contains(c) { out.append("\\") }; out.append(c) }
        return out
    }

    // MARK: Setup

    /// Uploads the runner script and exclude list; returns the NAS-side home folder.
    @discardableResult
    static func ensureInstalled(_ h: HostID) async throws -> String {
        if let home = homes[h] { return home }
        guard let runner = Bundle.main.url(forResource: "runner", withExtension: "sh"),
              let excludes = Bundle.main.url(forResource: "excludes", withExtension: "txt"),
              let helper = Bundle.main.url(forResource: "nm-helper", withExtension: "sh") else {
            throw SSHError(message: "App resources are missing (runner.sh / excludes.txt / nm-helper.sh).")
        }
        let t = target(h)
        // Write to a temp file and rename: a running job keeps reading its own copy of the old script.
        _ = try await SSH.check(t, "mkdir -p ~/.nasmover/jobs ~/.nasmover/tmp && cat > ~/.nasmover/runner.sh.new && mv ~/.nasmover/runner.sh.new ~/.nasmover/runner.sh", stdin: try Data(contentsOf: runner))
        _ = try await SSH.check(t, "cat > ~/.nasmover/excludes.txt.new && mv ~/.nasmover/excludes.txt.new ~/.nasmover/excludes.txt", stdin: try Data(contentsOf: excludes))
        _ = try await SSH.check(t, "cat > ~/.nasmover/nm-helper.sh.new && mv ~/.nasmover/nm-helper.sh.new ~/.nasmover/nm-helper.sh", stdin: try Data(contentsOf: helper))
        let home = try await SSH.check(t, "echo $HOME").trimmingCharacters(in: .whitespacesAndNewlines)
        // Jobs on the QNAP reach the UNAS with the QNAP's key: make sure that key is still locked
        // down (a UNAS firmware update could undo it) and the UNAS side has the helper and gate.
        if h == .qnap && settings.isConfigured { try await secureUnasLink() }
        homes[h] = home
        return home
    }

    /// Installs nm-helper.sh and unas-gate.sh on the UNAS (with the Mac's own key) and restricts the
    /// QNAP's key in the UNAS's authorized_keys to: the QNAP's address, no terminal or forwarding,
    /// and the gate as its only command. Idempotent; the file is only rewritten when it changes.
    static func secureUnasLink() async throws {
        guard let helper = Bundle.main.url(forResource: "nm-helper", withExtension: "sh"),
              let gate = Bundle.main.url(forResource: "unas-gate", withExtension: "sh") else {
            throw SSHError(message: "App resources are missing (nm-helper.sh / unas-gate.sh).")
        }
        let u = target(.unas), q = target(.qnap)
        _ = try await SSH.check(u, "mkdir -p ~/.nasmover && chmod 700 ~/.nasmover && cat > ~/.nasmover/nm-helper.sh.new && mv ~/.nasmover/nm-helper.sh.new ~/.nasmover/nm-helper.sh", stdin: try Data(contentsOf: helper))
        _ = try await SSH.check(u, "cat > ~/.nasmover/unas-gate.sh.new && chmod 700 ~/.nasmover/unas-gate.sh.new && mv ~/.nasmover/unas-gate.sh.new ~/.nasmover/unas-gate.sh", stdin: try Data(contentsOf: gate))
        // First install only: every current share is writable, so nothing that worked before stops working.
        _ = try await SSH.check(u, "[ -f ~/.nasmover/writable-shares ] || for d in /volume/*/.srv/.unifi-drive/*/.data; do basename \"$(dirname \"$d\")\"; done > ~/.nasmover/writable-shares; exit 0")
        let qpub = try await SSH.check(q, "cat ~/.ssh/id_ed25519.pub").trimmingCharacters(in: .whitespacesAndNewlines)
        let unasIP = settings.unasFromQnap.split(separator: "@").last.map(String.init) ?? settings.unasFromQnap
        let ip = try await SSH.check(q, "ip route get \(shq(unasIP)) 2>/dev/null | sed -n 's/.* src \\([0-9.]*\\).*/\\1/p' | head -1")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard ip.split(separator: ".").count == 4, ip.allSatisfy({ $0.isNumber || $0 == "." }) else {
            throw SSHError(message: "Couldn't tell which address the QNAP uses to reach the UNAS.")
        }
        let lock = """
        K=$(cat); set -- $K; B=$2; [ -n "$B" ] || exit 1
        L="from=\\"\(ip)\\",restrict,command=\\"$HOME/.nasmover/unas-gate.sh\\" $K"
        cd ~/.ssh && touch authorized_keys || exit 1
        awk -v b="$B" -v l="$L" '{ hit = 0; for (i = 1; i <= NF; i++) if ($i == b) hit = 1; if (hit) { if (!d) print l; d = 1 } else print } END { if (!d) print l }' authorized_keys > authorized_keys.nm-new || exit 1
        if cmp -s authorized_keys authorized_keys.nm-new; then rm -f authorized_keys.nm-new; exit 0; fi
        [ -f authorized_keys.nasmover-orig ] || cp -p authorized_keys authorized_keys.nasmover-orig
        chmod 600 authorized_keys.nm-new && mv authorized_keys.nm-new authorized_keys
        """
        _ = try await SSH.check(u, lock, stdin: Data((qpub + "\n").utf8))
    }

    // MARK: Browsing

    static func shares(_ h: HostID) async throws -> [Share] {
        let conf = h == .qnap ? "/etc/config/smb.conf" : "/etc/samba/share.conf"
        // The QNAP's recycle-bin retention lives in its own section of uLinux.conf.
        let extra = h == .qnap ? "; echo '[[recycle policy]]'; sed -n '/^\\[Network Recycle Bin\\]/,/^\\[/p' /etc/config/uLinux.conf" : ""
        let text = try await SSH.check(target(h), "cat \(conf)\(extra)")
        // Collect each section's settings first: the recycle-bin lines come after `path`.
        var sections: [(name: String, keys: [String: String])] = []
        var policy: [String: String] = [:]
        var inPolicy = false
        for raw in text.split(separator: "\n") {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line == "[[recycle policy]]" { inPolicy = true; continue }
            if line.hasPrefix("[") && line.hasSuffix("]") {
                if !inPolicy { sections.append((String(line.dropFirst().dropLast()), [:])) }
                continue
            }
            guard let eq = line.firstIndex(of: "=") else { continue }
            let key = line[..<eq].trimmingCharacters(in: .whitespaces).lowercased()
            let value = line[line.index(after: eq)...].trimmingCharacters(in: .whitespaces)
            if inPolicy { policy[key] = value } else if !sections.isEmpty { sections[sections.count - 1].keys[key] = value }
        }
        var retention: String?
        if policy["enable"] == "TRUE" {
            let time = policy["clean time"] ?? "its daily clean-up"
            retention = policy["reten day enable"] == "TRUE"
                ? "The QNAP permanently erases recycle-bin items older than \(policy["reten day"] ?? "?") days every day at \(time) — judged by each file's own date, so older footage is erased at the next \(time)."
                : "The QNAP keeps recycle-bin items until you empty it."
        }
        var result: [Share] = []
        for (name, keys) in sections {
            guard let path = keys["path"] else { continue }
            var share = Share(host: h, name: name, path: path)
            switch h {
            case .qnap:
                if name == "global" || name.hasPrefix("Dev") && name.contains("Partition") || path.hasPrefix("/share/external") { continue }
                if keys["recycle bin"] == "yes", let retention { share.nasBin = path + "/@Recycle"; share.binRetention = retention }
            case .unas:
                guard path.contains("/.unifi-drive/"), path.hasSuffix("/.data"), !path.contains("%") else { continue }
                // UniFi Drive turns a share's recycle bin off by excluding everything.
                if keys["recycle:repository"] == "../.trashcan", keys["recycle:exclude"]?.hasPrefix("*") == false {
                    share.nasBin = (path as NSString).deletingLastPathComponent + "/.trashcan"
                }
            }
            result.append(share)
        }
        return result.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    static func folders(_ loc: Location) async throws -> [String] {
        let out = try await SSH.check(target(loc.host), "cd \(shq(loc.fullPath)) && find . -mindepth 1 -maxdepth 1 -type d")
        return out.split(separator: "\n")
            .map { String($0.dropFirst(2)) }
            .filter { !$0.hasPrefix(".") && !$0.hasPrefix("@") && $0 != "#recycle" && $0 != "ascmhl" && $0 != Share.recycleFolder }
            .sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    }

    /// Folders and files directly inside `loc` (hidden/system items left out).
    static func entries(_ loc: Location) async throws -> [Entry] {
        let cmd = "cd \(shq(loc.fullPath)) && { find . -mindepth 1 -maxdepth 1 -type d -exec stat -c 'D|0|%Y|%n' {} + ; find . -mindepth 1 -maxdepth 1 ! -type d -exec stat -c 'F|%s|%Y|%n' {} + ; } 2>/dev/null; true"
        let out = try await SSH.check(target(loc.host), cmd)
        return out.split(separator: "\n").compactMap { line -> Entry? in
            let f = line.split(separator: "|", maxSplits: 3, omittingEmptySubsequences: false)
            guard f.count == 4 else { return nil }
            var name = String(f[3])
            if name.hasPrefix("./") { name.removeFirst(2) }
            guard !name.hasPrefix("."), !name.hasPrefix("@"), name != "#recycle", name != Share.recycleFolder,
                  name != "Thumbs.db", name != "desktop.ini" else { return nil }
            let isDir = f[0] == "D"
            return Entry(name: name, isDir: isDir, size: isDir ? nil : Int64(f[1]),
                         modified: Date(timeIntervalSince1970: TimeInterval(f[2]) ?? 0))
        }
        .sorted { ($0.isDir ? 0 : 1, $0.name.lowercased()) < ($1.isDir ? 0 : 1, $1.name.lowercased()) }
    }

    /// Total size of each named item inside `loc` (du; can take a while for big folders).
    static func sizes(_ loc: Location, _ names: [String]) async throws -> [String: Int64] {
        guard !names.isEmpty else { return [:] }
        let args = names.map { shq("./" + $0) }.joined(separator: " ")
        // Lowest priority so browsing never slows a running job or backup (QNAP busybox has neither tool).
        let low = "N=; command -v nice >/dev/null && N='nice -n 19'; command -v ionice >/dev/null && N=\"ionice -c3 $N\"; "
        let out = try await SSH.check(target(loc.host), low + "cd \(shq(loc.fullPath)) && $N du -sk \(args) 2>/dev/null; true")
        var result: [String: Int64] = [:]
        for line in out.split(separator: "\n") {
            let f = line.split(separator: "\t", maxSplits: 1)
            guard f.count == 2, let kb = Int64(f[0]) else { continue }
            var name = String(f[1])
            if name.hasPrefix("./") { name.removeFirst(2) }
            result[name] = kb * 1024
        }
        return result
    }

    /// Moves the named items in `loc` into the share's own recycle bin when it has one turned on, else into
    /// _NAS Mover Recycle (instant either way: same disk). Returns where they went.
    @discardableResult
    static func moveToRecycle(_ loc: Location, _ names: [String]) async throws -> String {
        let dest: String, binRoot: String
        if let bin = loc.share.nasBin {
            // Same layout the NAS uses for SMB deletes (original folder path kept), so its own Restore works.
            dest = loc.rel.isEmpty ? bin : bin + "/" + loc.rel
            binRoot = bin
        } else {
            let f = DateFormatter()
            f.dateFormat = "yyyy-MM-dd_HHmmss"
            dest = loc.recycleDir(job: f.string(from: Date()) + "_deleted")
            binRoot = loc.share.recycleRoot
        }
        var script = "D=\(shq(dest))\ncd \(shq(loc.fullPath)) || exit 1\nmkdir -p \"$D\" || exit 1\nfail=0\n"
        // Never overwrite something already in the bin: name clashes become "Copy #2 of …", as the NAS does it.
        script += "put() { t=\"$D/$1\"; i=1; while [ -e \"$t\" ] || [ -L \"$t\" ]; do i=$((i + 1)); t=\"$D/Copy #$i of $1\"; done; mv \"./$1\" \"$t\"; }\n"
        for n in names {
            script += "put \(shq(n)) || fail=1\n"
        }
        if loc.host == .unas, !settings.unasOwner.isEmpty {
            // Folders mkdir created are root's; hand them to the UniFi Drive owner like everything else.
            script += "find \(shq(binRoot)) -user root -type d -exec chmod 770 {} + -exec chown -h \(shq(settings.unasOwner)) {} +\n"
        }
        script += "exit $fail\n"
        _ = try await SSH.check(target(loc.host), "sh -s", stdin: Data(script.utf8))
        return dest
    }

    /// Every share on `h` that has a _NAS Mover Recycle folder, with its size and top-level contents.
    static func recycleBins(_ h: HostID, shares: [Share]) async throws -> [RecycleBin] {
        var script = ""
        for s in shares {
            script += "R=\(shq(s.recycleRoot)); if [ -d \"$R\" ]; then echo \"@@ \(s.name.replacingOccurrences(of: "\n", with: " "))\"; du -sk \"$R\" | cut -f1; (cd \"$R\" && for i in * .[!.]*; do [ -e \"$i\" ] && du -sk \"./$i\"; done); fi\n"
        }
        let out = try await SSH.check(target(h), "sh -s", stdin: Data(script.utf8))
        var bins: [RecycleBin] = []
        var cur: RecycleBin?
        var expectTotal = false
        for raw in out.split(separator: "\n") {
            let line = String(raw)
            if line.hasPrefix("@@ ") {
                if let c = cur { bins.append(c) }
                let name = String(line.dropFirst(3))
                cur = shares.first { $0.name == name }.map { RecycleBin(share: $0, total: 0, items: []) }
                expectTotal = true
            } else if expectTotal {
                cur?.total = (Int64(line) ?? 0) * 1024
                expectTotal = false
            } else {
                let f = line.split(separator: "\t", maxSplits: 1)
                guard f.count == 2, let kb = Int64(f[0]) else { continue }
                var name = String(f[1])
                if name.hasPrefix("./") { name.removeFirst(2) }
                cur?.items.append((name, kb * 1024))
            }
        }
        if let c = cur { bins.append(c) }
        return bins.filter { !$0.items.isEmpty }
    }

    /// Permanently deletes items inside a recycle folder, as a job on that NAS (the runner refuses anything else).
    static func emptyRecycle(_ bin: RecycleBin, names: [String]) async throws {
        let id = newJobID("empty")
        let bytes = bin.items.filter { names.contains($0.name) }.reduce(Int64(0)) { $0 + $1.size }
        var job = JobSpec(id: id, title: "Empty: \(bin.share.host.name) › \(bin.share.name) › \(Share.recycleFolder)\(names.count == bin.items.count ? "" : " (\(names.count) item\(names.count == 1 ? "" : "s"))")",
                          runner: bin.share.host)
        job.purge = names.map { bin.path + "/" + $0 }
        job.totalFiles = names.count
        job.totalBytes = bytes
        job.verify = false
        try await start(job)
    }

    static func exists(_ h: HostID, _ path: String) async throws -> Bool {
        let r = try await SSH.run(target(h), "[ -e \(shq(path)) ]")
        return r.code == 0
    }

    static func volume(_ loc: Location) async throws -> Volume? {
        let out = try await SSH.check(target(loc.host), "df -Pk \(shq(loc.share.path)) | tail -1")
        let cols = out.split(separator: " ", omittingEmptySubsequences: true)
        guard cols.count >= 4, let size = Int64(cols[1]), let free = Int64(cols[3]) else { return nil }
        return Volume(host: loc.host, id: String(cols[0]), size: size * 1024, free: free * 1024)
    }

    static func freeBytes(_ loc: Location) async throws -> Int64? {
        let out = try await SSH.check(target(loc.host), "df -Pk \(shq(loc.share.path)) | tail -1")
        let cols = out.split(separator: " ", omittingEmptySubsequences: true)
        guard cols.count >= 4, let kb = Int64(cols[3]) else { return nil }
        return kb * 1024
    }

    // MARK: Preview

    /// Dry-runs copying `src` into `dstParent`, returning what would happen.
    static func preview(src: Location, dstParent: Location) async throws -> TransferPreview {
        let runner = runner(src.host, dstParent.host)
        let home = try await ensureInstalled(runner)
        let dst = dstParent.fullPath + "/" + src.displayName
        let s = shq(spec(src.host, src.fullPath + "/", runner: runner))
        let d = shq(spec(dstParent.host, dst + "/", runner: runner))
        @Sendable func cmd(_ update: Bool) -> String {
            "rsync -rlt -n \(update ? "-u" : "") --stats --exclude-from=\(shq(home + "/.nasmover/excludes.txt")) --out-format='%i|%l|%n' -e \(shq(rsh)) \(s) \(d)"
        }
        let t = target(runner)
        async let planned = SSH.run(t, cmd(true))
        async let full = SSH.run(t, cmd(false))
        async let dstVol = volume(dstParent)
        async let srcVol = volume(src)
        let (p, f) = try await (planned, full)
        for r in [p, f] where !dryRunOK(r) {
            throw SSHError(message: "Preview failed: " + r.err.trimmingCharacters(in: .whitespacesAndNewlines))
        }

        var pv = TransferPreview()
        var plannedPaths = Set<String>()
        for line in p.text.split(separator: "\n") {
            let parts = line.split(separator: "|", maxSplits: 2, omittingEmptySubsequences: false)
            if parts.count == 3 {
                let flags = parts[0]
                guard flags.count > 1, flags.dropFirst().first == "f" else { continue }
                let item = PreviewItem(path: String(parts[2]), size: Int64(parts[1]) ?? 0)
                plannedPaths.insert(item.path)
                if flags.contains("+++++++") { pv.newFiles.append(item) } else { pv.updatedFiles.append(item) }
            } else if line.hasPrefix("Number of files:") {
                pv.totalItems = firstNumber(in: line)
            } else if line.hasPrefix("Total file size:") {
                pv.totalBytes = Int64(firstNumber(in: line))
            }
        }
        for line in f.text.split(separator: "\n") {
            let parts = line.split(separator: "|", maxSplits: 2, omittingEmptySubsequences: false)
            guard parts.count == 3, parts[0].count > 1, parts[0].dropFirst().first == "f" else { continue }
            let path = String(parts[2])
            if !plannedPaths.contains(path) {
                pv.skippedNewer.append(PreviewItem(path: path, size: Int64(parts[1]) ?? 0))
            }
        }
        pv.dstVolume = try? await dstVol
        pv.srcVolume = try? await srcVol
        return pv
    }

    /// QNAP's rsync exits 1 with "main.c(2289)" after any dry run that finds work; the output is still complete.
    static func dryRunOK(_ r: CommandResult) -> Bool {
        r.code == 0 || r.code == 24 || (r.code == 1 && r.err.contains("main.c(2289)"))
    }

    private static func firstNumber(in line: Substring) -> Int {
        let afterColon = line.split(separator: ":", maxSplits: 1).last ?? ""
        let digits = afterColon.trimmingCharacters(in: .whitespaces).prefix { $0.isNumber || $0 == "," }
        return Int(digits.replacingOccurrences(of: ",", with: "")) ?? 0
    }

    // MARK: Jobs

    static func newJobID(_ kind: String) -> String {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd_HHmmss"
        return f.string(from: Date()) + "_" + kind
    }

    static func start(_ job: JobSpec) async throws {
        let home = try await ensureInstalled(job.runner)
        let t = target(job.runner)
        let dir = home + "/.nasmover/jobs/" + job.id
        _ = try await SSH.check(t, "mkdir -p \(shq(dir))")

        var env: [(String, String)] = [
            ("RUNNER", job.runner.rawValue),
            ("UNAS_SSH", settings.unasFromQnap),
            ("UNAS_OWNER", settings.unasOwner),
            ("STREAMS", String(max(1, settings.streams))),
            ("EXCLUDES", home + "/.nasmover/excludes.txt"),
            ("VERIFY", job.verify ? "1" : "0"),
        ]
        let keys = job.queueKeys
        if !keys.isEmpty { env.append(("QUEUE_KEYS", keys.map(\.rawValue).joined(separator: " "))) }
        if let vf = job.verifyFolder { env.append(("VF_PATH", vf)) }
        if !job.purge.isEmpty {
            env.append(("PURGE_LIST", dir + "/purge.list"))
        }
        if let (a, b) = job.audit {
            env += [("AUDIT_A_HOST", a.host.rawValue), ("AUDIT_A", a.fullPath),
                    ("AUDIT_B_HOST", b.host.rawValue), ("AUDIT_B", b.fullPath)]
        }
        if let s = job.beside {
            env += [("BESIDE_HOST", s.host.rawValue), ("BESIDE_STAGING", s.staging), ("BESIDE_DEST", s.dest),
                    ("BESIDE_SUFFIX", s.suffix), ("BESIDE_LIST", dir + "/" + s.list)]
        }
        if let r = job.retireCheck {
            env += [("RETIRE_HOST", r.host.rawValue), ("RETIRE_ROOT", r.root), ("RETIRE_EXPECT", dir + "/retire_expect.tsv")]
        }
        if let shoot = job.ingestShoot {
            env += [("INGEST_LEDGER", home + "/" + NAS.ledgerPath), ("INGEST_SHOOT", shoot)]
        }
        if let c = job.cardCheck {
            env += [("CC_ROOT", c.card.mount), ("CC_LIST", dir + "/" + c.list), ("CC_SEARCH", c.search.fullPath),
                    ("CC_SEARCH_NAME", c.search.breadcrumb), ("CC_CARD", c.card.name), ("INGEST_LEDGER", home + "/" + NAS.ledgerPath)]
        }
        for (i, c) in job.copies.enumerated() {
            let n = i + 1
            env += [
                ("COPY\(n)_FROM_HOST", c.from.host.rawValue),
                ("COPY\(n)_FROM", c.from.fullPath),
                ("COPY\(n)_TO_HOST", c.toHost.rawValue),
                ("COPY\(n)_TO", c.to),
                ("COPY\(n)_LIST", c.list.map { dir + "/" + $0 } ?? "ALL"),
                ("COPY\(n)_BACKUP", c.backup),
                ("COPY\(n)_UPDATE", c.update ? "1" : "0"),
                ("COPY\(n)_FLAT", c.flat ? "1" : "0"),
                ("COPY\(n)_CARD", c.card ?? ""),
            ]
        }
        for (i, r) in job.recycles.enumerated() {
            let n = i + 1
            env += [
                ("RECYCLE\(n)_HOST", r.host.rawValue),
                ("RECYCLE\(n)_ROOT", r.root),
                ("RECYCLE\(n)_DEST", r.dest),
                ("RECYCLE\(n)_LIST", r.contents ? "CONTENTS" : r.list.map { dir + "/" + $0 } ?? "SELF"),
            ]
        }
        let envText = env.map { "\($0.0)=\(shq($0.1))" }.joined(separator: "\n") + "\n"

        func put(_ name: String, _ text: String) async throws {
            _ = try await SSH.check(t, "cat > \(shq(dir + "/" + name))", stdin: Data(text.utf8))
        }
        try await put("job.env", envText)
        try await put("title", job.title + "\n")
        try await put("total", "\(job.totalFiles) \(job.totalBytes)\n")
        if !job.purge.isEmpty { try await put("purge.list", job.purge.joined(separator: "\n") + "\n") }
        if let r = job.retireCheck {
            try await put("retire_expect.tsv", r.expected.map { "\($0.value.size)\t\($0.value.mtime)\t\($0.key)" }.joined(separator: "\n") + "\n")
        }
        for (name, paths) in job.lists {
            try await put(name, paths.joined(separator: "\n") + "\n")
        }
        // Braces keep "&" on the runner alone; the outer shell exits at once so ssh (and Start) returns immediately.
        _ = try await SSH.check(t, "cd \(shq(dir)) && echo starting > state && { setsid sh \(shq(home + "/.nasmover/runner.sh")) \(shq(dir)) </dev/null >runner.out 2>&1 & }")
    }

    static func jobs(_ h: HostID) async throws -> [JobInfo] {
        let script = #"""
        cd ~/.nasmover/jobs 2>/dev/null || exit 0
        for d in */; do
          d=${d%/}
          [ -f "$d/job.env" ] || continue
          printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$d" "$(cat "$d/title" 2>/dev/null)" "$(cat "$d/state" 2>/dev/null)" \
            "$(cat "$d/phase" 2>/dev/null)" "$(cat "$d/result" 2>/dev/null)" "$(cat "$d/progress" 2>/dev/null)" \
            "$(cat "$d/total" 2>/dev/null)" "$(cat "$d/started" 2>/dev/null)" "$(cat "$d/finished" 2>/dev/null)" \
            "$(cat "$d/hprogress" 2>/dev/null)" "$(grep -c "^VERIFY='1'" "$d/job.env" 2>/dev/null)" "$(cat "$d/hbytes" 2>/dev/null)" \
            "$([ -f "$d/paused" ] && echo 1)"
        done
        """#
        let out = try await SSH.check(target(h), "sh -s", stdin: Data(script.utf8))
        return out.split(separator: "\n").compactMap { line in
            let c = line.split(separator: "\t", omittingEmptySubsequences: false).map(String.init)
            guard c.count >= 9 else { return nil }
            let prog = c[5].split(separator: " ")
            let tot = c[6].split(separator: " ")
            var state = c[2].isEmpty ? "starting" : c[2]
            if state == "starting" || state == "running" {
                // keep as-is; staleness is checked by `refreshStale`
            }
            if state.isEmpty { state = "unknown" }
            let hp = c.count > 9 ? c[9].split(separator: " ") : []
            return JobInfo(
                id: c[0], host: h, title: c[1], state: state, phase: c[3], result: c[4],
                doneFiles: Int(prog.first ?? "") ?? 0, doneBytes: Int64(prog.dropFirst().first ?? "") ?? 0,
                totalFiles: Int(tot.first ?? "") ?? 0, totalBytes: Int64(tot.dropFirst().first ?? "") ?? 0,
                started: Double(c[7]).map { Date(timeIntervalSince1970: $0) },
                finished: Double(c[8]).map { Date(timeIntervalSince1970: $0) },
                hashedFiles: Int(hp.first ?? "") ?? 0, hashTotal: Int(hp.dropFirst().first ?? "") ?? 0,
                verifyPending: c.count > 10 && c[10] == "1",
                verifySides: c.count > 11 ? c[11].split(separator: ",").compactMap { part in
                    let f = part.split(separator: ":")
                    guard f.count == 3, let h = HostID(rawValue: String(f[0])), let d = Int64(f[1]), let t = Int64(f[2]) else { return nil }
                    return (h, d, t)
                }.sorted { $0.host.rawValue < $1.host.rawValue } : [],
                paused: c.count > 12 && c[12] == "1"
            )
        }
    }

    /// Results of a checksum job for each side: path -> (MD5, size and date when it was read).
    /// Files that couldn't be read are simply absent.
    static func auditHashes(_ h: HostID, job id: String) async throws -> ChecksumResults {
        let dir = "~/.nasmover/jobs/" + shq(id)
        @Sendable func load(_ tag: String) async throws -> [String: ChecksumResults.Entry] {
            let hashes = try await SSH.check(target(h), "cat \(dir)/hash.\(tag)")
            let stats = try await SSH.check(target(h), "cat \(dir)/stat.\(tag)")
            var st: [Substring: FileEntry] = [:]
            for line in stats.split(separator: "\n") {
                let f = line.split(separator: "\t", maxSplits: 2, omittingEmptySubsequences: false)
                guard f.count == 3, let size = Int64(f[0]), let mt = Int64(f[1]) else { continue }
                st[f[2]] = FileEntry(size: size, mtime: mt)
            }
            var r: [String: ChecksumResults.Entry] = [:]
            for line in hashes.split(separator: "\n") {
                guard line.count > 33 else { continue }
                let path = line.dropFirst(33)
                guard let e = st[path] else { continue }
                r[String(path)] = .init(md5: String(line.prefix(32)), file: e)
            }
            return r
        }
        async let a = load("a")
        async let b = load("b")
        return try await ChecksumResults(a: a, b: b)
    }

    static func cancel(_ job: JobInfo) async throws {
        let dir = "~/.nasmover/jobs/" + shq(job.id)
        // A paused job can't act on TERM until it's running again.
        _ = try await SSH.run(target(job.host), "P=$(cat \(dir)/pid) || exit 0; rm -f \(dir)/paused; kill -CONT -$P 2>/dev/null; kill -TERM $P 2>/dev/null; exit 0")
    }

    /// Freezes every process of the job (rsync workers, hashing, the runner itself). Copies stay half-done and
    /// pick up where they were on Resume; the "paused" file lets jobs queued behind it start meanwhile.
    static func pause(_ job: JobInfo) async throws {
        let dir = "~/.nasmover/jobs/" + shq(job.id)
        _ = try await SSH.check(target(job.host), "P=$(cat \(dir)/pid) && kill -STOP -$P && touch \(dir)/paused && echo \"$(date '+%F %T') Paused\" >> \(dir)/events.log")
    }

    static func resume(_ job: JobInfo) async throws {
        let dir = "~/.nasmover/jobs/" + shq(job.id)
        _ = try await SSH.check(target(job.host), "P=$(cat \(dir)/pid) && rm -f \(dir)/paused && kill -CONT -$P && echo \"$(date '+%F %T') Resumed\" >> \(dir)/events.log")
    }

    /// A queued job stops waiting for the jobs ahead of it and starts within ~10 s.
    static func startNow(_ job: JobInfo) async throws {
        _ = try await SSH.check(target(job.host), "touch ~/.nasmover/jobs/\(shq(job.id))/startnow")
    }

    /// Creates `name` inside `parent` and returns it. UNAS folders go to the UniFi Drive owner, like copied ones.
    static func makeFolder(_ parent: Location, _ name: String) async throws -> Location {
        let path = parent.fullPath + "/" + name
        var script = "[ -e \(shq(path)) ] && { echo 'Something with that name is already there.' >&2; exit 1; }\n"
        if parent.host == .unas {
            script += "mkdir \(shq(path)) || exit 1\nchmod 770 \(shq(path))\n"
            if !settings.unasOwner.isEmpty { script += "chown \(shq(settings.unasOwner)) \(shq(path))\n" }
        } else {
            // Like folders made over SMB: rw for everyone.
            script += "umask 000\nmkdir \(shq(path)) || exit 1\n"
        }
        _ = try await SSH.check(target(parent.host), "sh -s", stdin: Data(script.utf8))
        return parent.child(name)
    }

    static func log(_ job: JobInfo) async throws -> String {
        let dir = "~/.nasmover/jobs/" + shq(job.id)
        let script = """
        cd \(dir) || exit 0
        echo "== Events =="; cat events.log 2>/dev/null
        echo; echo "== Result =="; cat result 2>/dev/null
        if [ -s runner.out ]; then echo; echo "== Runner output =="; tail -50 runner.out; fi
        for f in err.*; do [ -s "$f" ] && { echo; echo "== Errors ($f) =="; tail -50 "$f"; }; done
        for f in mismatch.*; do [ -s "$f" ] && { echo; echo "== Files that failed verification ($f) =="; head -200 "$f"; }; done
        for f in vf.problems vf.modified vf.new; do [ -s "$f" ] && { echo; echo "== $f =="; head -300 "$f"; }; done
        [ -s manifests ] && { echo; echo "== ASC MHL manifests written =="; cat manifests; }
        echo; echo "== Last files copied =="; cat log.* 2>/dev/null | tail -40
        """
        return try await SSH.check(target(job.host), "sh -s", stdin: Data(script.utf8))
    }

    static func deleteRecord(_ job: JobInfo) async throws {
        _ = try await SSH.check(target(job.host), "rm -rf ~/.nasmover/jobs/" + shq(job.id))
    }

    /// Summary of a folder's ASC MHL history: number of generations and when the latest was written.
    static func mhlHistory(_ loc: Location) async throws -> (generations: Int, latest: String?) {
        let out = try await SSH.check(target(loc.host), "ls \(shq(loc.fullPath + "/ascmhl")) 2>/dev/null | grep -E '^[0-9]+_.*\\.mhl$' | sort || true")
        let names = out.split(separator: "\n").map(String.init)
        guard let last = names.last else { return (0, nil) }
        // 0003_Folder_2026-10-20_023445Z.mhl -> 2026-10-20 02:34:45 UTC
        let parts = last.dropLast(4).split(separator: "_").suffix(2).map(String.init)
        guard parts.count == 2, parts[1].count >= 6 else { return (names.count, nil) }
        let t = Array(parts[1])
        return (names.count, "\(parts[0]) \(String(t[0...1])):\(String(t[2...3])) UTC")
    }

    // MARK: Unify

    /// Lists every file under `loc` with size and modification time, keyed by relative path.
    static func index(_ loc: Location) async throws -> [String: FileEntry] {
        let prune = ["@Recycle", Share.recycleFolder, ".@__thumb", ".@upload_cache", ".@__qini", ".trashcan", ".TemporaryItems",
                     ".Trashes", ".Spotlight-V100", ".fseventsd", "ascmhl", ".streams", ".nasmover-staging-*"]
            .map { "-name \(shq($0))" }.joined(separator: " -o ")
        let cmd = "cd \(shq(loc.fullPath)) && find . \\( \(prune) \\) -prune -o -type f ! -name .DS_Store ! -name '._*' ! -name Thumbs.db -exec stat -c '%s %Y %n' {} +"
        let r = try await SSH.run(target(loc.host), cmd)
        if r.code != 0 && r.out.isEmpty {
            throw SSHError(message: "Could not index \(loc.breadcrumb): \(r.err)")
        }
        var result: [String: FileEntry] = [:]
        for line in r.text.split(separator: "\n") {
            let parts = line.split(separator: " ", maxSplits: 2, omittingEmptySubsequences: false)
            guard parts.count == 3, let size = Int64(parts[0]), let mt = Int64(parts[1]) else { continue }
            var path = String(parts[2])
            if path.hasPrefix("./") { path.removeFirst(2) }
            result[path] = FileEntry(size: size, mtime: mt)
        }
        return result
    }

    /// Checksums `paths` on both sides; returns the ones whose contents differ.
    static func contentDiffers(a: Location, b: Location, paths: [String]) async throws -> Set<String> {
        guard !paths.isEmpty else { return [] }
        let runner = runner(a.host, b.host)
        let home = try await ensureInstalled(runner)
        let t = target(runner)
        let listPath = home + "/.nasmover/tmp/" + UUID().uuidString + ".list"
        _ = try await SSH.check(t, "cat > \(shq(listPath))", stdin: Data((paths.joined(separator: "\n") + "\n").utf8))
        let s = shq(spec(a.host, a.fullPath + "/", runner: runner))
        let d = shq(spec(b.host, b.fullPath + "/", runner: runner))
        let r = try await SSH.run(t, "rsync -rlt -n -c --files-from=\(shq(listPath)) --out-format='%i|%n' -e \(shq(rsh)) \(s) \(d); rc=$?; rm -f \(shq(listPath)); exit $rc")
        if !dryRunOK(r) {
            throw SSHError(message: "Checksum comparison failed: \(r.err)")
        }
        var differs = Set<String>()
        for line in r.text.split(separator: "\n") {
            let parts = line.split(separator: "|", maxSplits: 1)
            guard parts.count == 2, parts[0].count > 1, parts[0].dropFirst().first == "f" else { continue }
            differs.insert(String(parts[1]))
        }
        return differs
    }
}
