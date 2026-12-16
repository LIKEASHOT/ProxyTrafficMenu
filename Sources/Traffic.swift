import Cocoa
import Darwin
import Foundation
import Network

// Read at launch. External network probes are opt-in.
let activeProbes = UserDefaults.standard.bool(forKey: "ActiveProbes")
let expectedGroup = UserDefaults.standard.string(forKey: "ExpectedGroup") ?? "PROXY"

struct Directions: Codable {
  var up: Int64 = 0, down: Int64 = 0
  var total: Int64 { up + down }
  mutating func add(_ value: Directions) {
    up += value.up
    down += value.down
  }
}
enum BillingRate: Int, CaseIterable {
  case half = 1
  case standard = 2
  case oneAndHalf = 3
  case double = 4
  case triple = 6
  case five = 10
  static let key = "ReferenceRateInHalves"
  static var current: BillingRate {
    BillingRate(rawValue: UserDefaults.standard.integer(forKey: key)) ?? .standard
  }
  var label: String { "×" + String(format: "%g", Double(rawValue) / 2) }
  func estimate(_ bytes: Int64) -> Int64 {
    let (whole, overflow) = (bytes / 2).multipliedReportingOverflow(by: Int64(rawValue))
    let (result, carry) = whole.addingReportingOverflow(
      bytes % 2 == 0 ? 0 : Int64((rawValue + 1) / 2))
    return overflow || carry ? .max : result
  }
}
struct IntervalUsage: Codable {
  var start: Int64, end: Int64
  var local: Directions, billed: Directions
  var gaps: Int, unassigned: Int64
  func difference(at rate: BillingRate) -> Int64 { billed.total - rate.estimate(local.total) }
}
struct BillingTracker {
  var last: (String, SubscriptionReading, Int64)?
  var local = Directions()
  var gaps = 0
  var unassigned: Int64 = 0
  mutating func observe(_ id: String, _ r: SubscriptionReading, _ now: Int64) -> IntervalUsage? {
    guard let stamp = r.updated, abs(stamp - now) <= 15 else {
      last = nil
      return nil
    }
    defer {
      last = (id, r, now)
      local = Directions()
      gaps = 0
      unassigned = 0
    }
    guard let (key, old, start) = last, key == id, let prior = old.updated, stamp > prior,
      now > start,
      old.quota == r.quota, r.upload >= old.upload, r.download >= old.download
    else { return nil }
    return IntervalUsage(
      start: start, end: now, local: local,
      billed: Directions(up: r.upload - old.upload, down: r.download - old.download), gaps: gaps,
      unassigned: unassigned)
  }
}

struct Entry: Codable {
  var pairs: [String: [String: Directions]]?
  var detailStart: Int64?
  var bytes: Int64 = 0
  var apps: [String: Int64] = [:]
  var hosts: [String: Int64] = [:]
  // Optional for the existing ledger. Keep the signed balance to absorb sampling skew.
  var unattributedBalance: Int64?
}
struct Store: Codable {
  var days: [String: Entry] = [:]
  var subscriptions: [String: SubscriptionHistory]?
}
struct SubscriptionReading: Codable, Equatable {
  let upload: Int64
  let download: Int64
  let quota: Int64
  let updated: Int64?
  var used: Int64 { upload + download }
}
struct SubscriptionDay: Codable {
  var bytes: Int64 = 0
  var refreshes = 0
  var resets = 0
  var readings: [SubscriptionReading]?
}
struct SubscriptionHistory: Codable {
  var intervals: [IntervalUsage]?
  var latest: SubscriptionReading?
  var days: [String: SubscriptionDay] = [:]

  mutating func observe(_ reading: SubscriptionReading, day: String) -> Bool {
    guard latest != reading else { return false }
    if let previousTime = latest?.updated, let newTime = reading.updated, newTime < previousTime {
      return false
    }
    var entry = days[day, default: SubscriptionDay()]
    if let previous = latest {
      if reading.upload < previous.upload || reading.download < previous.download {
        entry.resets += 1
      } else {
        entry.bytes += reading.used - previous.used
      }
      entry.refreshes += 1
    }
    entry.readings = (entry.readings ?? []) + [reading]
    days[day] = entry
    latest = reading
    return true
  }
}

struct SubscriptionProfile {
  let id: String
  let reading: SubscriptionReading?

  // Clash Verge's local profiles file has a top-level current UID and block-style items.
  static func parse(_ text: String) -> SubscriptionProfile? {
    guard let id = configValue("current", in: text) else { return nil }
    var found = false
    var inExtra = false
    var updated: Int64?
    var counters: [String: Int64] = [:]
    var itemIndent: Int?
    for line in text.components(separatedBy: .newlines) {
      let content = line.trimmingCharacters(in: .whitespaces)
      let indent = line.prefix { $0 == " " }.count
      if content.hasPrefix("- uid:") {
        if found && indent == itemIndent { break }
        guard configValue("uid", in: String(content.dropFirst(2))) == id else { continue }
        found = true
        itemIndent = indent
        continue
      }
      guard found, let itemIndent, indent > itemIndent else { continue }
      if indent == itemIndent + 2 {
        inExtra = content == "extra:"
        if let field = configValue("updated", in: content) { updated = Int64(field) }
      }
      if inExtra && indent == itemIndent + 4 {
        for key in ["upload", "download", "total"] {
          if let field = configValue(key, in: content), let value = Int64(field), value >= 0 {
            counters[key] = value
          }
        }
      }
    }
    guard let upload = counters["upload"], let download = counters["download"],
      let quota = counters["total"],
      !upload.addingReportingOverflow(download).overflow
    else { return SubscriptionProfile(id: id, reading: nil) }
    return SubscriptionProfile(
      id: id, reading: .init(upload: upload, download: download, quota: quota, updated: updated))
  }
}
struct Conn: Decodable {
  struct Metadata: Decodable {
    let host: String?
    let destinationIP: String?
    let process: String?
    let processPath: String?
  }
  let id: String
  let metadata: Metadata
  let upload: Int64
  let download: Int64
  let chains: [String]
}
struct Snapshot: Decodable {
  let connections: [Conn]?
  let uploadTotal: Int64?
  let downloadTotal: Int64?

  func increase(since previous: Snapshot) -> Int64? {
    guard let upload = uploadTotal, let download = downloadTotal,
      let oldUpload = previous.uploadTotal, let oldDownload = previous.downloadTotal,
      upload >= oldUpload, download >= oldDownload
    else { return nil }
    return (upload - oldUpload) + (download - oldDownload)
  }

  func restarted(since previous: Snapshot) -> Bool {
    (uploadTotal ?? Int64.max) < (previous.uploadTotal ?? 0)
      || (downloadTotal ?? Int64.max) < (previous.downloadTotal ?? 0)
  }
}

func configValue(_ key: String, in text: String) -> String? {
  for line in text.components(separatedBy: .newlines) {
    guard line.hasPrefix(key + ":") else { continue }
    let v = String(line.dropFirst(key.count + 1)).trimmingCharacters(in: .whitespacesAndNewlines)
      .trimmingCharacters(in: CharacterSet(charactersIn: "\"'"))
    return v.isEmpty ? nil : v
  }
  return nil
}
enum Beijing {
  static let calendar: Calendar = {
    var c = Calendar(identifier: .gregorian)
    c.timeZone = TimeZone(identifier: "Asia/Shanghai")!
    return c
  }()
  static func formatter(_ pattern: String) -> DateFormatter {
    let f = DateFormatter()
    f.locale = Locale(identifier: "en_US_POSIX")
    f.calendar = calendar
    f.timeZone = calendar.timeZone
    f.dateFormat = pattern
    return f
  }
  static let key = formatter("yyyy-MM-dd")
  static let timestamp = formatter("yyyy-MM-dd HH:mm:ss")
  static let time = formatter("HH:mm:ss")
  static func recent(_ now: Date) -> [String] {
    (0...6).reversed().map { key.string(from: calendar.date(byAdding: .day, value: -$0, to: now)!) }
  }
}
func day() -> String { Beijing.key.string(from: Date()) }
func format(_ n: Int64) -> String {
  let f = ByteCountFormatter()
  f.countStyle = .binary
  f.allowedUnits = [.useKB, .useMB, .useGB, .useTB]
  return f.string(fromByteCount: n)
}
func add(_ entry: inout Entry, _ c: Conn, _ n: Int64) {
  guard n > 0 else { return }
  entry.bytes += n
  let raw = c.metadata.process ?? c.metadata.processPath ?? "未知应用"
  let app = raw.isEmpty ? "未知应用" : URL(fileURLWithPath: raw).lastPathComponent
  let host = c.metadata.host.flatMap { $0.isEmpty ? nil : $0 } ?? c.metadata.destinationIP ?? "未知地址"
  entry.apps[app, default: 0] += n
  entry.hosts[host, default: 0] += n
}
func isProxy(_ c: Conn) -> Bool {
  !c.chains.isEmpty
    && !c.chains.contains(where: {
      ["DIRECT", "REJECT", "REJECT-DROP", "PASS"].contains($0.uppercased())
    })
}

final class Collector {
  var onSnapshot: ((Snapshot) -> Void)?
  var store = Store()
  private var previous: Snapshot?
  private var previousConnections: [String: Directions] = [:]
  var tracker = BillingTracker()
  private var sampleTime: TimeInterval?
  private var busy = false
  private var lastSave = Date()
  private var dirty = false
  private(set) var status = "等待连接 Clash…"
  private(set) var subscriptionStatus = "等待读取当前订阅"
  private(set) var activeSubscription: String?
  let dir: URL
  let base: URL
  var path: URL { dir.appendingPathComponent("daily.json") }
  init(
    dir: URL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(
      "Library/Application Support/ProxyTrafficMenu-Community", isDirectory: true)
  ) {
    self.dir = dir
    base = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(
      "Library/Application Support/io.github.clash-verge-rev.clash-verge-rev")
    if let data = try? Data(contentsOf: path),
      let value = try? JSONDecoder().decode(Store.self, from: data)
    {
      store = value
    }
  }
  func consume(_ data: Data, on date: String = day()) throws {
    let snapshot = try JSONDecoder().decode(Snapshot.self, from: data)
    onSnapshot?(snapshot)
    let prior = previous
    let canCompare = prior.map { !snapshot.restarted(since: $0) } ?? false
    var next: [String: Directions] = [:]
    let now = Date().timeIntervalSince1970
    if !canCompare || now - (sampleTime ?? now) > 5 { tracker.gaps += 1 }
    sampleTime = now
    var entry = store.days[date] ?? Entry()
    var attributed: Int64 = 0
    for connection in snapshot.connections ?? [] {
      let value = Directions(up: max(0, connection.upload), down: max(0, connection.download))
      next[connection.id] = value
      guard canCompare else { continue }
      let old = previousConnections[connection.id] ?? Directions()
      let diff = Directions(up: max(0, value.up - old.up), down: max(0, value.down - old.down))
      let delta = diff.total
      attributed += delta
      if delta > 0 && isProxy(connection) {
        add(&entry, connection, delta)
        tracker.local.add(diff)
        let m = connection.metadata
        let raw = m.process ?? m.processPath ?? ""
        let app = raw.isEmpty ? "未知应用" : URL(fileURLWithPath: raw).lastPathComponent
        let host = m.host.flatMap { $0.isEmpty ? nil : $0 } ?? m.destinationIP ?? "未知地址"
        if entry.pairs == nil {
          entry.pairs = [:]
          entry.detailStart = Int64(now)
        }
        entry.pairs![app, default: [:]][host, default: Directions()].add(diff)
      }
    }
    if canCompare, let prior, let increase = snapshot.increase(since: prior) {
      tracker.unassigned += increase - attributed
      entry.unattributedBalance = (entry.unattributedBalance ?? 0) + increase - attributed
    }
    if entry.bytes != store.days[date]?.bytes
      || entry.unattributedBalance != store.days[date]?.unattributedBalance
    {
      store.days[date] = entry
      dirty = true
    }
    previous = snapshot
    previousConnections = next
    status = "正在记录代理流量"
  }
  func observeSubscription(_ text: String?, on date: String = day()) {
    guard let text else {
      subscriptionStatus = "读取订阅失败，保留上次读数"
      return
    }
    guard let profile = SubscriptionProfile.parse(text) else {
      tracker.last = nil
      activeSubscription = nil
      subscriptionStatus = "Clash 未选中订阅"
      return
    }
    if activeSubscription != profile.id { tracker.last = nil }
    activeSubscription = profile.id
    guard let reading = profile.reading else {
      subscriptionStatus = "当前配置没有订阅读数"
      return
    }
    subscriptionStatus = ""
    var histories = store.subscriptions ?? [:]
    var history = histories[profile.id] ?? SubscriptionHistory()
    if history.observe(reading, day: date) {
      if let interval = tracker.observe(profile.id, reading, Int64(Date().timeIntervalSince1970)) {
        history.intervals = Array(((history.intervals ?? []) + [interval]).suffix(512))
      }
      histories[profile.id] = history
      store.subscriptions = histories
      dirty = true
      save()
    }
  }
  func save() {
    guard dirty else { return }
    do {
      try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
      try JSONEncoder().encode(store).write(to: path, options: .atomic)
      lastSave = Date()
      dirty = false
    } catch {
      status = "记录保存失败，请检查磁盘权限"
    }
  }
  func poll() {
    guard !busy else { return }
    busy = true
    DispatchQueue.global(qos: .utility).async {
      let result = Result { try self.fetch() }
      let profiles = try? String(
        contentsOf: self.base.appendingPathComponent("profiles.yaml"), encoding: .utf8)
      DispatchQueue.main.async {
        do { try self.consume(result.get()) } catch { self.status = "未连接 Clash，等待恢复" }
        self.observeSubscription(profiles)
        if Date().timeIntervalSince(self.lastSave) >= 30 { self.save() }
        self.busy = false
      }
    }
  }
  func fetch(_ endpoint: String = "/connections") throws -> Data {
    let generated =
      (try? String(contentsOf: base.appendingPathComponent("clash-verge.yaml"), encoding: .utf8))
      ?? ""
    let config =
      (try? String(contentsOf: base.appendingPathComponent("config.yaml"), encoding: .utf8)) ?? ""
    let secret = configValue("secret", in: generated) ?? configValue("secret", in: config) ?? ""
    let servicePath = "/var/run/clash-verge-service/users/\(getuid())/verge-mihomo.sock"
    if FileManager.default.fileExists(atPath: servicePath),
      let data = try? unixGet(servicePath, "", endpoint)
    {
      return data
    }
    if let path = configValue("external-controller-unix", in: generated)
      ?? configValue("external-controller-unix", in: config),
      FileManager.default.fileExists(atPath: path), let data = try? unixGet(path, secret, endpoint)
    {
      return data
    }
    guard let controller = configValue("external-controller", in: generated),
      controller.hasPrefix("127.0.0.1:") || controller.hasPrefix("localhost:")
    else { throw NSError(domain: "no local controller", code: 1) }
    guard let url = URL(string: "http://\(controller)\(endpoint)"), let host = url.host,
      ["localhost", "127.0.0.1"].contains(host), url.port != nil, url.user == nil,
      url.password == nil, url.path == endpoint
    else { throw NSError(domain: "invalid controller", code: 1) }
    var request = URLRequest(url: url, timeoutInterval: 2)
    if !secret.isEmpty { request.setValue("Bearer \(secret)", forHTTPHeaderField: "Authorization") }
    let sem = DispatchSemaphore(value: 0)
    var result: Data?
    var good = false
    URLSession.shared.dataTask(with: request) { data, response, _ in
      result = data
      good = (response as? HTTPURLResponse)?.statusCode == 200
      sem.signal()
    }.resume()
    _ = sem.wait(timeout: .now() + 3)
    guard good, let data = result else { throw NSError(domain: "controller unavailable", code: 1) }
    return data
  }
  func unixGet(_ path: String, _ secret: String, _ endpoint: String) throws -> Data {
    let fd = socket(AF_UNIX, SOCK_STREAM, 0)
    guard fd >= 0 else { throw NSError(domain: "socket", code: 1) }
    defer { close(fd) }
    var timeout = timeval(tv_sec: 2, tv_usec: 0)
    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
    setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
    var addr = sockaddr_un()
    addr.sun_family = sa_family_t(AF_UNIX)
    let bytes = Array(path.utf8) + [0]
    guard bytes.count <= MemoryLayout.size(ofValue: addr.sun_path) else {
      throw NSError(domain: "path", code: 1)
    }
    withUnsafeMutableBytes(of: &addr.sun_path) { $0.copyBytes(from: bytes) }
    addr.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
    let connected = withUnsafePointer(to: &addr) {
      $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
        connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
      }
    }
    guard connected == 0 else { throw NSError(domain: "connect", code: 1) }
    let auth = secret.isEmpty ? "" : "Authorization: Bearer \(secret)\r\n"
    let req = "GET \(endpoint) HTTP/1.1\r\nHost: localhost\r\n\(auth)Connection: close\r\n\r\n"
    let sent = req.withCString { send(fd, $0, strlen($0), 0) }
    guard sent > 0 else { throw NSError(domain: "send", code: 1) }
    var all = Data()
    var buffer = [UInt8](repeating: 0, count: 16384)
    while true {
      let n = recv(fd, &buffer, buffer.count, 0)
      if n <= 0 { break }
      all.append(contentsOf: buffer[0..<n])
    }
    guard let split = all.range(of: Data("\r\n\r\n".utf8)),
      let header = String(data: all[..<split.lowerBound], encoding: .utf8), header.contains(" 200 ")
    else { throw NSError(domain: "http", code: 1) }
    var body = Data(all[split.upperBound...])
    if header.lowercased().contains("transfer-encoding: chunked") {
      var decoded = Data()
      while let end = body.range(of: Data("\r\n".utf8)),
        let lenString = String(data: body[..<end.lowerBound], encoding: .utf8),
        let len = Int(lenString.split(separator: ";").first ?? "", radix: 16)
      {
        body.removeSubrange(..<end.upperBound)
        if len == 0 { break }
        guard body.count >= len + 2 else { throw NSError(domain: "chunk", code: 1) }
        decoded.append(body.prefix(len))
        body.removeFirst(len + 2)
      }
      body = decoded
    }
    return body
  }
}

struct AuditReadout: Decodable {
  let rows: [String]
  let warnings: [String]
  let incomplete: Bool
}

// The authoritative observer sends its observations over TLS. Query a unique
// TXT label through macOS DNS so Fake-IP A records cannot satisfy the test.
func observeAuthority() -> [String] {
  let nonce = String(format: "%08x", UInt32.random(in: 1...UInt32.max))
  let host = "\(nonce).test.dnscheck.tools"
  let session = URLSession(configuration: .ephemeral)
  let ws = session.webSocketTask(with: URL(string: "wss://ws.dnscheck.tools/watch/\(nonce)")!)
  defer {
    ws.cancel(with: .goingAway, reason: nil)
    session.invalidateAndCancel()
  }
  ws.resume()
  let opened = DispatchSemaphore(value: 0)
  var connected = false
  ws.sendPing { error in
    connected = error == nil
    opened.signal()
  }
  guard opened.wait(timeout: .now() + 5) == .success, connected else { return [] }

  let query = Process()
  query.executableURL = URL(fileURLWithPath: "/usr/bin/dns-sd")
  query.arguments = ["-Q", host + ".", "TXT"]
  query.standardOutput = FileHandle.nullDevice
  query.standardError = FileHandle.nullDevice
  do { try query.run() } catch { return [] }
  defer { if query.isRunning { query.terminate() } }
  var seen = Set<String>()
  let end = DispatchTime.now() + 5
  while DispatchTime.now() < end {
    let received = DispatchSemaphore(value: 0)
    var body: Data?
    ws.receive { result in
      if case .success(let message) = result {
        switch message {
        case .string(let text): body = Data(text.utf8)
        case .data(let data): body = data
        @unknown default: break
        }
      }
      received.signal()
    }
    guard received.wait(timeout: end) == .success, let body else { break }
    if let object = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
      let text = object["qname"] as? String,
      text.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: ".")) == host,
      let address = object["remoteIp"] as? String
    {
      seen.insert(address)
    }
  }
  return seen.sorted()
}

final class LeakMonitor {
  let collector: Collector
  let pathMonitor = NWPathMonitor()
  var changed: (() -> Void)?
  private var active = false
  private var auditAgain = false
  private var healthBusy = false
  private var healthTimer: Timer?
  private var auditTimer: Timer?
  private var wakeObserver: NSObjectProtocol?
  private var scheduled: DispatchWorkItem?
  private var networkSignature: String?
  private var previousIssue = ""
  private(set) var lastWarning = ""
  private(set) var liveIssue = ""
  private(set) var health = "正在核对内核"
  private(set) var actual = "等待 Claude 连接"
  private(set) var report: AuditReadout?
  private(set) var checked: Date?
  private(set) var checking = false
  private var controllerOK = false

  init(_ collector: Collector) { self.collector = collector }

  var alert: String { [liveIssue, report?.warnings.first ?? ""].first { !$0.isEmpty } ?? "" }
  var summary: String {
    if !alert.isEmpty { return alert }
    if checking { return "正在检测" }
    if !controllerOK { return health }
    guard activeProbes else { return "仅本地监控" }
    guard let result = report else { return "等待首次检测" }
    return result.incomplete ? "部分探针未测得 · 无异常告警" : "本轮未见异常告警"
  }
  func notifyChange() {
    let issue = alert
    if !issue.isEmpty && issue != previousIssue {
      lastWarning = Beijing.timestamp.string(from: Date()) + " " + issue
      let notification = NSUserNotification()
      notification.title = "代理流量记录 · 防漏提醒"
      notification.informativeText = issue
      NSUserNotificationCenter.default.deliver(notification)
    }
    previousIssue = issue
    changed?()
  }

  func start() {
    active = true
    collector.onSnapshot = { [weak self] snapshot in self?.inspect(snapshot) }
    healthCheck()
    schedule()
    pathMonitor.pathUpdateHandler = { [weak self] path in
      let signature =
        "\(path.status) " + path.availableInterfaces.map(\.name).sorted().joined(separator: ",")
      DispatchQueue.main.async {
        guard let self, self.networkSignature != signature else { return }
        self.networkSignature = signature
        self.schedule()
      }
    }
    pathMonitor.start(queue: DispatchQueue(label: "proxy.audit.path"))
    wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
      forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
    ) { [weak self] _ in self?.schedule() }
    healthTimer = Timer.scheduledTimer(withTimeInterval: 15, repeats: true) { [weak self] _ in
      self?.healthCheck()
    }
    auditTimer = Timer.scheduledTimer(withTimeInterval: 900, repeats: true) { [weak self] _ in
      self?.requestAudit()
    }
  }
  private func schedule() {
    scheduled?.cancel()
    let job = DispatchWorkItem { [weak self] in
      self?.healthCheck()
      self?.requestAudit()
    }
    scheduled = job
    DispatchQueue.main.asyncAfter(deadline: .now() + 2, execute: job)
  }
  private static func protected(_ c: Conn) -> Bool {
    let host = (c.metadata.host ?? "").lowercased().trimmingCharacters(
      in: CharacterSet(charactersIn: "."))
    let path = c.metadata.processPath ?? ""
    return c.metadata.process?.lowercased() == "claude"
      || path.hasPrefix("/Applications/Claude.app/")
      || ["anthropic.com", "claude.ai", "claude.com", "claudeusercontent.com"].contains {
        host == $0 || host.hasSuffix("." + $0)
      }
  }
  private var routeIssue = ""
  private var coreIssue = ""
  private func updateIssues() {
    let combined = [routeIssue, coreIssue].filter { !$0.isEmpty }.joined(separator: "；")
    if combined != liveIssue {
      liveIssue = combined
      notifyChange()
    }
  }
  func inspect(_ snapshot: Snapshot) {
    let routes = (snapshot.connections ?? []).filter(Self.protected)
    let blocked = ["REJECT", "REJECT-DROP"]
    let invalid = routes.first { c in
      !c.chains.contains(where: blocked.contains)
        && (!c.chains.contains(expectedGroup) || c.chains.contains("DIRECT"))
    }
    if let invalid {
      routeIssue =
        invalid.chains.contains("DIRECT")
        ? "Claude 相关连接命中 DIRECT" : "Claude 相关连接未确认经过 \(expectedGroup)"
    } else {
      routeIssue = ""
    }
    let locked = routes.filter {
      $0.chains.contains(expectedGroup) && !$0.chains.contains("DIRECT")
    }.count
    actual =
      routes.isEmpty
      ? "当前没有 Claude 相关连接" : "Claude 相关连接 \(routes.count) 条，\(expectedGroup) \(locked) 条"
    updateIssues()
  }
  private func healthCheck() {
    guard !healthBusy else { return }
    healthBusy = true
    DispatchQueue.global(qos: .utility).async {
      var description = "无法读取 Clash 内核状态"
      var ok = false
      if let data = try? self.collector.fetch("/configs"),
        let config = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
        let tun = config["tun"] as? [String: Any], let enabled = tun["enable"] as? Bool,
        let mode = config["mode"] as? String
      {
        ok = enabled && mode.lowercased() == "rule"
        description = "TUN " + (enabled ? "开启" : "关闭") + " · 模式 " + mode
      }
      DispatchQueue.main.async {
        self.healthBusy = false
        self.controllerOK = ok
        self.health = description
        self.coreIssue = ok ? "" : description
        self.updateIssues()
      }
    }
  }
  func requestAudit() {
    guard active, activeProbes else { return }
    if checking {
      auditAgain = true
      return
    }
    checking = true
    changed?()
    DispatchQueue.global(qos: .utility).async {
      let task = Process()
      let output = Pipe()
      task.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
      guard let script = Bundle.main.url(forResource: "audit", withExtension: "py"),
        let binary = Bundle.main.executableURL
      else {
        self.finish(nil)
        return
      }
      task.arguments = ["-I", script.path, binary.path, expectedGroup]
      task.standardOutput = output
      task.standardError = FileHandle.nullDevice
      do {
        try task.run()
        DispatchQueue.global().asyncAfter(deadline: .now() + 55) {
          if task.isRunning { task.terminate() }
        }
        let data = output.fileHandleForReading.readDataToEndOfFile()
        task.waitUntilExit()
        self.finish(try? JSONDecoder().decode(AuditReadout.self, from: data))
      } catch { self.finish(nil) }
    }
  }
  private func finish(_ value: AuditReadout?) {
    DispatchQueue.main.async {
      self.report = value ?? AuditReadout(rows: ["探测未完成，请手动重测"], warnings: [], incomplete: true)
      self.checked = Date()
      self.checking = false
      self.notifyChange()
      if self.auditAgain {
        self.auditAgain = false
        self.requestAudit()
      }
    }
  }
}

final class MeterView: NSView {
  override var isFlipped: Bool { true }
  init(_ height: CGFloat) { super.init(frame: NSRect(x: 0, y: 0, width: 380, height: height)) }
  required init?(coder: NSCoder) { fatalError() }
  func text(
    _ value: String, _ x: CGFloat, _ y: CGFloat, _ w: CGFloat, _ size: CGFloat = 12,
    _ weight: NSFont.Weight = .regular, _ color: NSColor = .labelColor, _ right: Bool = false,
    _ digits: Bool = false
  ) {
    let t = NSTextField(labelWithString: value)
    t.font =
      digits
      ? .monospacedDigitSystemFont(ofSize: size, weight: weight)
      : .systemFont(ofSize: size, weight: weight)
    t.textColor = color
    t.alignment = right ? .right : .left
    t.lineBreakMode = .byTruncatingMiddle
    t.maximumNumberOfLines = 1
    t.frame = NSRect(x: x, y: y, width: w, height: ceil(size * 1.4) + 2)
    addSubview(t)
  }
  func bar(_ x: CGFloat, _ y: CGFloat, _ w: CGFloat, _ h: CGFloat, _ color: NSColor) {
    guard w > 0 else { return }
    let block = NSBox(frame: NSRect(x: x, y: y, width: w, height: h))
    block.boxType = .custom
    block.borderWidth = 0
    block.borderType = .noBorder
    block.cornerRadius = min(w, h) / 2
    block.fillColor = color
    block.setAccessibilityElement(false)
    addSubview(block)
  }
  func meter(
    _ x: CGFloat, _ y: CGFloat, _ w: CGFloat, _ h: CGFloat, _ ratio: CGFloat, _ color: NSColor
  ) {
    bar(x, y, w, h, .labelColor.withAlphaComponent(0.09))
    if ratio > 0 { bar(x, y, max(h, w * min(1, ratio)), h, color) }
  }
}
extension App {
  func panel(_ v: MeterView) {
    let i = NSMenuItem()
    i.view = v
    menu.addItem(i)
  }
  func icon(_ item: NSMenuItem, _ name: String) {
    item.image = NSImage(systemSymbolName: name, accessibilityDescription: nil)
  }
  func overview(_ e: Entry) {
    let v = MeterView(155)
    let ok = collector.status == "正在记录代理流量"
    v.text("今日代理流量 · 北京时间", 14, 9, 210, 12, .medium, .secondaryLabelColor)
    v.bar(16, 65, 7, 7, ok ? .systemGreen : .systemOrange)
    v.text(
      ok ? "正在记录" : collector.status, 27, 60, 180, 11, .medium,
      ok ? .secondaryLabelColor : .systemOrange)
    v.text(format(e.bytes), 12, 24, 198, 26, .bold, .labelColor, false, true)
    let dates = Beijing.recent(Date())
    let values = dates.map { collector.store.days[$0]?.bytes ?? 0 }
    let peak = CGFloat(max(1, values.max() ?? 1))
    for (i, n) in values.enumerated() {
      let height = max(3, 39 * CGFloat(n) / peak)
      v.bar(
        257 + CGFloat(i) * 16, 53 - height, 10, height,
        n == 0 ? .separatorColor : .systemBlue.withAlphaComponent(i == 6 ? 1 : 0.38))
    }
    v.text("近 7 天", 250, 60, 115, 11, .medium, .secondaryLabelColor, true)
    v.bar(16, 84, 348, 1, .separatorColor)
    if let id = collector.activeSubscription, let history = collector.store.subscriptions?[id],
      let r = history.latest
    {
      let q = r.quota
      let ratio = q > 0 ? CGFloat(r.used) / CGFloat(q) : 0
      v.text(
        q > 0 ? "订阅剩余  " + format(max(0, q - r.used)) : "订阅已用  " + format(r.used), 14, 94, 194, 13,
        .semibold)
      let today = history.days[day()]
      let amount =
        today.map {
          $0.refreshes > 0 ? "今日扣量 +" + format($0.bytes) + ($0.resets > 0 ? " *" : "") : "等待刷新"
        } ?? "等待刷新"
      v.text(amount, 235, 94, 131, 12, .medium, .secondaryLabelColor, true, true)
      if q > 0 { v.meter(16, 119, 348, 6, ratio, ratio >= 0.9 ? .systemOrange : .systemBlue) }
      v.text(
        q > 0
          ? "已用 " + format(r.used) + " / " + format(q) + " · "
            + String(format: "%.1f%%", ratio * 100) : "未提供额度", 14, 132, 248, 11, .regular,
        .secondaryLabelColor)
      if let time = r.updated {
        let d = Date(timeIntervalSince1970: Double(time))
        let f = Beijing.formatter(Beijing.calendar.isDateInToday(d) ? "HH:mm 更新" : "MM/dd HH:mm")
        v.text(f.string(from: d), 266, 132, 100, 11, .regular, .secondaryLabelColor, true)
      }
    } else {
      v.text("暂未获取订阅读数", 14, 105, 310, 13, .medium, .secondaryLabelColor)
    }
    panel(v)
  }
  func ranking(_ title: String, _ data: [String: Int64], _ symbol: String, _ tint: NSColor) {
    let rows = data.sorted { $0.value == $1.value ? $0.key < $1.key : $0.value > $1.value }
    let parent = NSMenuItem(title: title, action: nil, keyEquivalent: "")
    icon(parent, symbol)
    let sub = NSMenu()
    sub.autoenablesItems = false
    for (name, bytes) in rows.prefix(50) {
      let i = sub.addItem(withTitle: "\(name)    \(format(bytes))", action: nil, keyEquivalent: "")
      i.isEnabled = true
    }
    if !rows.isEmpty { parent.submenu = sub }
    menu.addItem(parent)
    let v = MeterView(CGFloat(max(1, min(4, rows.count))) * 25 + 4)
    if rows.isEmpty { v.text("暂无记录", 15, 4, 300, 12, .regular, .secondaryLabelColor) }
    for (i, row) in rows.prefix(4).enumerated() {
      let y = CGFloat(i) * 25 + 3
      v.text(row.key, 14, y, 201, 12, .regular)
      v.meter(222, y + 6, 66, 5, CGFloat(row.value) / CGFloat(max(1, rows[0].value)), tint)
      v.text(format(row.value), 290, y, 76, 12, .medium, .labelColor, true, true)
    }
    panel(v)
  }
}

final class App: NSObject, NSApplicationDelegate, NSMenuDelegate {
  lazy var leak = LeakMonitor(collector)
  let collector = Collector()
  var item: NSStatusItem!
  var menu = NSMenu()
  var timer: Timer?
  func applicationDidFinishLaunching(_ notification: Notification) {
    item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
    if let button = item.button {
      button.image = NSImage(
        systemSymbolName: "chart.bar.xaxis", accessibilityDescription: "代理流量记录")
      button.image?.isTemplate = true
    }
    menu.autoenablesItems = false
    menu.delegate = self
    item.menu = menu
    refresh()
    leak.changed = { [weak self] in self?.updateBadge() }
    leak.start()
    collector.poll()
    let timer = Timer(timeInterval: 0.35, repeats: true) { [weak self] _ in self?.collector.poll() }
    RunLoop.main.add(timer, forMode: .common)
    self.timer = timer
  }
  func menuWillOpen(_ menu: NSMenu) { refresh() }
  func line(_ title: String) {
    let i = NSMenuItem(title: title, action: nil, keyEquivalent: "")
    i.isEnabled = true
    menu.addItem(i)
  }
  func refresh() {
    menu.removeAllItems()
    let e = collector.store.days[day()] ?? Entry()
    overview(e)
    showAudit()
    menu.addItem(.separator())
    ranking("应用排行", e.apps, "square.grid.2x2", .systemBlue)
    menu.addItem(.separator())
    ranking("域名与地址", e.hosts, "globe", .systemTeal)
    menu.addItem(.separator())
    showDetails(e)
    showSubscription()
    let history = NSMenuItem(title: "本机每日用量", action: nil, keyEquivalent: "")
    let sub = NSMenu()
    sub.autoenablesItems = false
    sub.addItem(withTitle: "按北京时间统计", action: nil, keyEquivalent: "").isEnabled = false
    let dates = collector.store.days.keys.sorted(by: >).prefix(14)
    if dates.isEmpty {
      let i = NSMenuItem(title: "暂无记录", action: nil, keyEquivalent: "")
      i.isEnabled = true
      sub.addItem(i)
    }
    for date in dates {
      let i = NSMenuItem(
        title: "\(date)  \(format(collector.store.days[date]?.bytes ?? 0))", action: nil,
        keyEquivalent: "")
      i.isEnabled = true
      sub.addItem(i)
    }
    history.submenu = sub
    menu.addItem(history)
    icon(history, "calendar")
    menu.addItem(.separator())
    let quit = NSMenuItem(title: "退出流量记录", action: #selector(quitApp), keyEquivalent: "")
    icon(quit, "power")
    quit.target = self
    menu.addItem(quit)
  }
  func updateBadge() {
    let warning = !leak.alert.isEmpty
    item.button?.image = NSImage(
      systemSymbolName: warning ? "exclamationmark.shield.fill" : "chart.bar.xaxis",
      accessibilityDescription: leak.summary)
    item.button?.toolTip = "代理流量记录 · " + leak.summary
  }
  @objc func auditNow() { leak.requestAudit() }
  func showAudit() {
    let parent = NSMenuItem(title: "防漏监控 · " + leak.summary, action: nil, keyEquivalent: "")
    let sub = NSMenu()
    sub.autoenablesItems = false
    icon(parent, leak.alert.isEmpty ? "shield" : "exclamationmark.shield.fill")
    var rows = [leak.health, leak.actual]
    if !leak.lastWarning.isEmpty { rows.append("最近提醒 " + leak.lastWarning) }
    if let date = leak.checked { rows.append("上次探测 " + Beijing.time.string(from: date)) }
    if let report = leak.report { rows += report.warnings + report.rows }
    rows.append(activeProbes ? "主动探针使用本应用的网络路径 · IPv4" : "外部探针未启用 · 详见 README")
    for text in rows { sub.addItem(withTitle: text, action: nil, keyEquivalent: "") }
    sub.addItem(.separator())
    let button = sub.addItem(withTitle: "立即重测", action: #selector(auditNow), keyEquivalent: "")
    button.target = self
    button.isEnabled = activeProbes && !leak.checking
    parent.submenu = sub
    menu.addItem(parent)
  }
  @objc func chooseRate(_ sender: NSMenuItem) {
    guard let rate = BillingRate(rawValue: sender.tag) else { return }
    UserDefaults.standard.set(rate.rawValue, forKey: BillingRate.key)
  }
  func showDetails(_ e: Entry) {
    let parent = NSMenuItem(title: "上传、下载与对账", action: nil, keyEquivalent: "")
    let sub = NSMenu()
    sub.autoenablesItems = false
    func row(_ text: String) {
      let r = sub.addItem(withTitle: text, action: nil, keyEquivalent: "")
      r.isEnabled = false
    }
    func stamp(_ t: Int64) -> String {
      Beijing.timestamp.string(from: Date(timeIntervalSince1970: Double(t)))
    }
    icon(parent, "arrow.up.arrow.down")
    row("仅统计本机运行期间的代理连接（估算）")
    if let balance = e.unattributedBalance, balance > 0 {
      row("内核未归类 " + format(balance) + "（可能含直连）")
    }
    if let start = e.detailStart { row("今日明细起点 " + stamp(start)) }
    let pairs = (e.pairs ?? [:]).flatMap { app, hosts in hosts.map { (app, $0.key, $0.value) } }
      .sorted { $0.2.total > $1.2.total }
    if pairs.isEmpty { row("等待代理流量") }
    for p in pairs.prefix(20) {
      row("\(p.0) · \(p.1)   ↑\(format(p.2.up))  ↓\(format(p.2.down))")
    }
    sub.addItem(.separator())
    let rate = BillingRate.current
    let selector = sub.addItem(withTitle: "参考计费倍率 " + rate.label, action: nil, keyEquivalent: "")
    let choices = NSMenu()
    for value in BillingRate.allCases {
      let option = choices.addItem(
        withTitle: value.label, action: #selector(chooseRate(_:)), keyEquivalent: "")
      option.target = self
      option.tag = value.rawValue
      option.state = value == rate ? .on : .off
    }
    selector.submenu = choices
    selector.isEnabled = true
    row("按当前倍率对比各期扣量与本机估算值")
    if let base = collector.tracker.last {
      row("本期起点 " + stamp(base.2))
    } else {
      row("等待首次新鲜订阅读数建立基线")
    }
    if let id = collector.activeSubscription,
      let intervals = collector.store.subscriptions?[id]?.intervals
    {
      for v in intervals.suffix(5).reversed() {
        row(stamp(v.start) + " → " + stamp(v.end) + (v.gaps > 0 ? " · 采样有中断" : ""))
        row(
          "本机 ↑\(format(v.local.up)) ↓\(format(v.local.down)) · 订阅 ↑\(format(v.billed.up)) ↓\(format(v.billed.down))"
        )
        row(
          "扣量减估算值（" + rate.label + "）" + format(v.difference(at: rate)) + " · 未归类（含直连可能）"
            + format(v.unassigned))
      }
    }
    parent.submenu = sub
    menu.addItem(parent)
  }
  func showSubscription() {
    if !collector.subscriptionStatus.isEmpty { line(collector.subscriptionStatus) }
    guard let id = collector.activeSubscription, let history = collector.store.subscriptions?[id],
      history.latest != nil
    else { return }
    let item = NSMenuItem(title: "订阅每日用量", action: nil, keyEquivalent: "")
    let sub = NSMenu()
    sub.autoenablesItems = false
    icon(item, "gauge.medium")
    sub.addItem(withTitle: "按北京时间统计", action: nil, keyEquivalent: "").isEnabled = false
    for date in history.days.keys.sorted(by: >).prefix(14) {
      guard let entry = history.days[date] else { continue }
      let usage = entry.refreshes > 0 ? "+\(format(entry.bytes))" : "建立基线"
      let reset = entry.resets > 0 ? "（有计数重置）" : ""
      let row = NSMenuItem(title: "\(date)  \(usage)\(reset)", action: nil, keyEquivalent: "")
      row.isEnabled = true
      sub.addItem(row)
    }
    item.submenu = sub
    menu.addItem(item)
  }
  func applicationWillTerminate(_ notification: Notification) { collector.save() }
  @objc func quitApp() { NSApp.terminate(nil) }
}
if CommandLine.arguments.contains("--dns-observe") {
  guard activeProbes else {
    print("[]")
    exit(0)
  }
  print(String(data: try! JSONEncoder().encode(observeAuthority()), encoding: .utf8)!)
} else if CommandLine.arguments.contains("--check") {
  do {
    let data = try Collector().fetch()
    let snap = try JSONDecoder().decode(Snapshot.self, from: data)
    let cs = snap.connections ?? []
    print(
      "PASS: Clash service connected; proxy connections: \(cs.filter(isProxy).count); other connections: \(cs.count - cs.filter(isProxy).count)"
    )
  } catch {
    print("FAIL: \(error)")
    exit(1)
  }
} else if CommandLine.arguments.contains("--self-test") {
  let proxy = Conn(
    id: "1",
    metadata: .init(host: "example.com", destinationIP: nil, process: "Safari", processPath: nil),
    upload: 3, download: 7, chains: ["node", "group"])
  let direct = Conn(id: "2", metadata: proxy.metadata, upload: 9, download: 9, chains: ["DIRECT"])
  var e = Entry()
  if isProxy(proxy) { add(&e, proxy, 10) }
  if isProxy(direct) { add(&e, direct, 18) }
  precondition(
    e.bytes == 10 && e.apps["Safari"] == 10 && e.hosts["example.com"] == 10 && !isProxy(direct))
  print("PASS: proxy counted; DIRECT excluded; app and host totals correct")
  let c = Collector(
    dir: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
  func feed(_ n: Int, _ chain: String) throws {
    let body: [String: Any] = [
      "connections": [
        [
          "metadata": ["host": "sample.org", "process": "test"], "upload": n, "download": 2 * n,
          "chains": [chain], "id": "A",
        ]
      ], "uploadTotal": n, "downloadTotal": 2 * n,
    ]
    try c.consume(JSONSerialization.data(withJSONObject: body))
  }
  try feed(10, "PROXY")
  try feed(20, "PROXY")
  try feed(20, "PROXY")
  try feed(30, "DIRECT")
  let sampleEntry = c.store.days[day()]!
  let pair = sampleEntry.pairs!["test"]!["sample.org"]!
  precondition(sampleEntry.bytes == 30 && pair.up == 10 && pair.down == 20)
  func reading(_ n: Int64) -> SubscriptionReading {
    .init(upload: n, download: 2 * n, quota: 10000, updated: n)
  }
  var b = BillingTracker()
  precondition(b.observe("a", reading(50), 100) == nil)
  precondition(b.observe("a", reading(100), 100) == nil)
  b.local = pair
  b.gaps = 1
  let w = b.observe("a", reading(120), 121)!
  precondition(w.difference(at: .standard) == 30 && w.difference(at: .half) == 45)
  precondition(BillingRate.allCases.map { $0.estimate(10) } == [5, 10, 15, 20, 30, 50])
  precondition(BillingRate.half.estimate(3) == 2 && BillingRate.standard.estimate(.max) == .max)
  precondition(w.difference(at: .double) == 0 && w.gaps == 1 && w.local.total == 30)
  precondition(b.observe("b", reading(130), 130) == nil)
  precondition(b.observe("b", reading(125), 135) == nil)
  print("PASS, deltas, duplicates, DIRECT, stale, profile, reset, billing, gaps")

  let boundary = ISO8601DateFormatter().date(from: "2026-01-01T16:00:00Z")!
  precondition(Beijing.recent(boundary).last == "2026-01-02")
  precondition(Beijing.recent(boundary.addingTimeInterval(-1)).last == "2026-01-01")
  print("PASS Beijing midnight")
} else {
  let app = NSApplication.shared
  let delegate = App()
  app.delegate = delegate
  app.setActivationPolicy(.accessory)
  app.run()
}
