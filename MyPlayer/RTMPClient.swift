import Foundation

/// 极简 RTMP 拉流客户端（只做播放，不做推流）。
///
/// 为什么自己写：iPlayer 的播放栈是「ffmpeg 拉流 → VT 解码 → ASBDL 按到达上屏」，
/// 我们这边拿不到可用的 ffmpeg 头/结构体，所以把最前面那层（RTMP + FLV）
/// 用纯 Swift 实现，后面两层用系统 API。协议本身是公开规范：
///   握手 C0/C1/C2 + S0/S1/S2 → connect → createStream → play
///   → 收 chunk（type 0/1/2/3）拼成 message
///   → 是 AMF0 命令就解析，是 FLV 音视频数据就交给上层
final class RTMPClient {

    enum Event {
        case connected
        case status(String)              // onStatus 里的 code/description
        case metadata([String: Any])     // onMetaData
        case audio(bytes: Data, timestamp: UInt32)
        case video(bytes: Data, timestamp: UInt32)
        case failed(String)
        case closed
    }

    var onEvent: ((Event) -> Void)?

    private let url: URL
    private var input: InputStream?
    private var output: OutputStream?
    private let queue = DispatchQueue(label: "rtmp.io")

    // 分块解析状态
    private var buffer = Data()
    private var chunkSize = 128

    private var streamId: UInt32 = 0
    private var transactionId: Double = 0
    private var connecting = false
    private var playing = false
    private var stopped = false

    struct PartialMessage {
        var typeId: UInt8
        var timestamp: UInt32
        var length: Int
        var data: Data
    }

    init(url: URL) {
        self.url = url
    }

    // MARK: 生命周期

    func start() {
        guard let host = url.host else {
            report(.failed("地址没有 host"))
            return
        }
        let port = UInt32(url.port ?? 1935)
        var readStream: Unmanaged<CFReadStream>?
        var writeStream: Unmanaged<CFWriteStream>?
        CFStreamCreatePairWithSocketToHost(nil, host as CFString, port, &readStream, &writeStream)
        guard let r = readStream?.takeRetainedValue(), let w = writeStream?.takeRetainedValue() else {
            report(.failed("无法建立 TCP 连接"))
            return
        }
        let i = r as InputStream
        let o = w as OutputStream
        i.open()
        o.open()
        input = i
        output = o

        queue.async { [weak self] in
            guard let self = self else { return }
            // CFStream 的 open() 是异步的：必须等状态变成 .open 才能读写，
            // 否则刚打开就写入的 C0/C1 会被丢掉，服务端直接断开。
            let deadline = Date().addingTimeInterval(8)
            while Date() < deadline && !self.stopped {
                if o.streamStatus == .open && i.streamStatus == .open { break }
                if o.streamStatus == .error || i.streamStatus == .error {
                    let err = o.streamError ?? i.streamError
                    self.report(.failed("连接失败：\(err?.localizedDescription ?? "未知错误")"))
                    return
                }
                if o.streamStatus == .closed || i.streamStatus == .closed {
                    self.report(.failed("连接被关闭"))
                    return
                }
                Thread.sleep(forTimeInterval: 0.02)
            }
            if o.streamStatus != .open || i.streamStatus != .open {
                let err = o.streamError ?? i.streamError
                self.report(.failed("连接超时：\(err?.localizedDescription ?? "8 秒内未就绪")"))
                return
            }
            AppLog.shared.log("RTMP 连接已就绪（流状态 open）")
            self.handshakeLoop()
        }
    }

    deinit {
        stopped = true
        input?.close()
        output?.close()
        input = nil
        output = nil
    }

    func stop() {
        stopped = true
        input?.close()
        output?.close()
        input = nil
        output = nil
        report(.closed)
    }

    // MARK: 读写

    private func write(_ data: Data, timeout: TimeInterval = 5) {
        guard let out = output else { return }
        let deadline = Date().addingTimeInterval(timeout)
        data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            var sent = 0
            while sent < data.count && !stopped && Date() < deadline {
                if out.hasSpaceAvailable {
                    let n = out.write(base.advanced(by: sent).assumingMemoryBound(to: UInt8.self),
                                      maxLength: data.count - sent)
                    if n > 0 { sent += n; continue }
                    if n < 0 {
                        let err = out.streamError
                        AppLog.shared.log("写入失败：\(err?.localizedDescription ?? "未知")")
                        return
                    }
                }
                Thread.sleep(forTimeInterval: 0.005)
            }
            if sent < data.count {
                AppLog.shared.log("写入未完成 \(sent)/\(data.count) 字节")
            }
        }
    }

    /// 读满 n 字节；超时返回 nil
    private func readExactly(_ n: Int, timeout: TimeInterval = 15) -> Data? {
        guard let inp = input else { return nil }
        var out = Data()
        var waited: TimeInterval = 0
        while out.count < n && !stopped {
            if inp.hasBytesAvailable {
                var chunk = [UInt8](repeating: 0, count: n - out.count)
                let got = chunk.withUnsafeMutableBufferPointer { buf -> Int in
                    guard let base = buf.baseAddress else { return -1 }
                    return inp.read(base, maxLength: buf.count)
                }
                if got <= 0 {
                    let err = inp.streamError
                    AppLog.shared.log("读返回 \(got)，状态=\(inp.streamStatus.rawValue) 错误=\(err?.localizedDescription ?? "无")")
                    return nil
                }
                out.append(contentsOf: chunk[0..<got])
                waited = 0
            } else {
                Thread.sleep(forTimeInterval: 0.01)
                waited += 0.01
                if waited > timeout {
                AppLog.shared.log("读取超时：\(Int(timeout)) 秒内没有数据")
                return nil
            }
            }
        }
        return out.count == n ? out : nil
    }

    private func readSome(max: Int, timeout: TimeInterval = 15) -> Data? {
        guard let inp = input else { return nil }
        var totalRead = 0
        var waited: TimeInterval = 0
        while !stopped {
            if inp.streamStatus == .error {
                let err = inp.streamError
                AppLog.shared.log("读取出错：\(err?.localizedDescription ?? "未知")")
                report(.failed("读取失败：\(err?.localizedDescription ?? "连接错误")"))
                return nil
            }
            if inp.hasBytesAvailable {
                var chunk = [UInt8](repeating: 0, count: max)
                let got = chunk.withUnsafeMutableBufferPointer { buf -> Int in
                    guard let base = buf.baseAddress else { return -1 }
                    return inp.read(base, maxLength: buf.count)
                }
                if got <= 0 {
                    let err = inp.streamError
                    AppLog.shared.log("读返回 \(got)，状态=\(inp.streamStatus.rawValue)，错误=\(err?.localizedDescription ?? "无")")
                    return nil
                }
                return Data(chunk[0..<got])
            }
            Thread.sleep(forTimeInterval: 0.005)
            waited += 0.005
            if waited > timeout { return nil }
        }
        return nil
    }

    // MARK: 握手

    private func handshakeLoop() {
        // C0: 版本 3；C1: 时间 + 零 + 随机 1528
        var c1 = Data([0x03])
        c1.append(contentsOf: [0, 0, 0, 0])
        c1.append(contentsOf: [0, 0, 0, 0])
        c1.append(randomBytes(1528))
        write(c1)

        AppLog.shared.log("已发送 C0/C1（1537 字节），等待 S0/S1")
        // S0 (1) + S1 (1536)
        guard let s0 = readExactly(1), let s1 = readExactly(1536) else {
            let err = input?.streamError
            report(.failed("握手失败：未收到 S0/S1（\(err?.localizedDescription ?? "无错误信息")）"))
            return
        }
        AppLog.shared.log("已收到 S0/S1，回送 C2")
        if s0[0] != 0x03 {
            report(.failed("服务端 RTMP 版本不是 3"))
            return
        }
        // C2 = S1 原样回显
        write(s1)
        // S2 必须吃掉，否则会被当成 chunk 数据解析，导致错位
        guard readExactly(1536) != nil else {
            report(.failed("握手失败：未收到 S2"))
            return
        }

        // 有些服务端在握手后立刻发 Set Chunk Size，交给读循环处理
        report(.connected)
        sendConnect()
        readLoop()
    }

    private func randomBytes(_ n: Int) -> Data {
        var d = Data(count: n)
        d.withUnsafeMutableBytes { raw in
            if let base = raw.baseAddress {
                arc4random_buf(base, n)
            }
        }
        return d
    }

    // MARK: AMF0 命令

    private func sendConnect() {
        let comps = url.pathComponents.filter { $0 != "/" }
        var app = comps.first ?? ""
        if appIncludesQuery, let q = url.query, !q.isEmpty { app += "?" + q }
        let hostPart = (url.host ?? "") + (url.port.map { ":\($0)" } ?? "")
        let tcUrl = "\(url.scheme ?? "rtmp")://\(hostPart)/\(app)"
        var body = Data()
        body.append(AMF0.string("connect"))
        body.append(AMF0.number(1))
        body.append(AMF0.object([
            "app": app,
            "type": "nonprivate",
            "flashVer": "FMLE/3.0 (compatible; FMSc/1.0)",
            "tcUrl": tcUrl
        ]))
        let head = body.prefix(32).map { String(format: "%02x", $0) }.joined(separator: " ")
        AppLog.shared.log("发送 connect：app=\(app) 长度=\(body.count) 头=\(head)")
        send(type: 0x14, streamId: 0, payload: body)
        transactionId = 1
        connecting = true
    }

    private func sendCreateStream() {
        var body = Data()
        body.append(AMF0.string("createStream"))
        body.append(AMF0.number(2))
        body.append(AMF0.null())
        send(type: 0x14, streamId: 0, payload: body)
    }

    /// 用户控制消息 Event 3：设置播放缓冲（很多 CDN 等这个才推流）
    private func sendSetBufferLength(_ ms: UInt32) {
        var d = Data()
        let ev = UInt16(3).bigEndian                 // Event 3 = SetBufferLength
        d.append(UInt8((ev >> 8) & 0xFF))
        d.append(UInt8(ev & 0xFF))
        let sid = streamId.bigEndian
        d.append(UInt8((sid >> 24) & 0xFF))
        d.append(UInt8((sid >> 16) & 0xFF))
        d.append(UInt8((sid >> 8) & 0xFF))
        d.append(UInt8(sid & 0xFF))
        let len = ms.bigEndian
        d.append(UInt8((len >> 24) & 0xFF))
        d.append(UInt8((len >> 16) & 0xFF))
        d.append(UInt8((len >> 8) & 0xFF))
        d.append(UInt8(len & 0xFF))
        sendRaw(type: 0x04, streamId: 0, payload: d)
        AppLog.shared.log("已发送 SetBufferLength \(ms)ms streamId=\(streamId)")
    }

    private func sendPlay() {
        var body = Data()
        body.append(AMF0.string("play"))
        body.append(AMF0.number(3))
        body.append(AMF0.null())
        var streamName = url.lastPathComponent
        if let q = url.query, !q.isEmpty { streamName += "?" + q }
        body.append(AMF0.string(streamName))
        body.append(AMF0.number(-2))   // 从头播（-2 = 只播新数据；-1 = 从头）
        AppLog.shared.log("发送 play：name=\(streamName) streamId=\(streamId)")
        send(type: 0x14, streamId: streamId, payload: body)
        playing = true
        sendSetBufferLength(1000)
    }

    // MARK: 发送 chunk

    /// 发送裸消息体（Acknowledgement / Window Ack Size 用）
    private func sendRaw(type: UInt8, streamId: UInt32, payload: Data) {
        let csid: UInt8 = 2
        var header = Data([csid])
        header.append(contentsOf: [0, 0, 0])
        let n = UInt32(payload.count)
        header.append(UInt8((n >> 16) & 0xFF))
        header.append(UInt8((n >> 8) & 0xFF))
        header.append(UInt8(n & 0xFF))
        header.append(type)
        var sid = streamId.littleEndian
        withUnsafeBytes(of: &sid) { header.append(contentsOf: $0) }
        var out = header
        var off = 0
        var first = true
        while off < payload.count {
            if !first { out.append(0xC0 | csid) }
            let k = min(sendChunkSize, payload.count - off)
            out.append(payload.subdata(in: off..<(off + k)))
            off += k
            first = false
        }
        write(out)
    }

    private func send(type: UInt8, streamId: UInt32, payload: Data) {
        let csid: UInt8 = (type == 0x14) ? 3 : 4
        var header = Data()
        header.append(csid)                                   // 基本头 fmt=0
        let ts = Data([0, 0, 0])                              // 时间戳 0
        header.append(ts)
        // RTMP fmt=0 头的消息长度是 3 字节（大端），不是 4 字节
        let n = UInt32(payload.count)
        header.append(UInt8((n >> 16) & 0xFF))
        header.append(UInt8((n >> 8) & 0xFF))
        header.append(UInt8(n & 0xFF))
        header.append(type)
        var sid = streamId.littleEndian
        withUnsafeBytes(of: &sid) { header.append(contentsOf: $0) }

        var out = header
        var offset = 0
        var first = true
        while offset < payload.count {
            if !first {
                // 后续 chunk 用 fmt=3，只有基本头
                var cont = Data()
                cont.append(0xC0 | csid)
                out.append(cont)
            }
            let n = min(sendChunkSize, payload.count - offset)
            out.append(payload.subdata(in: offset..<(offset + n)))
            offset += n
            first = false
        }
        write(out)
    }

    // MARK: 读取与解析

    private func readLoop() {
        while !stopped {
            guard let chunk = readSome(max: 64 * 1024) else {
                if !stopped { report(.closed) }
                return
            }
            buffer.append(chunk)
            ackBytes += chunk.count
            bytesReadTotal += chunk.count
            if ackBytes >= ackWindow {
                ackBytes = 0
                var d = Data()
                var v = UInt32(bytesReadTotal & 0x7FFFFFFF).bigEndian
                withUnsafeBytes(of: &v) { d.append(contentsOf: $0) }
                sendRaw(type: 0x03, streamId: 0, payload: d)
            }
            parseBuffer()
        }
    }

    private var bytesReadTotal = 0
    private var videoMsgCount = 0
    private var audioMsgCount = 0
    private var cursor = 0        // 已消费到的位置，避免每次从头部搬数据

    private func available() -> Int { buffer.count - cursor }

    private func parseBuffer() {
        var progressed = true
        while progressed {
            progressed = false
            guard available() >= 2 else { return }

            let b0 = buffer[buffer.startIndex + cursor]
            let fmt = Int(b0 >> 6)
            var csid = Int(b0 & 0x3F)
            var pos = 1

            if csid == 0 {
                guard available() >= 2 else { return }
                csid = 64 + Int(buffer[buffer.startIndex + cursor + 1])
                pos = 2
            } else if csid == 1 {
                guard available() >= 3 else { return }
                csid = 64 + Int(buffer[buffer.startIndex + cursor + 1])
                    + Int(buffer[buffer.startIndex + cursor + 2]) * 256
                pos = 3
            }

            func byte(_ i: Int) -> UInt8 {
                buffer[buffer.startIndex + cursor + i]
            }
            func b24(_ i: Int) -> UInt32 {
                (UInt32(byte(i)) << 16) | (UInt32(byte(i + 1)) << 8) | UInt32(byte(i + 2))
            }
            func b32(_ i: Int) -> UInt32 {
                (UInt32(byte(i)) << 24) | (UInt32(byte(i + 1)) << 16)
                    | (UInt32(byte(i + 2)) << 8) | UInt32(byte(i + 3))
            }
            func l32(_ i: Int) -> UInt32 {
                UInt32(byte(i)) | (UInt32(byte(i + 1)) << 8)
                    | (UInt32(byte(i + 2)) << 16) | (UInt32(byte(i + 3)) << 24)
            }

            var timestamp: UInt32 = 0
            var msgLen = 0
            var typeId: UInt8 = 0
            var msgStreamId: UInt32 = 0
            var headerLen = 0
            let key = UInt32(csid)

            switch fmt {
            case 0:
                guard available() >= pos + 11 else { return }
                timestamp = b24(pos)
                msgLen = Int(b24(pos + 3))
                typeId = byte(pos + 6)
                msgStreamId = l32(pos + 7)
                headerLen = pos + 11
                prevExtended[key] = (timestamp == 0xFFFFFF)
                if timestamp == 0xFFFFFF {
                    guard available() >= pos + 15 else { return }
                    timestamp = b32(pos + 11)    // 扩展时间戳紧跟在 11 字节头之后
                    headerLen = pos + 15
                }
                prevStream[key] = msgStreamId
                prevTimestamp[key] = timestamp
                prevType[key] = typeId
                prevLen[key] = msgLen

            case 1:
                guard available() >= pos + 7 else { return }
                // 先判断原始 3 字节 delta 是否为 sentinel，再决定是否读扩展时间戳覆盖它
                let rawDelta = b24(pos)
                var delta = rawDelta
                var hLen = pos + 7
                if rawDelta == 0xFFFFFF {
                    guard available() >= pos + 11 else { return }
                    delta = b32(pos + 7)
                    hLen = pos + 11
                }
                timestamp = (prevTimestamp[key] ?? 0) &+ delta
                msgLen = Int(b24(pos + 3))
                typeId = byte(pos + 6)
                msgStreamId = prevStream[key] ?? 0
                headerLen = hLen
                prevExtended[key] = (rawDelta == 0xFFFFFF)
                prevTimestamp[key] = timestamp
                prevType[key] = typeId
                prevLen[key] = msgLen

            case 2:
                guard available() >= pos + 3 else { return }
                let rawDelta = b24(pos)
                var delta = rawDelta
                var hLen = pos + 3
                if rawDelta == 0xFFFFFF {
                    guard available() >= pos + 7 else { return }
                    delta = b32(pos + 3)
                    hLen = pos + 7
                }
                timestamp = (prevTimestamp[key] ?? 0) &+ delta
                msgLen = prevLen[key] ?? 0
                typeId = prevType[key] ?? 0
                msgStreamId = prevStream[key] ?? 0
                headerLen = hLen
                prevExtended[key] = (rawDelta == 0xFFFFFF)
                prevTimestamp[key] = timestamp

            default:
                msgLen = prevLen[key] ?? 0
                typeId = prevType[key] ?? 0
                msgStreamId = prevStream[key] ?? 0
                timestamp = prevTimestamp[key] ?? 0
                headerLen = pos
                // 上一帧用了扩展时间戳时，续块里也要吃掉 4 字节扩展时间戳
                if prevExtended[key] == true {
                    guard available() >= pos + 4 else { return }
                    headerLen = pos + 4
                }
            }

            let already = partial[key]?.data.count ?? 0
            let remaining = msgLen - already
            let take = min(chunkSize, max(0, remaining))
            guard available() >= headerLen + take else { return }

            let payloadStart = cursor + headerLen
            let payloadEnd = payloadStart + take
            let payload = buffer.subdata(in: (buffer.startIndex + payloadStart)..<(buffer.startIndex + payloadEnd))
            cursor += headerLen + take
            progressed = true

            if var m = partial[key] {
                m.data.append(payload)
                m.length = max(m.length, msgLen)
                partial[key] = m
            } else {
                partial[key] = PartialMessage(typeId: typeId, timestamp: timestamp,
                                              length: msgLen, data: payload)
            }

            if let m = partial[key], m.data.count >= m.length {
                partial[key] = nil
                handleMessage(m)
            }
        }

        // 定期把已消费的部分丢掉
        if cursor > 256 * 1024 {
            buffer.removeSubrange(buffer.startIndex..<(buffer.startIndex + cursor))
            cursor = 0
        }
    }

    private var prevStream: [UInt32: UInt32] = [:]
    private var prevTimestamp: [UInt32: UInt32] = [:]
    private var prevType: [UInt32: UInt8] = [:]
    private var prevLen: [UInt32: Int] = [:]
    private var prevExtended: [UInt32: Bool] = [:]
    /// 我方发送用的 chunk size（协议：未声明前必须是 128）
    private var sendChunkSize = 128
    /// 对端声明的窗口确认大小与已读字节数
    private var ackWindow = 2500000
    private var ackBytes = 0
    /// 有些 CDN 要求把 token 挂在 app 上：app = "live?token=..."
    var appIncludesQuery = false
    private var partial: [UInt32: PartialMessage] = [:]

    private func handleMessage(_ m: PartialMessage) {
        switch m.typeId {
        case 0x01:  // Set Chunk Size（只影响对端→我方）
            if m.data.count >= 4 {
                chunkSize = Int(be32(m.data, 0) & 0x7FFFFFFF)
                if chunkSize <= 0 { chunkSize = 128 }
                AppLog.shared.log("对端 chunk size = \(chunkSize)")
            }
        case 0x05:  // Window Acknowledgement Size
            if m.data.count >= 4 {
                ackWindow = max(1, Int(be32(m.data, 0) & 0x7FFFFFFF))
            }
        case 0x06:  // Set Peer Bandwidth：回一个窗口大小
            if m.data.count >= 4 {
                let w = be32(m.data, 0)
                var d = Data(); var v = w.bigEndian
                withUnsafeBytes(of: &v) { d.append(contentsOf: $0) }
                sendRaw(type: 0x05, streamId: 0, payload: d)
            }
        case 0x04:  // User Control
            break
        case 0x14:  // AMF0 命令
            handleCommand(m.data)
        case 0x08:  // 音频
            if audioMsgCount < 3 {
                audioMsgCount += 1
                AppLog.shared.log("音频包 #\(audioMsgCount) \(m.data.count) 字节 首字节=\(m.data.first ?? 0)")
            }
            report(.audio(bytes: m.data, timestamp: m.timestamp))
        case 0x09:  // 视频
            if videoMsgCount < 3 {
                videoMsgCount += 1
                let head = m.data.prefix(5).map { String(format: "%02x", $0) }.joined(separator: " ")
                AppLog.shared.log("视频包 #\(videoMsgCount) \(m.data.count) 字节 头=\(head)")
            }
            report(.video(bytes: m.data, timestamp: m.timestamp))
        case 0x12:  // onMetaData（AMF0 数据消息）
            if let meta = AMF0.decodeMetadata(m.data) {
                report(.metadata(meta))
            }
        default:
            break
        }
    }

    private func handleCommand(_ data: Data) {
        let (values, _) = AMF0.decode(data)
        guard let name = values.first as? String else { return }
        var info = ""
        for v in values {
            if let d = v as? [String: Any] {
                let code = (d["code"] as? String) ?? ""
                let level = (d["level"] as? String) ?? ""
                let desc = (d["description"] as? String) ?? ""
                if !code.isEmpty || !desc.isEmpty {
                    info = " code=\(code) level=\(level) desc=\(desc)"
                }
            }
        }
        AppLog.shared.log("收到命令 \(name)\(info)")
        switch name {
        case "_result":
            if connecting {
                connecting = false
                sendCreateStream()
            } else if !playing {
                // createStream 的结果里带 streamId
                if let obj = values.last as? [String: Any], let sid = obj["streamId"] as? Double {
                    streamId = UInt32(sid)
                } else if values.count >= 4, let sid = values[3] as? Double {
                    streamId = UInt32(sid)
                }
                sendPlay()
            }
        case "onStatus":
            if values.count >= 4, let info = values[3] as? [String: Any] {
                let code = (info["code"] as? String) ?? ""
                let desc = (info["description"] as? String) ?? code
                report(.status(desc.isEmpty ? code : desc))
            }
        default:
            break
        }
    }

    private func report(_ e: Event) {
        onEvent?(e)
    }

    // MARK: 小工具

    private func be32(_ d: Data, _ i: Int) -> UInt32 {
        guard i + 3 < d.count else { return 0 }
        return (UInt32(d[i]) << 24) | (UInt32(d[i+1]) << 16) | (UInt32(d[i+2]) << 8) | UInt32(d[i+3])
    }

}

// MARK: - AMF0

enum AMF0 {

    static func string(_ s: String) -> Data {
        let bytes = Array(s.utf8)
        if bytes.count <= Int(UInt16.max) {
            var d = Data([0x02])
            var len = UInt16(bytes.count).bigEndian
            withUnsafeBytes(of: &len) { d.append(contentsOf: $0) }
            d.append(contentsOf: bytes)
            return d
        } else {
            var d = Data([0x0C])
            var len = UInt32(bytes.count).bigEndian
            withUnsafeBytes(of: &len) { d.append(contentsOf: $0) }
            d.append(contentsOf: bytes)
            return d
        }
    }

    static func number(_ n: Double) -> Data {
        var d = Data([0x00])
        var bits = n.bitPattern.bigEndian
        withUnsafeBytes(of: &bits) { d.append(contentsOf: $0) }
        return d
    }

    static func null() -> Data { Data([0x05]) }

    static func boolean(_ b: Bool) -> Data { Data([0x01, b ? 1 : 0]) }

    static func object(_ o: [String: Any]) -> Data {
        var d = Data([0x03])
        for (k, v) in o {
            let kb = Array(k.utf8)
            var len = UInt16(kb.count).bigEndian
            withUnsafeBytes(of: &len) { d.append(contentsOf: $0) }
            d.append(contentsOf: kb)
            d.append(value(v))
        }
        d.append(contentsOf: [0x00, 0x00, 0x09])
        return d
    }

    private static func value(_ v: Any) -> Data {
        switch v {
        case let s as String: return string(s)
        case let n as Double: return number(n)
        case let n as Int:    return number(Double(n))
        case let b as Bool:   return boolean(b)
        case let o as [String: Any]: return object(o)
        default: return null()
        }
    }

    /// 解析 AMF0 序列，返回所有值
    static func decode(_ data: Data) -> ([Any], Int) {
        var i = 0
        var out: [Any] = []
        while i < data.count {
            let v = readValue(data, &i)
            if v == nil { break }
            if let v = v { out.append(v) }
        }
        return (out, i)
    }

    /// 解析 AMF0 object/ECMA Array 的 key/value 属性表，直到 0x00 0x00 0x09 结束标记
    private static func readObjectProperties(_ d: Data, _ i: inout Int) -> [String: Any] {
        var dict: [String: Any] = [:]
        while i + 2 <= d.count {
            let len = Int(d[i]) << 8 | Int(d[i + 1]); i += 2
            if len == 0 {
                guard i < d.count else { return dict }
                let marker = d[i]; i += 1
                if marker == 0x09 { return dict }
                continue
            }
            guard i + len <= d.count else { return dict }
            let key = String(data: d.subdata(in: i..<(i + len)), encoding: .utf8) ?? ""
            i += len
            if let v = readValue(d, &i) { dict[key] = v }
        }
        return dict
    }

    private static func readValue(_ d: Data, _ i: inout Int) -> Any? {
        guard i < d.count else { return nil }
        let t = d[i]; i += 1
        switch t {
        case 0x00:
            guard i + 8 <= d.count else { return nil }
            var bits: UInt64 = 0
            for k in 0..<8 { bits = (bits << 8) | UInt64(d[i+k]) }
            i += 8
            return Double(bitPattern: bits)
        case 0x01:
            guard i < d.count else { return nil }
            let b = d[i]; i += 1
            return b != 0
        case 0x02:
            guard i + 2 <= d.count else { return nil }
            let len = Int(d[i]) << 8 | Int(d[i+1]); i += 2
            guard i + len <= d.count else { return nil }
            let s = String(data: d.subdata(in: i..<(i+len)), encoding: .utf8) ?? ""
            i += len
            return s
        case 0x0C:
            guard i + 4 <= d.count else { return nil }
            let len = Int(d[i]) << 24 | Int(d[i+1]) << 16 | Int(d[i+2]) << 8 | Int(d[i+3]); i += 4
            guard i + len <= d.count else { return nil }
            let s = String(data: d.subdata(in: i..<(i+len)), encoding: .utf8) ?? ""
            i += len
            return s
        case 0x03:
            return readObjectProperties(d, &i)
        case 0x05, 0x06:
            return NSNull()
        case 0x08:  // ECMA Array：4 字节 count + 与 object 相同的属性表
            guard i + 4 <= d.count else { return nil }
            i += 4
            return readObjectProperties(d, &i)
        case 0x0A:
            guard i + 4 <= d.count else { return nil }
            let n = Int(d[i]) << 24 | Int(d[i+1]) << 16 | Int(d[i+2]) << 8 | Int(d[i+3])
            i += 4
            var arr: [Any] = []
            for _ in 0..<max(0, min(n, 4096)) {
                if let v = readValue(d, &i) { arr.append(v) }
            }
            return arr
        default:
            return nil
        }
    }

    /// onMetaData：AMF0 字符串 "onMetaData" + ECMA 数组/对象
    static func decodeMetadata(_ data: Data) -> [String: Any]? {
        let (vals, _) = decode(data)
        for v in vals {
            if let d = v as? [String: Any] { return d }
        }
        return nil
    }
}
