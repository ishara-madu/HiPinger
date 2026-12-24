import Cocoa
import CryptoKit
import Darwin
import ImageIO
import os.lock

// MARK: - Models
enum PingMode: String, CaseIterable {
    case http = "HTTP"
    case icmp = "ICMP"
}

enum SpeedUnit: String, CaseIterable {
    case bytes = "MB/s"
    case bits = "Mbps"
}

// Menu Bar එකේ පෙන්වන speed direction mode එක
enum MenuBarSpeedDisplay: String, CaseIterable {
    case both = "Both"
    case download = "↓ Only"
    case upload = "↑ Only"
}

struct LTEBandOption: Equatable {
    let id: String
    let shortName: String
    let subtitle: String
    let hex: String
    let mode: String

    static let all: [LTEBandOption] = [
        LTEBandOption(id: "auto4g", shortName: "Auto 4G", subtitle: "All LTE",  hex: "7FFFFFFFFFFFFFFF", mode: "03"),
        LTEBandOption(id: "b1",     shortName: "Band 1",  subtitle: "2100",     hex: "1",                mode: "03"),
        LTEBandOption(id: "b3",     shortName: "Band 3",  subtitle: "1800",     hex: "4",                mode: "03"),
        LTEBandOption(id: "b7",     shortName: "Band 7",  subtitle: "2600",     hex: "40",               mode: "03"),
        LTEBandOption(id: "b8",     shortName: "Band 8",  subtitle: "900",      hex: "80",               mode: "03"),
        LTEBandOption(id: "b20",    shortName: "Band 20", subtitle: "800",      hex: "80000",            mode: "03"),
        LTEBandOption(id: "b38",    shortName: "Band 38", subtitle: "2600 TDD", hex: "2000000000",       mode: "03"),
        LTEBandOption(id: "b1b3",   shortName: "B1 + B3", subtitle: "Dual",     hex: "5",                mode: "03"),
        LTEBandOption(id: "auto",   shortName: "3G / 4G", subtitle: "Auto",     hex: "7FFFFFFFFFFFFFFF", mode: "00")
    ]
}

struct SignalSnapshot {
    let rsrp: String
    let sinr: String
    let rsrq: String
    let selectedMode: String?
    let selectedHex: String?
}

enum LoginResult {
    case success
    case failed(code: String)
    case unreachable
}

enum SignalFetchResult {
    case success(SignalSnapshot)
    case offline
    case authError(code: String)
}

enum ToastStyle {
    case success, error, info

    var color: NSColor {
        switch self {
        case .success: return NSColor(srgbRed: 0.14, green: 0.62, blue: 0.39, alpha: 0.96)
        case .error:   return NSColor(srgbRed: 0.80, green: 0.24, blue: 0.28, alpha: 0.96)
        case .info:    return NSColor(srgbRed: 0.20, green: 0.48, blue: 0.88, alpha: 0.96)
        }
    }
}

struct SnackbarMessage {
    let text: String
    let style: ToastStyle
}

private enum Palette {
    static let bgCanvas = NSColor(srgbRed: 0.08, green: 0.09, blue: 0.12, alpha: 1)
    static let card = NSColor(srgbRed: 0.12, green: 0.14, blue: 0.18, alpha: 1)
    static let cardSubtle = NSColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.045)
    static let inputBg = NSColor(srgbRed: 0, green: 0, blue: 0, alpha: 0.28)
    static let border = NSColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.07)
    static let divider = NSColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.08)
    static let textPrimary = NSColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.95)
    static let textSecondary = NSColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.56)
    static let textMuted = NSColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.40)
    static let accentBlue = NSColor(srgbRed: 0.20, green: 0.52, blue: 0.95, alpha: 1)
    static let accentCyan = NSColor(srgbRed: 0.20, green: 0.78, blue: 0.74, alpha: 1)
    static let green = NSColor(srgbRed: 0.24, green: 0.84, blue: 0.54, alpha: 1)
    static let amber = NSColor(srgbRed: 0.98, green: 0.72, blue: 0.24, alpha: 1)
    static let red = NSColor(srgbRed: 0.95, green: 0.36, blue: 0.38, alpha: 1)
    static let grayDot = NSColor(srgbRed: 0.55, green: 0.58, blue: 0.64, alpha: 1)
}

func normalizeHex(_ raw: String) -> String {
    let cleaned = raw.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
    let trimmed = cleaned.drop(while: { $0 == "0" })
    return trimmed.isEmpty ? "0" : String(trimmed)
}

// MARK: - Low-Overhead Network Speed Monitor (sysctl NET_RT_IFLIST2 + reused buffer)
final class NetworkSpeedMonitor {
    private struct InterfaceID: Hashable {
        let lo: UInt64
        let hi: UInt64

        init?(bytes: UnsafePointer<UInt8>, length: Int) {
            guard length >= 2 else { return nil }
            let isEn = (bytes[0] == 0x65 && bytes[1] == 0x6e) // "en"
            let isPdp = length >= 6 &&
                bytes[0] == 0x70 && bytes[1] == 0x64 && bytes[2] == 0x70 &&
                bytes[3] == 0x5f && bytes[4] == 0x69 && bytes[5] == 0x70 // "pdp_ip"
            guard isEn || isPdp else { return nil }

            let count = min(length, 16)
            var lo: UInt64 = 0
            var hi: UInt64 = 0
            for i in 0..<count {
                let b = UInt64(bytes[i])
                if i < 8 {
                    lo |= b << (i * 8)
                } else {
                    hi |= b << ((i - 8) * 8)
                }
            }
            self.lo = lo
            self.hi = hi
        }
    }

    private var sysctlBuffer: [UInt8] = []
    private var prevCounters: [InterfaceID: (rx: UInt64, tx: UInt64)] = [:]
    private var currCounters: [InterfaceID: (rx: UInt64, tx: UInt64)] = [:]
    private var lastTimestamp: TimeInterval?

    func resetBaseline() {
        lastTimestamp = nil
        prevCounters.removeAll(keepingCapacity: true)
    }

    func sample() -> (downBytesPerSec: Double, upBytesPerSec: Double) {
        var mib: [Int32] = [CTL_NET, PF_ROUTE, 0, 0, NET_RT_IFLIST2, 0]
        var needed: Int = 0
        guard sysctl(&mib, UInt32(mib.count), nil, &needed, nil, 0) == 0, needed > 0 else {
            return (0, 0)
        }
        if sysctlBuffer.count < needed {
            sysctlBuffer = [UInt8](repeating: 0, count: needed + 2048)
        }
        var actualSize = sysctlBuffer.count
        guard sysctl(&mib, UInt32(mib.count), &sysctlBuffer, &actualSize, nil, 0) == 0, actualSize > 0 else {
            return (0, 0)
        }

        currCounters.removeAll(keepingCapacity: true)
        let hdrStride = MemoryLayout<if_msghdr2>.stride
        let sdlSize = MemoryLayout<sockaddr_dl>.size
        let typeOffset = MemoryLayout<if_msghdr>.offset(of: \.ifm_type) ?? 3
        let sdlDataOffset = MemoryLayout<sockaddr_dl>.offset(of: \.sdl_data) ?? 8

        sysctlBuffer.withUnsafeBytes { rawBuf in
            guard let base = rawBuf.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
            var offset = 0
            while offset + 4 <= actualSize {
                var msgLenU16: UInt16 = 0
                memcpy(&msgLenU16, base + offset, 2)
                let msgLen = Int(msgLenU16)
                guard msgLen >= 4, offset + msgLen <= actualSize else { break }

                let msgType = base[offset + typeOffset]
                if msgType == UInt8(RTM_IFINFO2), msgLen >= hdrStride + sdlSize {
                    var hdr = if_msghdr2()
                    memcpy(&hdr, base + offset, MemoryLayout<if_msghdr2>.size)
                    let isUpAndRunning = (hdr.ifm_flags & (IFF_UP | IFF_RUNNING)) == (IFF_UP | IFF_RUNNING)
                    let isLoopback = (hdr.ifm_flags & IFF_LOOPBACK) != 0

                    if isUpAndRunning && !isLoopback {
                        let sdlBase = base + offset + hdrStride
                        var sdl = sockaddr_dl()
                        memcpy(&sdl, sdlBase, sdlSize)
                        let nameLen = Int(sdl.sdl_nlen)
                        if sdl.sdl_family == UInt8(AF_LINK),
                           nameLen >= 2,
                           hdrStride + sdlDataOffset + nameLen <= msgLen,
                           let id = InterfaceID(bytes: sdlBase + sdlDataOffset, length: nameLen) {
                            currCounters[id] = (hdr.ifm_data.ifi_ibytes, hdr.ifm_data.ifi_obytes)
                        }
                    }
                }
                offset += msgLen
            }
        }

        let now = ProcessInfo.processInfo.systemUptime
        guard let prevTime = lastTimestamp else {
            lastTimestamp = now
            swap(&prevCounters, &currCounters)
            return (0, 0)
        }

        let elapsed = max(now - prevTime, 0.2)
        var totalRxDelta: UInt64 = 0
        var totalTxDelta: UInt64 = 0

        for (id, cur) in currCounters {
            if let prev = prevCounters[id] {
                if cur.rx >= prev.rx { totalRxDelta &+= (cur.rx - prev.rx) }
                if cur.tx >= prev.tx { totalTxDelta &+= (cur.tx - prev.tx) }
            }
        }

        lastTimestamp = now
        swap(&prevCounters, &currCounters)
        return (Double(totalRxDelta) / elapsed, Double(totalTxDelta) / elapsed)
    }

    static func format(bytesPerSec: Double, unit: SpeedUnit) -> String {
        switch unit {
        case .bytes:
            if bytesPerSec < 1024 {
                return "0 KB/s"
            } else if bytesPerSec < 1_048_576 {
                return "\(Int((bytesPerSec / 1024.0).rounded())) KB/s"
            } else if bytesPerSec < 104_857_600 {
                let tenths = Int(((bytesPerSec / 1_048_576.0) * 10.0).rounded())
                return "\(tenths / 10).\(tenths % 10) MB/s"
            } else {
                return "\(Int((bytesPerSec / 1_048_576.0).rounded())) MB/s"
            }
        case .bits:
            let bits = bytesPerSec * 8.0
            if bits < 1000 {
                return "0 Kbps"
            } else if bits < 1_000_000 {
                return "\(Int((bits / 1000.0).rounded())) Kbps"
            } else if bits < 100_000_000 {
                let tenths = Int(((bits / 1_000_000.0) * 10.0).rounded())
                return "\(tenths / 10).\(tenths % 10) Mbps"
            } else {
                return "\(Int((bits / 1_000_000.0).rounded())) Mbps"
            }
        }
    }
}

// MARK: - In-Process ICMP Ping (No /sbin/ping subprocess)
enum NativeICMPPing {
    private static func checksum(_ bytes: [UInt8]) -> UInt16 {
        var sum: UInt32 = 0
        var i = 0
        while i + 1 < bytes.count {
            sum += (UInt32(bytes[i]) << 8) | UInt32(bytes[i + 1])
            i += 2
        }
        if i < bytes.count {
            sum += UInt32(bytes[i]) << 8
        }
        while (sum >> 16) != 0 {
            sum = (sum & 0xFFFF) + (sum >> 16)
        }
        return ~UInt16(sum & 0xFFFF)
    }

    static func ping(host: String, sequence: UInt16, timeoutSeconds: Double = 2.0) -> Int? {
        guard !host.isEmpty else { return nil }

        var hints = addrinfo()
        hints.ai_family = AF_INET
        hints.ai_socktype = SOCK_DGRAM
        hints.ai_protocol = 0

        var resultPtr: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(host, nil, &hints, &resultPtr) == 0, let addrInfo = resultPtr else {
            return nil
        }
        defer { freeaddrinfo(addrInfo) }

        guard addrInfo.pointee.ai_family == AF_INET,
              let destAddr = addrInfo.pointee.ai_addr else {
            return nil
        }

        let fd = socket(AF_INET, SOCK_DGRAM, IPPROTO_ICMP)
        guard fd >= 0 else { return nil }
        defer { close(fd) }

        let ident = UInt16(truncatingIfNeeded: ProcessInfo.processInfo.processIdentifier)
        var packet: [UInt8] = [
            8, 0, 0, 0,
            UInt8(ident >> 8), UInt8(ident & 0xFF),
            UInt8(sequence >> 8), UInt8(sequence & 0xFF),
            0x48, 0x69, 0x50, 0x69, 0x6e, 0x67, 0x65, 0x72
        ]
        let csum = checksum(packet)
        packet[2] = UInt8(csum >> 8)
        packet[3] = UInt8(csum & 0xFF)

        let deadline = ProcessInfo.processInfo.systemUptime + timeoutSeconds
        let start = ProcessInfo.processInfo.systemUptime
        let sent = packet.withUnsafeBytes { buf -> Int in
            sendto(fd, buf.baseAddress, buf.count, 0, destAddr, addrInfo.pointee.ai_addrlen)
        }
        guard sent == packet.count else { return nil }

        var recvBuf = [UInt8](repeating: 0, count: 128)
        while true {
            let remaining = deadline - ProcessInfo.processInfo.systemUptime
            if remaining <= 0 { return nil }

            let secs = Int(remaining)
            let usecs = Int32((remaining - Double(secs)) * 1_000_000.0)
            var tv = timeval(tv_sec: secs, tv_usec: max(usecs, 1000))
            _ = setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

            let received = recvfrom(fd, &recvBuf, recvBuf.count, 0, nil, nil)
            if received <= 0 { return nil }

            let elapsedMs = Int(((ProcessInfo.processInfo.systemUptime - start) * 1000.0).rounded())
            if received >= 8 {
                let firstByte = recvBuf[0]
                if (firstByte >> 4) == 4 {
                    let ihl = Int(firstByte & 0x0F) * 4
                    if received >= ihl + 8 && recvBuf[ihl] == 0 && recvBuf[ihl + 1] == 0 {
                        let replySeq = (UInt16(recvBuf[ihl + 6]) << 8) | UInt16(recvBuf[ihl + 7])
                        if replySeq == sequence { return max(elapsedMs, 0) }
                    }
                } else if firstByte == 0 && recvBuf[1] == 0 {
                    let replySeq = (UInt16(recvBuf[6]) << 8) | UInt16(recvBuf[7])
                    if replySeq == sequence { return max(elapsedMs, 0) }
                }
            }
        }
    }
}

// MARK: - Huawei B315s-22 HiLink API Client (lazy URLSession, minimal router load)
final class HuaweiClient {
    private static let hexDigits: [UInt8] = Array("0123456789abcdef".utf8)

    private var baseURL: String = "http://192.168.8.1"
    private var username: String = "admin"
    private var password: String = "admin"

    private var session: URLSession? = nil
    private var sessionCookie: String = ""
    private var token: String = ""

    private func getSession() -> URLSession {
        if let existing = session { return existing }
        let cfg = URLSessionConfiguration.ephemeral
        cfg.httpShouldSetCookies = false
        cfg.httpCookieStorage = nil
        cfg.httpMaximumConnectionsPerHost = 1
        cfg.timeoutIntervalForRequest = 4
        cfg.timeoutIntervalForResource = 5
        cfg.urlCache = nil
        cfg.requestCachePolicy = .reloadIgnoringLocalCacheData
        let created = URLSession(configuration: cfg)
        session = created
        return created
    }

    // Popover වහලා තියෙනකොට CFNetwork buffers/threads නිදහස් කරයි (cookie/token තබා ගනී)
    func releaseIdleSession() {
        session?.finishTasksAndInvalidate()
        session = nil
    }

    func configure(routerIP: String, user: String, pass: String) {
        let trimmed = routerIP.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("http://") || trimmed.hasPrefix("https://") {
            baseURL = trimmed.hasSuffix("/") ? String(trimmed.dropLast()) : trimmed
        } else {
            baseURL = "http://\(trimmed)"
        }
        username = user
        password = pass
    }

    private func isSessionError(_ code: String) -> Bool {
        code == "100003" || code == "125001" || code == "125002" || code == "125003"
    }

    private func isTokenError(_ code: String) -> Bool {
        code == "125001" || code == "125002" || code == "125003"
    }

    private func isCredentialOrLockError(_ code: String) -> Bool {
        code == "108003" || code == "108005" || code == "108006" || code == "108007" || code == "108008"
    }

    func resetSession() {
        sessionCookie = ""
        token = ""
    }

    private func sha256Hex(_ str: String) -> String {
        let digest = SHA256.hash(data: Data(str.utf8))
        var bytes = [UInt8]()
        bytes.reserveCapacity(64)
        for byte in digest {
            bytes.append(Self.hexDigits[Int(byte >> 4)])
            bytes.append(Self.hexDigits[Int(byte & 0x0F)])
        }
        return String(decoding: bytes, as: UTF8.self)
    }

    private func b64(_ str: String) -> String {
        Data(str.utf8).base64EncodedString()
    }

    private func xmlTag(_ tag: String, in xml: String) -> String? {
        guard let start = xml.range(of: "<\(tag)>"),
              let end = xml.range(of: "</\(tag)>", range: start.upperBound..<xml.endIndex) else {
            return nil
        }
        return String(xml[start.upperBound..<end.lowerBound])
    }

    private func extractSessionID(from setCookie: String) -> String? {
        guard let start = setCookie.range(of: "SessionID=")?.lowerBound else { return nil }
        let tail = setCookie[start...]
        let end = tail.firstIndex(of: ";") ?? tail.endIndex
        let value = tail[..<end]
        return value.count > "SessionID=".count ? String(value) : nil
    }

    private func request(path: String, method: String = "GET", body: String? = nil, useToken: Bool = false) -> (String?, HTTPURLResponse?) {
        guard let url = URL(string: baseURL + path) else { return (nil, nil) }
        var req = URLRequest(url: url)
        req.httpMethod = method
        req.setValue("XMLHttpRequest", forHTTPHeaderField: "X-Requested-With")
        if !sessionCookie.isEmpty { req.setValue(sessionCookie, forHTTPHeaderField: "Cookie") }
        if useToken && !token.isEmpty { req.setValue(token, forHTTPHeaderField: "__RequestVerificationToken") }
        if let body = body {
            req.httpBody = Data(body.utf8)
            req.setValue("application/x-www-form-urlencoded; charset=UTF-8", forHTTPHeaderField: "Content-Type")
        }

        let sem = DispatchSemaphore(value: 0)
        var outBody: String?
        var outResp: HTTPURLResponse?
        getSession().dataTask(with: req) { data, resp, _ in
            if let data = data { outBody = String(data: data, encoding: .utf8) }
            outResp = resp as? HTTPURLResponse
            sem.signal()
        }.resume()
        sem.wait()

        if let r = outResp {
            if let sc = r.value(forHTTPHeaderField: "Set-Cookie"), let sid = extractSessionID(from: sc) {
                sessionCookie = sid
            }
            if let newTok = r.value(forHTTPHeaderField: "__RequestVerificationTokenone") ?? r.value(forHTTPHeaderField: "__RequestVerificationToken"), !newTok.isEmpty {
                token = newTok
            }
        }
        return (outBody, outResp)
    }

    func fetchSesTok() -> Bool {
        let (xml, _) = request(path: "/api/webserver/SesTokInfo")
        guard let xml = xml else { return false }
        if let ses = xmlTag("SesInfo", in: xml), !ses.isEmpty { sessionCookie = ses }
        if let tok = xmlTag("TokInfo", in: xml), !tok.isEmpty { token = tok }
        return !sessionCookie.isEmpty && !token.isEmpty
    }

    func loginIfNeeded(forceReset: Bool = false) -> LoginResult {
        if forceReset {
            resetSession()
        }
        if sessionCookie.isEmpty || token.isEmpty {
            guard fetchSesTok() else { return .unreachable }
        }
        let (stateXML, _) = request(path: "/api/user/state-login")
        guard let s = stateXML else { return .unreachable }
        if xmlTag("State", in: s) == "0" {
            if token.isEmpty { _ = fetchSesTok() }
            return .success
        }

        let pwType = xmlTag("password_type", in: s) ?? "4"
        let encodedPass: String
        if pwType == "4" {
            let step1 = b64(sha256Hex(password))
            encodedPass = b64(sha256Hex(username + step1 + token))
        } else {
            encodedPass = b64(password)
        }

        let xml = """
        <?xml version="1.0" encoding="UTF-8"?>
        <request>
        <Username>\(username)</Username>
        <Password>\(encodedPass)</Password>
        <password_type>\(pwType)</password_type>
        </request>
        """
        let (respXML, _) = request(path: "/api/user/login", method: "POST", body: xml, useToken: true)
        guard let r = respXML else { return .unreachable }
        if r.contains("<response>OK</response>") {
            return .success
        }
        let errCode = xmlTag("code", in: r) ?? "Unknown"
        return .failed(code: errCode)
    }

    private func sendNetMode(hex: String, mode: String) -> (String?, HTTPURLResponse?) {
        let xml = """
        <?xml version="1.0" encoding="UTF-8"?>
        <request>
        <NetworkMode>\(mode)</NetworkMode>
        <NetworkBand>3FFFFFFF</NetworkBand>
        <LTEBand>\(hex)</LTEBand>
        </request>
        """
        return request(path: "/api/net/net-mode", method: "POST", body: xml, useToken: true)
    }

    func setLTEBand(hex: String, mode: String) -> Result<String, Error> {
        switch loginIfNeeded() {
        case .success:
            break
        case .unreachable:
            return .failure(NSError(domain: "HiPinger", code: 3, userInfo: [NSLocalizedDescriptionKey: "Router unreachable (IP/Connection බලන්න)"]))
        case .failed(let code):
            return .failure(NSError(domain: "HiPinger", code: 1, userInfo: [NSLocalizedDescriptionKey: "Router login failed (Code: \(code))"]))
        }
        if token.isEmpty { _ = fetchSesTok() }

        var (respXML, _) = sendNetMode(hex: hex, mode: mode)
        if let r = respXML, r.contains("<error>"),
           let errCode = xmlTag("code", in: r), isSessionError(errCode) {
            if case .success = loginIfNeeded(forceReset: true) {
                (respXML, _) = sendNetMode(hex: hex, mode: mode)
            }
        }

        if let r = respXML, r.contains("<response>OK</response>") {
            return .success("OK")
        }
        let errCode = respXML.flatMap { xmlTag("code", in: $0) } ?? "Unknown"
        return .failure(NSError(domain: "HiPinger", code: 2, userInfo: [NSLocalizedDescriptionKey: "Band change error (Code: \(errCode))"]))
    }

    func fetchStatus(includeNetMode: Bool, allowLogin: Bool) -> SignalFetchResult {
        if sessionCookie.isEmpty {
            guard fetchSesTok() else { return .offline }
        }

        var didAttemptLogin = false
        var (sigXML, _) = request(path: "/api/device/signal")
        guard var sig = sigXML else { return .offline }

        if sig.contains("<error>") {
            let errCode = xmlTag("code", in: sig) ?? ""
            if isSessionError(errCode) {
                guard allowLogin else { return .authError(code: errCode) }
                didAttemptLogin = true
                switch loginIfNeeded(forceReset: isTokenError(errCode)) {
                case .success:
                    (sigXML, _) = request(path: "/api/device/signal")
                    guard let retrySig = sigXML else { return .offline }
                    sig = retrySig
                case .failed(let code):
                    return .authError(code: code)
                case .unreachable:
                    return .offline
                }
            } else if isCredentialOrLockError(errCode) {
                return .authError(code: errCode)
            } else {
                return .offline
            }
        }

        guard sig.contains("<rsrp>") else { return .offline }

        var netMode: String? = nil
        var lteHex: String? = nil

        if includeNetMode {
            var (modeXML, _) = request(path: "/api/net/net-mode")
            if let m = modeXML, m.contains("<error>"),
               let errCode = xmlTag("code", in: m), isSessionError(errCode),
               !didAttemptLogin, allowLogin {
                if case .success = loginIfNeeded(forceReset: isTokenError(errCode)) {
                    (modeXML, _) = request(path: "/api/net/net-mode")
                }
            }
            if let m = modeXML, !m.contains("<error>") {
                netMode = xmlTag("NetworkMode", in: m) ?? ""
                lteHex = normalizeHex(xmlTag("LTEBand", in: m) ?? "")
            }
        }

        let rsrp = xmlTag("rsrp", in: sig) ?? "-"
        let sinr = xmlTag("sinr", in: sig) ?? "-"
        let rsrq = xmlTag("rsrq", in: sig) ?? "-"

        return .success(SignalSnapshot(
            rsrp: rsrp,
            sinr: sinr,
            rsrq: rsrq,
            selectedMode: netMode,
            selectedHex: lteHex
        ))
    }
}

// MARK: - Store / Controller (Pure Swift, zero Combine/SwiftUI overhead)
final class HiPingerStore {
    private struct SpeedConfig {
        var unit: SpeedUnit
        var displayMode: MenuBarSpeedDisplay
        var isSwitching: Bool
        var isPopoverOpen: Bool
    }

    var isOnline = false
    var rsrp = "--"
    var sinr = "--"
    var rsrq = "--"
    var selectedBandId: String? = nil
    var switchingBandId: String? = nil

    var downSpeedText = "0 KB/s"
    var upSpeedText = "0 KB/s"
    var speedUnit: SpeedUnit
    var menuBarSpeedDisplay: MenuBarSpeedDisplay

    var pingerEnabled = false
    var pingMode: PingMode
    var latencyMs: Int? = nil
    var pingStatusText = "Idle"

    var routerIP: String
    var routerUser: String
    var routerPass: String
    var targetHost: String
    var targetHostnameDisplay: String
    var pingInterval: Double

    var showSettings = false
    var snackbar: SnackbarMessage? = nil

    var onMenuBarUpdate: ((String) -> Void)?
    var onStateChange: (() -> Void)?
    var onSettingsVisibilityChange: (() -> Void)?

    private let client = HuaweiClient()
    private let speedMonitor = NetworkSpeedMonitor()
    private let speedQueue = DispatchQueue(label: "hipinger.speed", qos: .utility)
    private let routerQueue = DispatchQueue(label: "hipinger.router", qos: .utility)
    private let pingQueue = DispatchQueue(label: "hipinger.ping", qos: .utility)

    private var speedTimer: DispatchSourceTimer?
    private var signalTimer: DispatchSourceTimer?
    private var pingTimer: DispatchSourceTimer?
    private var pingSession: URLSession? = nil
    private var snackbarWorkItem: DispatchWorkItem?

    private var speedLock = os_unfair_lock_s()
    private var speedConfig: SpeedConfig
    private var rawDownBytesPerSec: Double = 0
    private var rawUpBytesPerSec: Double = 0
    private var lastMenuBarTitle = ""
    private var lastSentDown = "0 KB/s"
    private var lastSentUp = "0 KB/s"

    private var isSystemAsleep = false
    private var isPinging = false
    private var pingGeneration = 0
    private var pingSequence: UInt16 = 0

    // Popover එක open කරලා තියෙන වෙලාවට විතරක් රවුටරේට request යවන්න state/backoff තබා ගනී
    private let signalPollInterval: TimeInterval = 5.0
    private let popoverOpenCooldown: TimeInterval = 3.0
    private let netModeCacheTTL: TimeInterval = 30.0
    private let offlineBackoffBase: TimeInterval = 15.0
    private let offlineBackoffMax: TimeInterval = 30.0
    private let authBackoffDuration: TimeInterval = 60.0

    private var isPopoverOpen = false
    private var isRefreshing = false
    private var lastRefreshAttemptAt: Date? = nil
    private var lastNetModeFetchAt: Date? = nil
    private var nextAutoPollAt: Date = .distantPast
    private var consecutiveOfflineCount = 0
    private var authBackoffUntil: Date = .distantPast
    private var lastAuthToastAt: Date = .distantPast

    init() {
        let ud = UserDefaults.standard
        let savedIP = ud.string(forKey: "routerIP") ?? "192.168.8.1"
        let savedUser = ud.string(forKey: "routerUser") ?? "admin"
        let savedPass = ud.string(forKey: "routerPass") ?? "Isb2002@madu"
        let savedHost = ud.string(forKey: "keepAliveHost") ?? "https://fast.com"
        let savedInterval = ud.double(forKey: "pingInterval")
        let savedMode = PingMode(rawValue: ud.string(forKey: "pingMode") ?? "HTTP") ?? .http
        let savedUnit = SpeedUnit(rawValue: ud.string(forKey: "speedUnit") ?? "MB/s") ?? .bytes
        let savedDisplay = MenuBarSpeedDisplay(rawValue: ud.string(forKey: "menuBarSpeedDisplay") ?? "Both") ?? .both

        self.routerIP = savedIP
        self.routerUser = savedUser
        self.routerPass = savedPass
        self.targetHost = savedHost
        self.targetHostnameDisplay = Self.extractHostname(from: savedHost)
        self.pingInterval = savedInterval >= 1.0 ? savedInterval : 3.0
        self.pingMode = savedMode
        self.speedUnit = savedUnit
        self.menuBarSpeedDisplay = savedDisplay
        self.speedConfig = SpeedConfig(unit: savedUnit, displayMode: savedDisplay, isSwitching: false, isPopoverOpen: false)

        client.configure(routerIP: savedIP, user: savedUser, pass: savedPass)

        registerSleepNotifications()
        startSpeedTimer()
    }

    deinit {
        NSWorkspace.shared.notificationCenter.removeObserver(self)
        stopSpeedTimer()
        stopSignalTimer()
        pingTimer?.cancel()
        pingSession?.finishTasksAndInvalidate()
    }

    private func registerSleepNotifications() {
        let nc = NSWorkspace.shared.notificationCenter
        nc.addObserver(self, selector: #selector(handleSleep), name: NSWorkspace.screensDidSleepNotification, object: nil)
        nc.addObserver(self, selector: #selector(handleSleep), name: NSWorkspace.willSleepNotification, object: nil)
        nc.addObserver(self, selector: #selector(handleWake), name: NSWorkspace.screensDidWakeNotification, object: nil)
        nc.addObserver(self, selector: #selector(handleWake), name: NSWorkspace.didWakeNotification, object: nil)
    }

    @objc private func handleSleep() {
        isSystemAsleep = true
        stopSpeedTimer()
        stopSignalTimer()
    }

    @objc private func handleWake() {
        guard isSystemAsleep else { return }
        isSystemAsleep = false
        speedQueue.async { [weak self] in
            self?.speedMonitor.resetBaseline()
        }
        startSpeedTimer()
        if isPopoverOpen {
            startSignalTimer()
        }
    }

    private func startSpeedTimer() {
        guard speedTimer == nil, !isSystemAsleep else { return }
        // Prime baseline off the main thread
        speedQueue.async { [weak self] in
            _ = self?.speedMonitor.sample()
        }
        let timer = DispatchSource.makeTimerSource(queue: speedQueue)
        timer.schedule(deadline: .now() + 1.0, repeating: 1.0, leeway: .milliseconds(250))
        timer.setEventHandler { [weak self] in
            self?.sampleSpeedOnBackground()
        }
        speedTimer = timer
        timer.resume()
    }

    private func stopSpeedTimer() {
        speedTimer?.cancel()
        speedTimer = nil
    }

    private func updateSpeedConfig(_ mutate: (inout SpeedConfig) -> Void) {
        os_unfair_lock_lock(&speedLock)
        mutate(&speedConfig)
        os_unfair_lock_unlock(&speedLock)
    }

    private func readSpeedConfig() -> SpeedConfig {
        os_unfair_lock_lock(&speedLock)
        let cfg = speedConfig
        os_unfair_lock_unlock(&speedLock)
        return cfg
    }

    private func sampleSpeedOnBackground() {
        let reading = speedMonitor.sample()
        let cfg = readSpeedConfig()
        let downStr = NetworkSpeedMonitor.format(bytesPerSec: reading.downBytesPerSec, unit: cfg.unit)
        let upStr = NetworkSpeedMonitor.format(bytesPerSec: reading.upBytesPerSec, unit: cfg.unit)
        let title = Self.makeMenuBarTitle(down: downStr, up: upStr, mode: cfg.displayMode, isSwitching: cfg.isSwitching)

        os_unfair_lock_lock(&speedLock)
        rawDownBytesPerSec = reading.downBytesPerSec
        rawUpBytesPerSec = reading.upBytesPerSec
        let menuChanged = (title != lastMenuBarTitle)
        let speedChanged = cfg.isPopoverOpen && (downStr != lastSentDown || upStr != lastSentUp)
        if menuChanged { lastMenuBarTitle = title }
        if speedChanged {
            lastSentDown = downStr
            lastSentUp = upStr
        }
        os_unfair_lock_unlock(&speedLock)

        guard menuChanged || speedChanged else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            if menuChanged {
                self.onMenuBarUpdate?(title)
            }
            if speedChanged {
                self.downSpeedText = downStr
                self.upSpeedText = upStr
                self.onStateChange?()
            }
        }
    }

    private static func makeMenuBarTitle(down: String, up: String, mode: MenuBarSpeedDisplay, isSwitching: Bool) -> String {
        if isSwitching { return "Switching..." }
        switch mode {
        case .both: return "↓ \(down)  ↑ \(up)"
        case .download: return "↓ \(down)"
        case .upload: return "↑ \(up)"
        }
    }

    func syncSpeedTextsAndMenuBar() {
        os_unfair_lock_lock(&speedLock)
        let cfg = speedConfig
        let downBps = rawDownBytesPerSec
        let upBps = rawUpBytesPerSec
        os_unfair_lock_unlock(&speedLock)

        let downStr = NetworkSpeedMonitor.format(bytesPerSec: downBps, unit: cfg.unit)
        let upStr = NetworkSpeedMonitor.format(bytesPerSec: upBps, unit: cfg.unit)
        let title = Self.makeMenuBarTitle(down: downStr, up: upStr, mode: cfg.displayMode, isSwitching: cfg.isSwitching)

        os_unfair_lock_lock(&speedLock)
        lastSentDown = downStr
        lastSentUp = upStr
        let menuChanged = (title != lastMenuBarTitle)
        if menuChanged { lastMenuBarTitle = title }
        os_unfair_lock_unlock(&speedLock)

        downSpeedText = downStr
        upSpeedText = upStr
        if menuChanged {
            onMenuBarUpdate?(title)
        }
    }

    func setPopoverVisible(_ visible: Bool) {
        isPopoverOpen = visible
        updateSpeedConfig { $0.isPopoverOpen = visible }

        if visible {
            syncSpeedTextsAndMenuBar()
            startSignalTimer()
            guard !showSettings, switchingBandId == nil else { return }
            let elapsedSinceLast = lastRefreshAttemptAt.map { Date().timeIntervalSince($0) } ?? .infinity
            if elapsedSinceLast >= popoverOpenCooldown && Date() >= authBackoffUntil {
                refreshNow(silent: true, includeNetMode: shouldFetchNetMode(), force: false, bypassOfflineBackoff: true)
            }
        } else {
            stopSignalTimer()
            if !isRefreshing && switchingBandId == nil {
                routerQueue.async { [weak self] in
                    self?.client.releaseIdleSession()
                }
            }
        }
    }

    private func startSignalTimer() {
        stopSignalTimer()
        guard !isSystemAsleep else { return }
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now() + signalPollInterval, repeating: signalPollInterval, leeway: .milliseconds(500))
        timer.setEventHandler { [weak self] in
            guard let self = self,
                  self.isPopoverOpen,
                  !self.showSettings,
                  self.switchingBandId == nil else { return }
            self.refreshNow(silent: true, includeNetMode: self.shouldFetchNetMode(), force: false)
        }
        signalTimer = timer
        timer.resume()
    }

    private func stopSignalTimer() {
        signalTimer?.cancel()
        signalTimer = nil
    }

    private func shouldFetchNetMode() -> Bool {
        guard selectedBandId != nil, let last = lastNetModeFetchAt else { return true }
        return Date().timeIntervalSince(last) >= netModeCacheTTL
    }

    var activeBandSummary: String {
        if let selId = selectedBandId, let opt = LTEBandOption.all.first(where: { $0.id == selId }) {
            return opt.shortName
        }
        return "Unknown"
    }

    var signalColor: NSColor {
        guard isOnline else { return Palette.textMuted }
        let digits = rsrp.replacingOccurrences(of: "dBm", with: "").trimmingCharacters(in: .whitespaces)
        guard let val = Int(digits) else { return Palette.textMuted }
        if val >= -85 { return Palette.green }
        if val >= -100 { return Palette.amber }
        return Palette.red
    }

    var latencyColor: NSColor {
        guard pingerEnabled else { return Palette.textMuted }
        guard let ms = latencyMs else { return Palette.red }
        if ms < 80 { return Palette.green }
        if ms < 180 { return Palette.amber }
        return Palette.red
    }

    func toggleSettings(_ show: Bool) {
        guard showSettings != show else { return }
        showSettings = show
        onSettingsVisibilityChange?()
    }

    func showToast(_ text: String, style: ToastStyle) {
        snackbarWorkItem?.cancel()
        snackbar = SnackbarMessage(text: text, style: style)
        onStateChange?()

        let item = DispatchWorkItem { [weak self] in
            guard let self = self else { return }
            self.snackbar = nil
            self.onStateChange?()
        }
        snackbarWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.6, execute: item)
    }

    func refreshNow(silent: Bool = false, includeNetMode: Bool? = nil, force: Bool = false, bypassOfflineBackoff: Bool = false) {
        guard !isRefreshing, switchingBandId == nil else { return }
        let now = Date()
        if !force {
            if now < authBackoffUntil { return }
            if !bypassOfflineBackoff && now < nextAutoPollAt { return }
        } else {
            authBackoffUntil = .distantPast
            nextAutoPollAt = .distantPast
            consecutiveOfflineCount = 0
        }

        let fetchNetMode = force ? true : (includeNetMode ?? shouldFetchNetMode())
        let allowLogin = force || (now >= authBackoffUntil)

        isRefreshing = true
        lastRefreshAttemptAt = now

        routerQueue.async { [weak self] in
            guard let self = self else { return }
            let result = self.client.fetchStatus(includeNetMode: fetchNetMode, allowLogin: allowLogin)
            DispatchQueue.main.async {
                self.isRefreshing = false
                switch result {
                case .success(let s):
                    self.consecutiveOfflineCount = 0
                    self.nextAutoPollAt = .distantPast
                    self.authBackoffUntil = .distantPast
                    self.isOnline = true
                    self.rsrp = s.rsrp
                    self.sinr = s.sinr
                    self.rsrq = s.rsrq
                    if let mode = s.selectedMode, let hex = s.selectedHex {
                        self.selectedBandId = self.matchBandId(mode: mode, hex: hex)
                        self.lastNetModeFetchAt = Date()
                    }
                case .offline:
                    self.consecutiveOfflineCount += 1
                    let delay = min(self.offlineBackoffBase * Double(self.consecutiveOfflineCount), self.offlineBackoffMax)
                    self.nextAutoPollAt = Date().addingTimeInterval(delay)
                    self.isOnline = false
                    self.rsrp = "--"
                    self.sinr = "--"
                    self.rsrq = "--"
                    self.selectedBandId = nil
                    self.lastNetModeFetchAt = nil
                    if !silent {
                        self.showToast("Router unreachable (\(self.routerIP))", style: .error)
                    }
                case .authError(let code):
                    let backoffEnd = Date().addingTimeInterval(self.authBackoffDuration)
                    self.authBackoffUntil = backoffEnd
                    self.nextAutoPollAt = backoffEnd
                    self.isOnline = false
                    self.rsrp = "--"
                    self.sinr = "--"
                    self.rsrq = "--"
                    self.selectedBandId = nil
                    self.lastNetModeFetchAt = nil
                    if !silent || Date().timeIntervalSince(self.lastAuthToastAt) >= self.authBackoffDuration {
                        self.lastAuthToastAt = Date()
                        self.showToast("Router login error (Code: \(code))", style: .error)
                    }
                }
                if !self.isPopoverOpen && self.switchingBandId == nil {
                    self.routerQueue.async { [weak self] in
                        self?.client.releaseIdleSession()
                    }
                }
                self.onStateChange?()
            }
        }
    }

    private func matchBandId(mode: String, hex: String) -> String? {
        let cleanMode = mode.trimmingCharacters(in: .whitespacesAndNewlines)
        let normHex = normalizeHex(hex)
        if let exact = LTEBandOption.all.first(where: { $0.mode == cleanMode && normalizeHex($0.hex) == normHex }) {
            return exact.id
        }
        if cleanMode == "00" { return "auto" }
        return LTEBandOption.all.first(where: { $0.mode == "03" && normalizeHex($0.hex) == normHex })?.id
    }

    func selectBand(_ option: LTEBandOption) {
        guard switchingBandId == nil else { return }
        switchingBandId = option.id
        authBackoffUntil = .distantPast
        nextAutoPollAt = .distantPast
        updateSpeedConfig { $0.isSwitching = true }
        syncSpeedTextsAndMenuBar()
        onStateChange?()

        routerQueue.async { [weak self] in
            guard let self = self else { return }
            let result = self.client.setLTEBand(hex: option.hex, mode: option.mode)
            DispatchQueue.main.async {
                self.switchingBandId = nil
                self.updateSpeedConfig { $0.isSwitching = false }
                switch result {
                case .success:
                    self.selectedBandId = option.id
                    self.lastNetModeFetchAt = Date()
                    self.syncSpeedTextsAndMenuBar()
                    self.showToast("Switched to \(option.shortName)", style: .success)
                    DispatchQueue.main.asyncAfter(deadline: .now() + 2.2) { [weak self] in
                        guard let self = self else { return }
                        if self.isPopoverOpen {
                            self.refreshNow(silent: true, includeNetMode: true, force: true)
                        } else {
                            self.lastNetModeFetchAt = nil
                        }
                    }
                case .failure(let err):
                    let errCode = (err as NSError).code
                    if errCode == 1 {
                        self.authBackoffUntil = Date().addingTimeInterval(self.authBackoffDuration)
                        self.nextAutoPollAt = self.authBackoffUntil
                    } else if errCode == 3 {
                        self.consecutiveOfflineCount += 1
                        let delay = min(self.offlineBackoffBase * Double(self.consecutiveOfflineCount), self.offlineBackoffMax)
                        self.nextAutoPollAt = Date().addingTimeInterval(delay)
                    }
                    self.syncSpeedTextsAndMenuBar()
                    self.showToast(err.localizedDescription, style: .error)
                }
                if !self.isPopoverOpen && !self.isRefreshing {
                    self.routerQueue.async { [weak self] in
                        self?.client.releaseIdleSession()
                    }
                }
            }
        }
    }

    func setPinger(enabled: Bool) {
        pingerEnabled = enabled
        pingGeneration &+= 1
        isPinging = false
        pingTimer?.cancel()
        pingTimer = nil

        if enabled {
            pingStatusText = "..."
            latencyMs = nil
            let timer = DispatchSource.makeTimerSource(queue: .main)
            let leewayMs = Int(min(pingInterval * 0.1, 0.5) * 1000.0)
            timer.schedule(deadline: .now(), repeating: pingInterval, leeway: .milliseconds(max(leewayMs, 50)))
            timer.setEventHandler { [weak self] in
                self?.runSinglePing()
            }
            pingTimer = timer
            timer.resume()
            onStateChange?()
        } else {
            pingSession?.finishTasksAndInvalidate()
            pingSession = nil
            pingStatusText = "Idle"
            latencyMs = nil
            onStateChange?()
        }
    }

    func updatePingMode(_ newMode: PingMode) {
        pingMode = newMode
        UserDefaults.standard.set(newMode.rawValue, forKey: "pingMode")
        if newMode != .http {
            pingSession?.finishTasksAndInvalidate()
            pingSession = nil
        }
        if pingerEnabled {
            setPinger(enabled: true)
        } else {
            onStateChange?()
        }
    }

    func saveSettings(ip: String, user: String, pass: String, host: String, intervalText: String, unit: SpeedUnit, displayMode: MenuBarSpeedDisplay) {
        let ud = UserDefaults.standard
        let cleanIP = ip.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanUser = user.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanHost = host.trimmingCharacters(in: .whitespacesAndNewlines)

        let nextIP = cleanIP.isEmpty ? "192.168.8.1" : cleanIP
        let nextUser = cleanUser.isEmpty ? "admin" : cleanUser
        let nextHost = cleanHost.isEmpty ? "https://fast.com" : cleanHost
        let routerChanged = (nextIP != routerIP || nextUser != routerUser || pass != routerPass)

        routerIP = nextIP
        routerUser = nextUser
        routerPass = pass
        targetHost = nextHost
        targetHostnameDisplay = Self.extractHostname(from: nextHost)
        speedUnit = unit
        menuBarSpeedDisplay = displayMode

        if let sec = Double(intervalText.trimmingCharacters(in: .whitespaces)), sec >= 1.0 {
            pingInterval = min(sec, 60.0)
        }

        updateSpeedConfig {
            $0.unit = unit
            $0.displayMode = displayMode
        }

        ud.set(routerIP, forKey: "routerIP")
        ud.set(routerUser, forKey: "routerUser")
        ud.set(routerPass, forKey: "routerPass")
        ud.set(targetHost, forKey: "keepAliveHost")
        ud.set(pingInterval, forKey: "pingInterval")
        ud.set(speedUnit.rawValue, forKey: "speedUnit")
        ud.set(menuBarSpeedDisplay.rawValue, forKey: "menuBarSpeedDisplay")

        if routerChanged {
            authBackoffUntil = .distantPast
            nextAutoPollAt = .distantPast
            consecutiveOfflineCount = 0
            lastNetModeFetchAt = nil
            routerQueue.async { [weak self] in
                self?.client.configure(routerIP: nextIP, user: nextUser, pass: pass)
                self?.client.resetSession()
            }
        }

        syncSpeedTextsAndMenuBar()
        toggleSettings(false)
        showToast("Settings saved", style: .success)

        if routerChanged && isPopoverOpen {
            refreshNow(silent: true, includeNetMode: true, force: true)
        }
        if pingerEnabled {
            setPinger(enabled: true)
        }
    }

    static func extractHostname(from input: String) -> String {
        let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
        if let url = URL(string: trimmed), let host = url.host { return host }
        if let url = URL(string: "https://\(trimmed)"), let host = url.host { return host }
        return trimmed
    }

    private func normalizedURL(from input: String) -> URL? {
        let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("http://") || trimmed.hasPrefix("https://") {
            return URL(string: trimmed)
        }
        return URL(string: "https://\(trimmed)")
    }

    private func getPingSession() -> URLSession {
        if let existing = pingSession { return existing }
        let cfg = URLSessionConfiguration.ephemeral
        cfg.urlCache = nil
        cfg.httpCookieStorage = nil
        cfg.httpShouldSetCookies = false
        cfg.httpMaximumConnectionsPerHost = 1
        cfg.timeoutIntervalForRequest = 3.5
        cfg.timeoutIntervalForResource = 4.0
        cfg.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        let created = URLSession(configuration: cfg)
        pingSession = created
        return created
    }

    private func runSinglePing() {
        guard pingerEnabled, !isPinging else { return }
        let mode = pingMode
        let target = targetHost
        let gen = pingGeneration
        isPinging = true

        if mode == .icmp {
            let host = targetHostnameDisplay
            pingSequence &+= 1
            let seq = pingSequence
            pingQueue.async { [weak self] in
                guard let self = self else { return }
                let ms = NativeICMPPing.ping(host: host, sequence: seq, timeoutSeconds: 2.0)
                DispatchQueue.main.async {
                    guard self.pingGeneration == gen else { return }
                    self.isPinging = false
                    guard self.pingerEnabled else { return }
                    self.latencyMs = ms
                    self.pingStatusText = ms != nil ? "\(ms!)ms" : "Timeout"
                    self.onStateChange?()
                }
            }
        } else {
            guard let url = normalizedURL(from: target) else {
                isPinging = false
                latencyMs = nil
                pingStatusText = "Timeout"
                onStateChange?()
                return
            }
            var req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalAndRemoteCacheData, timeoutInterval: 3.5)
            req.httpMethod = "HEAD"
            let start = ProcessInfo.processInfo.systemUptime
            getPingSession().dataTask(with: req) { [weak self] _, resp, err in
                let ms: Int? = (err == nil && resp != nil)
                    ? Int(((ProcessInfo.processInfo.systemUptime - start) * 1000.0).rounded())
                    : nil
                DispatchQueue.main.async {
                    guard let self = self, self.pingGeneration == gen else { return }
                    self.isPinging = false
                    guard self.pingerEnabled else { return }
                    self.latencyMs = ms
                    self.pingStatusText = ms != nil ? "\(ms!)ms" : "Timeout"
                    self.onStateChange?()
                }
            }.resume()
        }
    }
}

// MARK: - Minimal AppKit UI Components
private final class LayerCardView: NSView {
    init(color: NSColor, radius: CGFloat = 9, borderWidth: CGFloat = 1, borderColor: NSColor = Palette.border) {
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        wantsLayer = true
        layer?.backgroundColor = color.cgColor
        layer?.cornerRadius = radius
        layer?.borderWidth = borderWidth
        layer?.borderColor = borderColor.cgColor
    }

    required init?(coder: NSCoder) { fatalError() }

    func setStyle(color: NSColor, borderColor: NSColor? = nil, borderWidth: CGFloat? = nil) {
        layer?.backgroundColor = color.cgColor
        if let borderColor = borderColor { layer?.borderColor = borderColor.cgColor }
        if let borderWidth = borderWidth { layer?.borderWidth = borderWidth }
    }
}

private class ActionButton: NSButton {
    var onTap: (() -> Void)?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        translatesAutoresizingMaskIntoConstraints = false
        setButtonType(.momentaryChange)
        isBordered = false
        wantsLayer = true
        target = self
        action = #selector(handleTap)
    }

    required init?(coder: NSCoder) { fatalError() }

    override var isHighlighted: Bool {
        didSet { alphaValue = isHighlighted ? 0.72 : (isEnabled ? 1.0 : 0.55) }
    }

    // Subviews clicks swallow නොකර direct button click ලෙස NSMenu tracking ඇතුළේ හරියටම වැඩ කරයි
    override func hitTest(_ point: NSPoint) -> NSView? {
        guard isEnabled, let superview = superview else { return nil }
        let local = convert(point, from: superview)
        return bounds.contains(local) ? self : nil
    }

    @objc private func handleTap() {
        onTap?()
    }
}

private func makeTintedSymbol(_ name: String, pointSize: CGFloat, weight: NSFont.Weight, color: NSColor) -> NSImage? {
    let cfg = NSImage.SymbolConfiguration(pointSize: pointSize, weight: weight)
    guard let sym = NSImage(systemSymbolName: name, accessibilityDescription: nil)?.withSymbolConfiguration(cfg) else {
        return nil
    }
    let size = sym.size
    guard size.width > 0, size.height > 0 else { return nil }
    let rendered = NSImage(size: size, flipped: false) { rect in
        sym.draw(in: rect)
        color.set()
        rect.fill(using: .sourceAtop)
        return true
    }
    // NSMenu vibrancy/template pass එකෙන් color strip නොවෙන්න non-template ලෙස mark කරයි
    rendered.isTemplate = false
    return rendered
}

private final class BandTileButton: ActionButton {
    let option: LTEBandOption

    private let titleLabel = NSTextField(labelWithString: "")
    private let subLabel = NSTextField(labelWithString: "")
    private let checkIcon = NSImageView()
    private let spinner = NSProgressIndicator()

    init(option: LTEBandOption) {
        self.option = option
        super.init(frame: .zero)
        title = ""
        layer?.cornerRadius = 7
        layer?.borderWidth = 1

        titleLabel.stringValue = option.shortName
        titleLabel.font = .systemFont(ofSize: 11, weight: .semibold)
        titleLabel.textColor = Palette.textPrimary
        titleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.translatesAutoresizingMaskIntoConstraints = false

        subLabel.stringValue = option.subtitle
        subLabel.font = .systemFont(ofSize: 9, weight: .medium)
        subLabel.textColor = Palette.textMuted
        subLabel.lineBreakMode = .byTruncatingTail
        subLabel.translatesAutoresizingMaskIntoConstraints = false

        checkIcon.image = makeTintedSymbol("checkmark", pointSize: 9, weight: .bold, color: .white)
        checkIcon.isHidden = true
        checkIcon.translatesAutoresizingMaskIntoConstraints = false

        spinner.style = .spinning
        spinner.controlSize = .mini
        spinner.isDisplayedWhenStopped = false
        spinner.translatesAutoresizingMaskIntoConstraints = false

        addSubview(titleLabel)
        addSubview(subLabel)
        addSubview(checkIcon)
        addSubview(spinner)

        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: 40),
            titleLabel.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8),
            titleLabel.topAnchor.constraint(equalTo: topAnchor, constant: 6),
            titleLabel.trailingAnchor.constraint(lessThanOrEqualTo: checkIcon.leadingAnchor, constant: -2),

            checkIcon.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -7),
            checkIcon.centerYAnchor.constraint(equalTo: titleLabel.centerYAnchor),
            checkIcon.widthAnchor.constraint(equalToConstant: 10),
            checkIcon.heightAnchor.constraint(equalToConstant: 10),

            spinner.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -6),
            spinner.centerYAnchor.constraint(equalTo: titleLabel.centerYAnchor),

            subLabel.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8),
            subLabel.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
            subLabel.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -6)
        ])
    }

    required init?(coder: NSCoder) { fatalError() }

    func render(selected: Bool, switching: Bool, enabled: Bool) {
        isEnabled = enabled
        alphaValue = enabled || switching ? 1.0 : 0.6

        if selected {
            layer?.backgroundColor = Palette.accentBlue.cgColor
            layer?.borderColor = Palette.accentCyan.withAlphaComponent(0.65).cgColor
            subLabel.textColor = NSColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.85)
        } else {
            layer?.backgroundColor = Palette.cardSubtle.cgColor
            layer?.borderColor = Palette.border.cgColor
            subLabel.textColor = Palette.textMuted
        }

        if switching {
            checkIcon.isHidden = true
            spinner.startAnimation(nil)
        } else {
            spinner.stopAnimation(nil)
            checkIcon.isHidden = !selected
        }
    }
}

private func makeAppLabel(_ text: String, size: CGFloat, weight: NSFont.Weight, color: NSColor, mono: Bool = false) -> NSTextField {
    let l = NSTextField(labelWithString: text)
    l.font = mono ? .monospacedDigitSystemFont(ofSize: size, weight: weight) : .systemFont(ofSize: size, weight: weight)
    l.textColor = color
    l.lineBreakMode = .byTruncatingTail
    l.translatesAutoresizingMaskIntoConstraints = false
    return l
}

private func configurePillButton(_ btn: ActionButton, title: String, height: CGFloat = 22, onTap: @escaping () -> Void) {
    btn.title = title
    btn.font = .systemFont(ofSize: 10, weight: .semibold)
    btn.layer?.cornerRadius = 5.5
    btn.onTap = onTap
    btn.heightAnchor.constraint(equalToConstant: height).isActive = true
}

private func stylePillButton(_ btn: ActionButton, active: Bool) {
    btn.layer?.backgroundColor = (active ? Palette.accentBlue : Palette.cardSubtle).cgColor
    let color = active ? NSColor.white : Palette.textSecondary
    btn.attributedTitle = NSAttributedString(
        string: btn.title,
        attributes: [.foregroundColor: color, .font: NSFont.systemFont(ofSize: 10, weight: .semibold)]
    )
}

// MARK: - Minimal Pure AppKit Status Menu Content View
// NSMenuItem.view ලෙස භාවිත කරන නිසා Full Screen / Auto-Hide Menu Bar open එකේ තියෙද්දී උඩ Menu Bar hide වෙන්නේ නෑ
final class StatusMenuContentView: NSView {
    private static let cachedLogo: NSImage? = {
        guard let url = Bundle.main.url(forResource: "AppLogo", withExtension: "png"),
              let src = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        let opts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: 66
        ]
        guard let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary) else { return nil }
        return NSImage(cgImage: cg, size: NSSize(width: 22, height: 22))
    }()

    static let preferredWidth: CGFloat = 288

    private let store: HiPingerStore
    private let onOpenSettings: () -> Void
    private let rootStack = NSStackView()

    // Header
    private let statusDot = NSView()
    private let subtitleLabel = NSTextField(labelWithString: "")

    // Telemetry
    private let downValueLabel = NSTextField(labelWithString: "0 KB/s")
    private let upValueLabel = NSTextField(labelWithString: "0 KB/s")
    private let rsrpValueLabel = NSTextField(labelWithString: "--")
    private let sinrValueLabel = NSTextField(labelWithString: "--")
    private let rsrqValueLabel = NSTextField(labelWithString: "--")

    // Band lock
    private let selectedBandHeaderLabel = NSTextField(labelWithString: "")
    private var bandButtons: [BandTileButton] = []

    // Ping bar
    private let pingBadgeLabel = NSTextField(labelWithString: "Idle")
    private let pingBadgeBg = LayerCardView(color: Palette.cardSubtle, radius: 4, borderWidth: 0)
    private let pingMetaLabel = NSTextField(labelWithString: "")
    private let pingSwitch = NSSwitch()
    private let httpModeBtn = ActionButton()
    private let icmpModeBtn = ActionButton()

    // Floating toast overlay (layout jump නැතුව NSMenu ඇතුළේ පෙන්වයි)
    private let toastCard = LayerCardView(color: Palette.accentBlue, radius: 7, borderWidth: 0)
    private let toastLabel = NSTextField(labelWithString: "")

    init(store: HiPingerStore, onOpenSettings: @escaping () -> Void) {
        self.store = store
        self.onOpenSettings = onOpenSettings
        super.init(frame: NSRect(x: 0, y: 0, width: Self.preferredWidth, height: 10))
        wantsLayer = true
        appearance = NSAppearance(named: .darkAqua)
        translatesAutoresizingMaskIntoConstraints = true
        autoresizingMask = []

        rootStack.orientation = .vertical
        rootStack.spacing = 7
        rootStack.alignment = .leading
        rootStack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(rootStack)

        NSLayoutConstraint.activate([
            rootStack.topAnchor.constraint(equalTo: topAnchor, constant: 6),
            rootStack.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10),
            rootStack.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -10),
            rootStack.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -6)
        ])

        buildHeader()
        buildTelemetryCard()
        buildBandCard()
        buildPingCard()
        buildToastOverlay()
        renderState()
    }

    required init?(coder: NSCoder) { fatalError() }

    func preferredSize() -> NSSize {
        frame.size.width = Self.preferredWidth
        layoutSubtreeIfNeeded()
        let height = ceil(rootStack.fittingSize.height + 12)
        return NSSize(width: Self.preferredWidth, height: max(height, 180))
    }

    private func makeIconButton(_ symbol: String, tooltip: String, tint: NSColor, bgColor: NSColor, borderColor: NSColor, onTap: @escaping () -> Void) -> ActionButton {
        let btn = ActionButton()
        btn.title = ""
        btn.toolTip = tooltip
        btn.onTap = onTap

        let bg = LayerCardView(color: bgColor, radius: 5.5, borderWidth: 0.75, borderColor: borderColor)
        let icon = NSImageView()
        icon.translatesAutoresizingMaskIntoConstraints = false
        icon.image = makeTintedSymbol(symbol, pointSize: 10.5, weight: .semibold, color: tint)
        icon.imageScaling = .scaleProportionallyDown

        btn.addSubview(bg)
        bg.addSubview(icon)

        NSLayoutConstraint.activate([
            btn.widthAnchor.constraint(equalToConstant: 22),
            btn.heightAnchor.constraint(equalToConstant: 22),
            bg.topAnchor.constraint(equalTo: btn.topAnchor),
            bg.bottomAnchor.constraint(equalTo: btn.bottomAnchor),
            bg.leadingAnchor.constraint(equalTo: btn.leadingAnchor),
            bg.trailingAnchor.constraint(equalTo: btn.trailingAnchor),
            icon.centerXAnchor.constraint(equalTo: bg.centerXAnchor),
            icon.centerYAnchor.constraint(equalTo: bg.centerYAnchor)
        ])
        return btn
    }

    private func buildHeader() {
        let row = NSStackView()
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 7
        row.translatesAutoresizingMaskIntoConstraints = false

        let logoView = NSImageView()
        logoView.translatesAutoresizingMaskIntoConstraints = false
        logoView.wantsLayer = true
        logoView.layer?.cornerRadius = 5
        logoView.layer?.masksToBounds = true
        if let logo = Self.cachedLogo {
            logoView.image = logo
            logoView.imageScaling = .scaleProportionallyUpOrDown
        } else {
            logoView.image = NSImage(systemSymbolName: "antenna.radiowaves.left.and.right", accessibilityDescription: nil)
            logoView.contentTintColor = Palette.accentCyan
        }
        NSLayoutConstraint.activate([
            logoView.widthAnchor.constraint(equalToConstant: 22),
            logoView.heightAnchor.constraint(equalToConstant: 22)
        ])

        let titleRow = NSStackView()
        titleRow.orientation = .horizontal
        titleRow.alignment = .centerY
        titleRow.spacing = 5
        let titleLabel = makeAppLabel("Hi Pinger", size: 12.5, weight: .bold, color: Palette.textPrimary)
        statusDot.wantsLayer = true
        statusDot.layer?.cornerRadius = 3
        statusDot.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            statusDot.widthAnchor.constraint(equalToConstant: 6),
            statusDot.heightAnchor.constraint(equalToConstant: 6)
        ])
        titleRow.addArrangedSubview(titleLabel)
        titleRow.addArrangedSubview(statusDot)

        subtitleLabel.font = .systemFont(ofSize: 9.5, weight: .medium)
        subtitleLabel.textColor = Palette.textMuted
        subtitleLabel.lineBreakMode = .byTruncatingTail

        let textCol = NSStackView(views: [titleRow, subtitleLabel])
        textCol.orientation = .vertical
        textCol.alignment = .leading
        textCol.spacing = 0
        textCol.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let neutralBg = NSColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.09)
        let neutralBorder = NSColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.10)
        let neutralTint = NSColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.90)

        let refreshBtn = makeIconButton(
            "arrow.clockwise",
            tooltip: "Refresh",
            tint: neutralTint,
            bgColor: neutralBg,
            borderColor: neutralBorder
        ) { [weak self] in
            self?.store.refreshNow(silent: false, includeNetMode: true, force: true)
        }
        let settingsBtn = makeIconButton(
            "gearshape",
            tooltip: "Settings",
            tint: neutralTint,
            bgColor: neutralBg,
            borderColor: neutralBorder
        ) { [weak self] in
            self?.onOpenSettings()
        }
        let quitBtn = makeIconButton(
            "power",
            tooltip: "Quit",
            tint: Palette.red,
            bgColor: Palette.red.withAlphaComponent(0.16),
            borderColor: Palette.red.withAlphaComponent(0.30)
        ) {
            NSApplication.shared.terminate(nil)
        }

        let actions = NSStackView(views: [refreshBtn, settingsBtn, quitBtn])
        actions.orientation = .horizontal
        actions.spacing = 4
        actions.setContentCompressionResistancePriority(.required, for: .horizontal)

        let spacer = NSView()
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)

        row.addArrangedSubview(logoView)
        row.addArrangedSubview(textCol)
        row.addArrangedSubview(spacer)
        row.addArrangedSubview(actions)

        rootStack.addArrangedSubview(row)
        row.widthAnchor.constraint(equalTo: rootStack.widthAnchor).isActive = true
    }

    private func buildTelemetryCard() {
        let teleCard = LayerCardView(color: Palette.card, radius: 9)
        let teleStack = NSStackView()
        teleStack.orientation = .vertical
        teleStack.spacing = 6
        teleStack.translatesAutoresizingMaskIntoConstraints = false
        teleCard.addSubview(teleStack)
        NSLayoutConstraint.activate([
            teleStack.topAnchor.constraint(equalTo: teleCard.topAnchor, constant: 8),
            teleStack.leadingAnchor.constraint(equalTo: teleCard.leadingAnchor, constant: 10),
            teleStack.trailingAnchor.constraint(equalTo: teleCard.trailingAnchor, constant: -10),
            teleStack.bottomAnchor.constraint(equalTo: teleCard.bottomAnchor, constant: -8)
        ])

        let downArrow = makeAppLabel("↓", size: 11, weight: .bold, color: Palette.green)
        downValueLabel.font = .monospacedDigitSystemFont(ofSize: 12, weight: .semibold)
        downValueLabel.textColor = Palette.textPrimary
        let downGroup = NSStackView(views: [downArrow, downValueLabel])
        downGroup.orientation = .horizontal
        downGroup.spacing = 4

        let upArrow = makeAppLabel("↑", size: 11, weight: .bold, color: Palette.accentBlue)
        upValueLabel.font = .monospacedDigitSystemFont(ofSize: 12, weight: .semibold)
        upValueLabel.textColor = Palette.textPrimary
        let upGroup = NSStackView(views: [upArrow, upValueLabel])
        upGroup.orientation = .horizontal
        upGroup.spacing = 4

        let speedSpacer = NSView()
        speedSpacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let speedRow = NSStackView(views: [downGroup, speedSpacer, upGroup])
        speedRow.orientation = .horizontal
        speedRow.alignment = .centerY

        let div = NSView()
        div.wantsLayer = true
        div.layer?.backgroundColor = Palette.divider.cgColor
        div.translatesAutoresizingMaskIntoConstraints = false
        div.heightAnchor.constraint(equalToConstant: 1).isActive = true

        let sigRow = NSStackView(views: [
            makeSignalColumn(title: "RSRP", valueLabel: rsrpValueLabel),
            makeSignalColumn(title: "SINR", valueLabel: sinrValueLabel),
            makeSignalColumn(title: "RSRQ", valueLabel: rsrqValueLabel)
        ])
        sigRow.orientation = .horizontal
        sigRow.distribution = .fillEqually
        sigRow.spacing = 4

        teleStack.addArrangedSubview(speedRow)
        teleStack.addArrangedSubview(div)
        teleStack.addArrangedSubview(sigRow)
        NSLayoutConstraint.activate([
            speedRow.widthAnchor.constraint(equalTo: teleStack.widthAnchor),
            div.widthAnchor.constraint(equalTo: teleStack.widthAnchor),
            sigRow.widthAnchor.constraint(equalTo: teleStack.widthAnchor)
        ])

        rootStack.addArrangedSubview(teleCard)
        teleCard.widthAnchor.constraint(equalTo: rootStack.widthAnchor).isActive = true
    }

    private func makeSignalColumn(title: String, valueLabel: NSTextField) -> NSView {
        let titleLbl = makeAppLabel(title, size: 8.5, weight: .semibold, color: Palette.textMuted)
        titleLbl.alignment = .center
        valueLabel.font = .monospacedDigitSystemFont(ofSize: 11.5, weight: .semibold)
        valueLabel.textColor = Palette.textPrimary
        valueLabel.alignment = .center
        valueLabel.translatesAutoresizingMaskIntoConstraints = false

        let col = NSStackView(views: [titleLbl, valueLabel])
        col.orientation = .vertical
        col.alignment = .centerX
        col.spacing = 1
        return col
    }

    private func buildBandCard() {
        let bandCard = LayerCardView(color: Palette.card, radius: 9)
        let bandOuter = NSStackView()
        bandOuter.orientation = .vertical
        bandOuter.spacing = 6
        bandOuter.translatesAutoresizingMaskIntoConstraints = false
        bandCard.addSubview(bandOuter)
        NSLayoutConstraint.activate([
            bandOuter.topAnchor.constraint(equalTo: bandCard.topAnchor, constant: 8),
            bandOuter.leadingAnchor.constraint(equalTo: bandCard.leadingAnchor, constant: 8),
            bandOuter.trailingAnchor.constraint(equalTo: bandCard.trailingAnchor, constant: -8),
            bandOuter.bottomAnchor.constraint(equalTo: bandCard.bottomAnchor, constant: -8)
        ])

        let bandHeaderTitle = makeAppLabel("BAND LOCK", size: 9, weight: .bold, color: Palette.textMuted)
        selectedBandHeaderLabel.font = .systemFont(ofSize: 9.5, weight: .semibold)
        selectedBandHeaderLabel.textColor = Palette.accentCyan
        let bandSpacer = NSView()
        bandSpacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let bandHeaderRow = NSStackView(views: [bandHeaderTitle, bandSpacer, selectedBandHeaderLabel])
        bandHeaderRow.orientation = .horizontal
        bandOuter.addArrangedSubview(bandHeaderRow)
        bandHeaderRow.widthAnchor.constraint(equalTo: bandOuter.widthAnchor).isActive = true

        bandButtons.removeAll()
        let options = LTEBandOption.all
        for rowIdx in stride(from: 0, to: options.count, by: 3) {
            let rowStack = NSStackView()
            rowStack.orientation = .horizontal
            rowStack.distribution = .fillEqually
            rowStack.spacing = 5
            for opt in options[rowIdx..<min(rowIdx + 3, options.count)] {
                let tile = BandTileButton(option: opt)
                tile.onTap = { [weak self] in
                    self?.store.selectBand(opt)
                }
                bandButtons.append(tile)
                rowStack.addArrangedSubview(tile)
            }
            bandOuter.addArrangedSubview(rowStack)
            rowStack.widthAnchor.constraint(equalTo: bandOuter.widthAnchor).isActive = true
        }

        rootStack.addArrangedSubview(bandCard)
        bandCard.widthAnchor.constraint(equalTo: rootStack.widthAnchor).isActive = true
    }

    private func buildPingCard() {
        let pingCard = LayerCardView(color: Palette.card, radius: 9)
        let pingStack = NSStackView()
        pingStack.orientation = .vertical
        pingStack.spacing = 6
        pingStack.translatesAutoresizingMaskIntoConstraints = false
        pingCard.addSubview(pingStack)
        NSLayoutConstraint.activate([
            pingStack.topAnchor.constraint(equalTo: pingCard.topAnchor, constant: 8),
            pingStack.leadingAnchor.constraint(equalTo: pingCard.leadingAnchor, constant: 10),
            pingStack.trailingAnchor.constraint(equalTo: pingCard.trailingAnchor, constant: -10),
            pingStack.bottomAnchor.constraint(equalTo: pingCard.bottomAnchor, constant: -8)
        ])

        let pingLabel = makeAppLabel("PING", size: 9, weight: .bold, color: Palette.textMuted)
        pingBadgeLabel.font = .monospacedDigitSystemFont(ofSize: 9.5, weight: .semibold)
        pingBadgeLabel.textColor = Palette.textMuted
        pingBadgeLabel.translatesAutoresizingMaskIntoConstraints = false
        pingBadgeBg.addSubview(pingBadgeLabel)
        NSLayoutConstraint.activate([
            pingBadgeLabel.topAnchor.constraint(equalTo: pingBadgeBg.topAnchor, constant: 1.5),
            pingBadgeLabel.bottomAnchor.constraint(equalTo: pingBadgeBg.bottomAnchor, constant: -1.5),
            pingBadgeLabel.leadingAnchor.constraint(equalTo: pingBadgeBg.leadingAnchor, constant: 5),
            pingBadgeLabel.trailingAnchor.constraint(equalTo: pingBadgeBg.trailingAnchor, constant: -5)
        ])

        let pingTitleRow = NSStackView(views: [pingLabel, pingBadgeBg])
        pingTitleRow.orientation = .horizontal
        pingTitleRow.alignment = .centerY
        pingTitleRow.spacing = 5

        pingMetaLabel.font = .systemFont(ofSize: 10, weight: .medium)
        pingMetaLabel.textColor = Palette.textSecondary
        pingMetaLabel.lineBreakMode = .byTruncatingTail

        let pingLeft = NSStackView(views: [pingTitleRow, pingMetaLabel])
        pingLeft.orientation = .vertical
        pingLeft.alignment = .leading
        pingLeft.spacing = 1
        pingLeft.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        pingSwitch.controlSize = .mini
        pingSwitch.target = self
        pingSwitch.action = #selector(togglePingSwitch)
        pingSwitch.translatesAutoresizingMaskIntoConstraints = false

        let pSpacer = NSView()
        pSpacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let pTop = NSStackView(views: [pingLeft, pSpacer, pingSwitch])
        pTop.orientation = .horizontal
        pTop.alignment = .centerY

        configurePillButton(httpModeBtn, title: "HTTP") { [weak self] in
            self?.store.updatePingMode(.http)
        }
        configurePillButton(icmpModeBtn, title: "ICMP") { [weak self] in
            self?.store.updatePingMode(.icmp)
        }
        let modeRow = NSStackView(views: [httpModeBtn, icmpModeBtn])
        modeRow.orientation = .horizontal
        modeRow.distribution = .fillEqually
        modeRow.spacing = 5

        pingStack.addArrangedSubview(pTop)
        pingStack.addArrangedSubview(modeRow)
        NSLayoutConstraint.activate([
            pTop.widthAnchor.constraint(equalTo: pingStack.widthAnchor),
            modeRow.widthAnchor.constraint(equalTo: pingStack.widthAnchor)
        ])

        rootStack.addArrangedSubview(pingCard)
        pingCard.widthAnchor.constraint(equalTo: rootStack.widthAnchor).isActive = true
    }

    private func buildToastOverlay() {
        toastLabel.font = .systemFont(ofSize: 10.5, weight: .medium)
        toastLabel.textColor = .white
        toastLabel.lineBreakMode = .byWordWrapping
        toastLabel.maximumNumberOfLines = 2
        toastLabel.alignment = .center
        toastLabel.translatesAutoresizingMaskIntoConstraints = false
        toastCard.addSubview(toastLabel)
        toastCard.isHidden = true
        addSubview(toastCard)

        NSLayoutConstraint.activate([
            toastCard.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12),
            toastCard.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12),
            toastCard.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -10),
            toastLabel.topAnchor.constraint(equalTo: toastCard.topAnchor, constant: 6),
            toastLabel.bottomAnchor.constraint(equalTo: toastCard.bottomAnchor, constant: -6),
            toastLabel.leadingAnchor.constraint(equalTo: toastCard.leadingAnchor, constant: 10),
            toastLabel.trailingAnchor.constraint(equalTo: toastCard.trailingAnchor, constant: -10)
        ])
    }

    @objc private func togglePingSwitch() {
        store.setPinger(enabled: pingSwitch.state == .on)
    }

    func renderState() {
        statusDot.layer?.backgroundColor = (store.isOnline ? Palette.green : Palette.red).cgColor
        subtitleLabel.stringValue = store.isOnline ? "B315s-22 · \(store.activeBandSummary)" : "Offline (\(store.routerIP))"

        downValueLabel.stringValue = store.downSpeedText
        upValueLabel.stringValue = store.upSpeedText

        rsrpValueLabel.stringValue = store.rsrp
        rsrpValueLabel.textColor = store.signalColor
        sinrValueLabel.stringValue = store.sinr
        rsrqValueLabel.stringValue = store.rsrq

        if let selId = store.selectedBandId, let opt = LTEBandOption.all.first(where: { $0.id == selId }) {
            selectedBandHeaderLabel.stringValue = opt.shortName
        } else {
            selectedBandHeaderLabel.stringValue = ""
        }

        let isBusySwitching = (store.switchingBandId != nil)
        for btn in bandButtons {
            btn.render(
                selected: store.selectedBandId == btn.option.id,
                switching: store.switchingBandId == btn.option.id,
                enabled: !isBusySwitching
            )
        }

        pingBadgeLabel.stringValue = store.pingStatusText
        pingBadgeLabel.textColor = store.latencyColor
        pingBadgeBg.setStyle(color: store.latencyColor.withAlphaComponent(0.14))
        pingMetaLabel.stringValue = "\(store.targetHostnameDisplay) · \(Int(store.pingInterval))s"
        pingSwitch.state = store.pingerEnabled ? .on : .off
        stylePillButton(httpModeBtn, active: store.pingMode == .http)
        stylePillButton(icmpModeBtn, active: store.pingMode == .icmp)

        if let toast = store.snackbar {
            toastLabel.stringValue = toast.text
            toastCard.setStyle(color: toast.style.color)
            toastCard.isHidden = false
        } else {
            toastCard.isHidden = true
        }
    }
}

// MARK: - Minimal Dark Settings Window (Full native keyboard/password focus outside NSMenu)
final class SettingsWindowController: NSWindowController, NSWindowDelegate {
    private let store: HiPingerStore
    private let onClose: () -> Void

    private let ipField = NSTextField()
    private let userField = NSTextField()
    private let passField = NSSecureTextField()
    private let hostField = NSTextField()
    private let intervalField = NSTextField()
    private var unitButtons: [(SpeedUnit, ActionButton)] = []
    private var displayButtons: [(MenuBarSpeedDisplay, ActionButton)] = []
    private var draftUnit: SpeedUnit
    private var draftDisplay: MenuBarSpeedDisplay

    init(store: HiPingerStore, onClose: @escaping () -> Void) {
        self.store = store
        self.onClose = onClose
        self.draftUnit = store.speedUnit
        self.draftDisplay = store.menuBarSpeedDisplay

        let win = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 296, height: 320),
            styleMask: [.titled, .closable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        win.title = "Hi Pinger Settings"
        win.titleVisibility = .hidden
        win.titlebarAppearsTransparent = true
        win.isMovableByWindowBackground = true
        win.appearance = NSAppearance(named: .darkAqua)
        win.backgroundColor = Palette.bgCanvas
        win.level = .floating
        win.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        win.isReleasedWhenClosed = false

        super.init(window: win)
        win.delegate = self
        buildUI(in: win)
        loadDraft()
        win.center()
    }

    required init?(coder: NSCoder) { fatalError() }

    private func buildUI(in win: NSWindow) {
        let root = NSView(frame: NSRect(x: 0, y: 0, width: 296, height: 10))
        root.wantsLayer = true
        root.layer?.backgroundColor = Palette.bgCanvas.cgColor
        win.contentView = root

        let stack = NSStackView()
        stack.orientation = .vertical
        stack.spacing = 8
        stack.alignment = .leading
        stack.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(stack)

        NSLayoutConstraint.activate([
            root.widthAnchor.constraint(equalToConstant: 296),
            stack.topAnchor.constraint(equalTo: root.topAnchor, constant: 32),
            stack.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 14),
            stack.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -14),
            stack.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -14)
        ])

        stack.addArrangedSubview(makeAppLabel("SETTINGS", size: 9.5, weight: .bold, color: Palette.textMuted))

        let row1 = NSStackView(views: [
            makeInputGroup(title: "Router IP", field: ipField, placeholder: "192.168.8.1"),
            makeInputGroup(title: "Username", field: userField, placeholder: "admin")
        ])
        row1.orientation = .horizontal
        row1.distribution = .fillEqually
        row1.spacing = 6
        stack.addArrangedSubview(row1)
        row1.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true

        let passGroup = makeInputGroup(title: "Admin Password", field: passField, placeholder: "admin")
        stack.addArrangedSubview(passGroup)
        passGroup.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true

        let intervalGroup = makeInputGroup(title: "Interval (s)", field: intervalField, placeholder: "3")
        intervalGroup.widthAnchor.constraint(equalToConstant: 66).isActive = true
        let row2 = NSStackView(views: [
            makeInputGroup(title: "Ping Host", field: hostField, placeholder: "https://fast.com"),
            intervalGroup
        ])
        row2.orientation = .horizontal
        row2.spacing = 6
        stack.addArrangedSubview(row2)
        row2.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true

        stack.addArrangedSubview(makeAppLabel("Speed Unit", size: 9.5, weight: .medium, color: Palette.textSecondary))
        let unitRow = NSStackView()
        unitRow.orientation = .horizontal
        unitRow.distribution = .fillEqually
        unitRow.spacing = 5
        for unit in SpeedUnit.allCases {
            let btn = ActionButton()
            configurePillButton(btn, title: unit.rawValue, height: 24) { [weak self] in
                self?.draftUnit = unit
                self?.updatePillStyles()
            }
            unitButtons.append((unit, btn))
            unitRow.addArrangedSubview(btn)
        }
        stack.addArrangedSubview(unitRow)
        unitRow.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true

        stack.addArrangedSubview(makeAppLabel("Menu Bar", size: 9.5, weight: .medium, color: Palette.textSecondary))
        let dispRow = NSStackView()
        dispRow.orientation = .horizontal
        dispRow.distribution = .fillEqually
        dispRow.spacing = 5
        for mode in MenuBarSpeedDisplay.allCases {
            let btn = ActionButton()
            configurePillButton(btn, title: mode.rawValue, height: 24) { [weak self] in
                self?.draftDisplay = mode
                self?.updatePillStyles()
            }
            displayButtons.append((mode, btn))
            dispRow.addArrangedSubview(btn)
        }
        stack.addArrangedSubview(dispRow)
        dispRow.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true

        let cancelBtn = ActionButton()
        cancelBtn.keyEquivalent = "\u{1b}"
        configurePillButton(cancelBtn, title: "Cancel", height: 26) { [weak self] in
            self?.close()
        }
        stylePillButton(cancelBtn, active: false)

        let saveBtn = ActionButton()
        saveBtn.keyEquivalent = "\r"
        configurePillButton(saveBtn, title: "Save", height: 26) { [weak self] in
            guard let self = self else { return }
            self.store.saveSettings(
                ip: self.ipField.stringValue,
                user: self.userField.stringValue,
                pass: self.passField.stringValue,
                host: self.hostField.stringValue,
                intervalText: self.intervalField.stringValue,
                unit: self.draftUnit,
                displayMode: self.draftDisplay
            )
            self.close()
        }
        stylePillButton(saveBtn, active: true)

        let btnRow = NSStackView(views: [cancelBtn, saveBtn])
        btnRow.orientation = .horizontal
        btnRow.distribution = .fillEqually
        btnRow.spacing = 6
        stack.addArrangedSubview(btnRow)
        btnRow.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true

        root.layoutSubtreeIfNeeded()
        win.setContentSize(NSSize(width: 296, height: ceil(root.fittingSize.height)))
    }

    private func makeInputGroup(title: String, field: NSTextField, placeholder: String) -> NSView {
        let label = makeAppLabel(title, size: 9.5, weight: .medium, color: Palette.textSecondary)
        let box = LayerCardView(color: Palette.inputBg, radius: 6, borderWidth: 1, borderColor: Palette.border)
        field.isBordered = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.font = .systemFont(ofSize: 11.5)
        field.textColor = Palette.textPrimary
        field.placeholderString = placeholder
        field.translatesAutoresizingMaskIntoConstraints = false
        box.addSubview(field)
        NSLayoutConstraint.activate([
            box.heightAnchor.constraint(equalToConstant: 26),
            field.leadingAnchor.constraint(equalTo: box.leadingAnchor, constant: 7),
            field.trailingAnchor.constraint(equalTo: box.trailingAnchor, constant: -7),
            field.centerYAnchor.constraint(equalTo: box.centerYAnchor)
        ])

        let col = NSStackView(views: [label, box])
        col.orientation = .vertical
        col.alignment = .leading
        col.spacing = 3
        col.translatesAutoresizingMaskIntoConstraints = false
        box.widthAnchor.constraint(equalTo: col.widthAnchor).isActive = true
        return col
    }

    private func loadDraft() {
        ipField.stringValue = store.routerIP
        userField.stringValue = store.routerUser
        passField.stringValue = store.routerPass
        hostField.stringValue = store.targetHost
        intervalField.stringValue = String(Int(store.pingInterval))
        draftUnit = store.speedUnit
        draftDisplay = store.menuBarSpeedDisplay
        updatePillStyles()
    }

    private func updatePillStyles() {
        for (unit, btn) in unitButtons { stylePillButton(btn, active: unit == draftUnit) }
        for (mode, btn) in displayButtons { stylePillButton(btn, active: mode == draftDisplay) }
    }

    func windowWillClose(_ notification: Notification) {
        onClose()
    }
}

// MARK: - AppDelegate (Native NSMenu keeps auto-hidden Menu Bar visible while open)
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private var statusItem: NSStatusItem!
    private var statusMenu: NSMenu!
    private var menuItem: NSMenuItem!
    private var store: HiPingerStore!
    private var settingsWindowController: SettingsWindowController?

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)

        store = HiPingerStore()
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)

        if let btn = statusItem.button {
            btn.font = NSFont.monospacedDigitSystemFont(ofSize: 11.5, weight: .medium)
        }

        store.onMenuBarUpdate = { [weak self] text in
            self?.statusItem.button?.title = text
        }
        store.syncSpeedTextsAndMenuBar()

        statusMenu = NSMenu()
        statusMenu.autoenablesItems = false
        statusMenu.minimumWidth = StatusMenuContentView.preferredWidth
        statusMenu.appearance = NSAppearance(named: .darkAqua)
        statusMenu.delegate = self

        menuItem = NSMenuItem()
        menuItem.isEnabled = true
        statusMenu.addItem(menuItem)
        statusItem.menu = statusMenu
    }

    func menuWillOpen(_ menu: NSMenu) {
        let contentView = StatusMenuContentView(store: store) { [weak self] in
            self?.statusMenu.cancelTracking()
            DispatchQueue.main.async {
                self?.openSettingsWindow()
            }
        }
        contentView.frame = NSRect(origin: .zero, size: contentView.preferredSize())
        menuItem.view = contentView

        store.onStateChange = { [weak contentView] in
            contentView?.renderState()
        }
        store.setPopoverVisible(true)
    }

    func menuDidClose(_ menu: NSMenu) {
        store.onStateChange = nil
        store.setPopoverVisible(false)
        menuItem.view = nil
    }

    private func openSettingsWindow() {
        if let existing = settingsWindowController {
            NSApp.activate(ignoringOtherApps: true)
            existing.window?.makeKeyAndOrderFront(nil)
            return
        }
        store.toggleSettings(true)
        let wc = SettingsWindowController(store: store) { [weak self] in
            self?.store.toggleSettings(false)
            self?.settingsWindowController = nil
        }
        settingsWindowController = wc
        NSApp.activate(ignoringOtherApps: true)
        wc.showWindow(nil)
        wc.window?.makeKeyAndOrderFront(nil)
    }
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.run()
