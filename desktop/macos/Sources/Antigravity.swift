import Darwin
import Foundation

enum AntigravityEvent {
    case response, regionRejected, authentication, quota, rateLimited, other
}

struct AntigravityLogParser {
    static let host = "daily-cloudcode-pa.googleapis.com"
    static let endpoint = "https://\(host)/v1internal:streamGenerateContent?alt=sse"
    // 匿名探测只预筛连通性。模型状态来自已登录的真实请求。
    static let probeCodes = [200, 401, 404, 405]
    func event(in line: String) -> AntigravityEvent? {
        if line.contains("errorreport.go:"),
           let marker = line.range(of: "] agent executor error: generating and executing:") {
            let error = line[marker.upperBound...]
            if error.contains("HTTP 400"), error.contains("User location is not supported for the API use") {
                return .regionRejected
            }
            if error.contains("HTTP 401") || error.contains("UNAUTHENTICATED") { return .authentication }
            if error.contains("quota") || error.contains("QUOTA_EXCEEDED") { return .quota }
            if error.contains("HTTP 429") || error.contains("RATE_LIMIT_EXCEEDED") { return .rateLimited }
            return .other
        }

        if line.contains(" http_helpers.go:"),
           line.contains("] URL: https://\(Self.host)/v1internal:streamGenerateContent?"),
           let marker = line.range(of: " ResponseID: "),
           line[marker.upperBound...].first.map({ !$0.isWhitespace }) == true {
            return .response
        }
        return nil
    }
}

struct AntigravityObservation {
    let event: AntigravityEvent
    let date: Date

    static func timestamp(in line: String, relativeTo now: Date) -> Date? {
        let payload = line.range(of: "google.Init: ").map { line[$0.upperBound...] } ?? line[...]
        let fields = payload.split(separator: " ", maxSplits: 2)
        guard fields.count >= 2, fields[0].count == 5,
              let month = Int(fields[0].dropFirst().prefix(2)),
              let day = Int(fields[0].suffix(2)) else { return nil }
        let clock = fields[1].prefix(8).split(separator: ":").compactMap { Int($0) }
        guard clock.count == 3 else { return nil }
        let calendar = Calendar.current
        let year = calendar.component(.year, from: now)
        let components = DateComponents(year: year, month: month, day: day,
                                        hour: clock[0], minute: clock[1], second: clock[2])
        guard let date = calendar.date(from: components) else { return nil }
        return date.timeIntervalSince(now) > 180 * 24 * 60 * 60
            ? calendar.date(byAdding: .year, value: -1, to: date) : date
    }
}

final class AntigravityLog {
    private static let readLimit: UInt64 = 256 * 1024
    private let url: URL
    private var identity: (device: dev_t, inode: ino_t)?
    private var offset: UInt64 = 0
    private var partialLine = Data()
    private var discardPartialLine = false
    private let parser = AntigravityLogParser()

    init(url: URL = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Logs/Antigravity/language_server.log")) {
        self.url = url
    }

    func read(skipExisting: Bool = false, now: Date = Date()) -> [AntigravityObservation] {
        guard let file = try? FileHandle(forReadingFrom: url) else {
            if skipExisting { identity = nil }
            return []
        }
        defer { try? file.close() }
        var info = stat()
        guard fstat(file.fileDescriptor, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG,
              info.st_size >= 0 else { return [] }
        let length = UInt64(info.st_size)
        if skipExisting || identity == nil {
            identity = (info.st_dev, info.st_ino)
            offset = length
            partialLine.removeAll()
            discardPartialLine = false
            return []
        }
        if identity?.device != info.st_dev || identity?.inode != info.st_ino || offset > length {
            identity = (info.st_dev, info.st_ino)
            offset = 0
            partialLine.removeAll()
            discardPartialLine = false
        }
        guard length > offset else { return [] }
        let skipped = length - offset > Self.readLimit
        if skipped {
            offset = length - Self.readLimit
            partialLine.removeAll()
            discardPartialLine = true
        }
        guard (try? file.seek(toOffset: offset)) != nil,
              let data = try? file.read(upToCount: Int(length - offset)) else { return [] }
        offset += UInt64(data.count)
        partialLine.append(data)
        guard let end = partialLine.lastIndex(of: 10) else {
            if partialLine.count > Self.readLimit {
                partialLine.removeAll()
                discardPartialLine = true
            }
            return []
        }
        let lines = String(decoding: partialLine[..<end], as: UTF8.self)
            .split(separator: "\n", omittingEmptySubsequences: false)
        partialLine = Data(partialLine[(end + 1)...])
        let completeLines = discardPartialLine ? lines.dropFirst() : lines[...]
        discardPartialLine = false
        return completeLines.compactMap {
            let line = String($0)
            guard let event = parser.event(in: line), let date = AntigravityObservation.timestamp(in: line, relativeTo: now)
            else { return nil }
            return AntigravityObservation(event: event, date: date)
        }
    }
}

struct AntigravityHealth {
    enum Status: String {
        case unverified = "模型未验证"
        case awaitingResponse = "接口可达 · 等待模型响应"
        case verified = "模型接口已响应"
        case regionRejected = "地区校验拒绝"
        case unattributedRejection = "地区校验拒绝 · 节点待确认"
        case authentication = "登录异常"
        case quota = "配额异常"
        case rateLimited = "请求限流"
        case other = "请求异常"
        case unattributed = "模型请求已观察，节点待确认"
    }

    private var last: (status: Status, time: TimeInterval)?
    private var previousRejection: TimeInterval?
    private var repeatedRejection: TimeInterval?
    private var candidateSince: TimeInterval?

    mutating func awaitResponse(at time: TimeInterval) {
        self = AntigravityHealth()
        candidateSince = time
        last = (.awaitingResponse, time)
    }

    mutating func record(_ event: AntigravityEvent, at time: TimeInterval, onCurrentNode: Bool) {
        let status: Status
        switch event {
        case .response: status = onCurrentNode ? .verified : .unattributed
        case .regionRejected: status = onCurrentNode ? .regionRejected : .unattributedRejection
        case .authentication: status = .authentication
        case .quota: status = .quota
        case .rateLimited: status = .rateLimited
        case .other: status = .other
        }
        if status == .regionRejected {
            // 日志检查点已跳过切换前的行。容许日志时间以整秒解析的精度差。
            if let candidateSince, (-1...300).contains(time - candidateSince) {
                repeatedRejection = time
            } else {
                repeatedRejection = previousRejection.flatMap { (0...90).contains(time - $0) ? $0 : nil }
            }
            candidateSince = nil
            previousRejection = time
        } else {
            previousRejection = nil
            repeatedRejection = nil
            if status == .verified { candidateSince = nil }
        }
        last = (status, time)
    }

    func shouldSwitch(at time: TimeInterval) -> Bool {
        repeatedRejection.map { time - $0 <= 90 } ?? false
    }

    func status(at time: TimeInterval) -> Status {
        guard let last, time - last.time <= 300 else { return .unverified }
        return last.status
    }

    mutating func reset() { self = AntigravityHealth() }
}
