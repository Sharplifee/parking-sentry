// StreamFeed.swift — security cameras (RTSP) and GoPros, through FFmpeg.
//
// AVFoundation plays HLS and MP4 and nothing else from a network. Almost every
// security camera speaks RTSP, and a GoPro sends its live picture as an MPEG-TS
// stream over UDP. Neither has a reader in iOS, so this file adds one: FFmpeg's
// libavformat for the network side and libavcodec for decoding, with Apple's
// hardware decoder (VideoToolbox) doing the actual H.264/H.265 work so a 4K
// camera costs the phone almost nothing.
//
// Frames leave here exactly the way the phone's own camera hands them over —
// 420f biplanar pixel buffers — so the motion gate, every layer, recording and
// the stream to paired devices treat a security camera like the built-in one.
//
// What is here:
//   • StreamFeed  — any address FFmpeg can open: rtsp://, rtmp://, udp://, and
//                   http(s) .ts/.flv. Reconnects on its own when a camera drops.
//   • GoProFeed   — asks a GoPro (phone joined to its Wi-Fi) to start its live
//                   preview, keeps it alive, and reads it through StreamFeed.
//   • RTSPProbe   — checks a camera found on the network for a working RTSP path.

import Foundation
import AVFoundation
import CoreImage
import CoreVideo
import Network
import Libavformat
import Libavcodec
import Libavutil

// MARK: - FFmpeg helpers

/// Constants FFmpeg defines with function-like macros, which Swift cannot import.
enum FFmpegCodes {
    /// AVERROR(EAGAIN): the decoder wants more input before it can give a frame.
    static let again: Int32 = -EAGAIN
    /// AVERROR_EOF = -MKTAG('E','O','F',' ').
    static let endOfFile: Int32 = -0x2046_4F45
    /// AVERROR_EXIT = -MKTAG('E','X','I','T'): our interrupt callback fired.
    static let exit: Int32 = -0x5449_5845
    /// AV_CODEC_FLAG_LOW_DELAY (1 << 19).
    static let lowDelayFlag: Int32 = 1 << 19

    static func text(_ code: Int32) -> String {
        var buffer = [CChar](repeating: 0, count: 256)
        av_strerror(code, &buffer, buffer.count)
        return String(cString: buffer)
    }

    /// Quiet FFmpeg's own console logging once; our own event log says what matters.
    static let quietOnce: Void = {
        av_log_set_level(AV_LOG_ERROR)
    }()
}

/// Lets a blocked FFmpeg call (connect, read) give up — when the feed is
/// stopped, or when nothing has arrived before the deadline.
final class StreamInterrupt: @unchecked Sendable {
    private let lock = NSLock()
    private var stopped = false
    private var deadline = Date.distantFuture

    var isStopped: Bool { lock.lock(); defer { lock.unlock() }; return stopped }

    func stop() { lock.lock(); stopped = true; lock.unlock() }
    func reset() { lock.lock(); stopped = false; deadline = .distantFuture; lock.unlock() }

    /// Allow the next blocking call this many seconds before it is abandoned.
    func arm(_ seconds: TimeInterval) {
        lock.lock(); deadline = Date().addingTimeInterval(seconds); lock.unlock()
    }

    var shouldInterrupt: Bool {
        lock.lock(); defer { lock.unlock() }
        return stopped || Date() > deadline
    }
}

/// FFmpeg calls this from inside its blocking reads; non-zero means "give up".
private let streamInterruptCallback: @convention(c) (UnsafeMutableRawPointer?) -> Int32 = { opaque in
    guard let opaque else { return 0 }
    let flag = Unmanaged<StreamInterrupt>.fromOpaque(opaque).takeUnretainedValue()
    return flag.shouldInterrupt ? 1 : 0
}

/// Chooses Apple's hardware decoder whenever FFmpeg offers it.
private let pickHardwareFormat: @convention(c) (UnsafeMutablePointer<AVCodecContext>?,
                                                UnsafePointer<AVPixelFormat>?) -> AVPixelFormat = { _, formats in
    guard var p = formats else { return AV_PIX_FMT_NONE }
    var fallback = AV_PIX_FMT_NONE
    while p.pointee != AV_PIX_FMT_NONE {
        if p.pointee == AV_PIX_FMT_VIDEOTOOLBOX { return AV_PIX_FMT_VIDEOTOOLBOX }
        if fallback == AV_PIX_FMT_NONE { fallback = p.pointee }
        p += 1
    }
    return fallback
}

// MARK: - Any stream FFmpeg can open

final class StreamFeed: ExternalFeed {
    var onFrame: ((CVPixelBuffer, CMTime) -> Void)?
    var onProblem: ((String) -> Void)?
    let describing: String

    private let address: String
    private let logAddress: String
    private let isRTSP: Bool
    private let isUDP: Bool
    private let interrupt = StreamInterrupt()
    private let converter = FeedPixelConverter()
    private var thread: Thread?
    private var softwarePool: CVPixelBufferPool?
    private var softwareSize = (0, 0)

    private var framesDelivered = 0
    private var lastDelivered = Date.distantPast
    private var reportedUnsupported = false

    /// - Parameter label: shown as the source name; defaults to the host.
    init(url: URL, label: String? = nil) {
        address = url.absoluteString
        let scheme = url.scheme?.lowercased() ?? ""
        isRTSP = scheme == "rtsp" || scheme == "rtsps"
        isUDP = scheme == "udp" || scheme == "rtp"
        describing = label ?? url.host ?? url.absoluteString
        // Never write a camera password into the permanent log.
        var clean = URLComponents(url: url, resolvingAgainstBaseURL: false)
        clean?.user = nil
        clean?.password = nil
        clean?.query = nil
        logAddress = clean?.string ?? scheme
    }

    func start() {
        _ = FFmpegCodes.quietOnce
        interrupt.reset()
        let t = Thread { [weak self] in self?.runLoop() }
        t.name = "feed.stream"
        t.qualityOfService = .userInitiated
        thread = t
        t.start()
        EventLog.action("feed.stream.start", ["address": logAddress])
    }

    func stop() {
        interrupt.stop()
        thread = nil
        EventLog.action("feed.stream.stop", ["address": logAddress, "frames": framesDelivered])
    }

    // MARK: Connection loop

    private enum Outcome {
        case stopped
        case neverStarted(String)
        case dropped(String)
    }

    /// Opens the stream and keeps it open. A camera that drops after it has been
    /// working (Wi-Fi blip, camera reboot) is reconnected quietly, forever, with a
    /// growing pause. A camera that never produced a picture is reported once and
    /// the feed hands the screen back.
    private func runLoop() {
        var attempt = 0
        var useUDPForRTSP = false
        while !interrupt.isStopped {
            let outcome = session(rtspOverUDP: useUDPForRTSP)
            let reason: String
            switch outcome {
            case .stopped:
                return
            case .neverStarted(let why):
                // Some cameras refuse RTSP over TCP; try plain UDP once before giving up.
                if isRTSP && !useUDPForRTSP && framesDelivered == 0 {
                    useUDPForRTSP = true
                    EventLog.action("feed.stream.retryUDP", ["address": logAddress, "reason": why])
                    continue
                }
                if framesDelivered == 0 {
                    report(why)
                    return
                }
                reason = why
            case .dropped(let why):
                reason = why
            }
            do {
                attempt += 1
                EventLog.action("feed.stream.reconnect", ["address": logAddress,
                                                          "attempt": attempt,
                                                          "reason": reason])
                let pause = min(30.0, pow(2.0, Double(min(attempt, 5))))
                let until = Date().addingTimeInterval(pause)
                while Date() < until && !interrupt.isStopped { Thread.sleep(forTimeInterval: 0.25) }
            }
        }
    }

    private func options(rtspOverUDP: Bool) -> [(String, String)] {
        var o: [(String, String)] = [
            ("fflags", "nobuffer"),
            ("flags", "low_delay"),
            ("analyzeduration", isUDP ? "2000000" : "1000000"),
            ("probesize", isUDP ? "2000000" : "1000000"),
            ("user_agent", "MotionSentry")
        ]
        if isRTSP {
            o.append(("rtsp_transport", rtspOverUDP ? "udp" : "tcp"))
            // Socket I/O timeout in microseconds.
            o.append(("timeout", "10000000"))
            o.append(("max_delay", "500000"))
        }
        if isUDP {
            o.append(("overrun_nonfatal", "1"))
            o.append(("fifo_size", "50000000"))
            o.append(("buffer_size", "4194304"))
        }
        return o
    }

    private func session(rtspOverUDP: Bool) -> Outcome {
        var fmt: UnsafeMutablePointer<AVFormatContext>? = avformat_alloc_context()
        if fmt == nil {
            return .neverStarted("This device could not set up the video reader.")
        }
        fmt?.pointee.interrupt_callback = AVIOInterruptCB(
            callback: streamInterruptCallback,
            opaque: Unmanaged.passUnretained(interrupt).toOpaque())

        var opts: OpaquePointer?
        for (k, v) in options(rtspOverUDP: rtspOverUDP) { av_dict_set(&opts, k, v, 0) }
        interrupt.arm(15)
        let opened = avformat_open_input(&fmt, address, nil, &opts)
        av_dict_free(&opts)
        if interrupt.isStopped { if opened >= 0 { avformat_close_input(&fmt) }; return .stopped }
        guard opened >= 0, let context = fmt else {
            return .neverStarted(friendly(opened))
        }
        defer { avformat_close_input(&fmt) }

        interrupt.arm(15)
        let info = avformat_find_stream_info(context, nil)
        if interrupt.isStopped { return .stopped }
        guard info >= 0 else { return .neverStarted(friendly(info)) }

        var decoder: UnsafePointer<AVCodec>?
        let index = av_find_best_stream(context, AVMEDIA_TYPE_VIDEO, -1, -1, &decoder, 0)
        guard index >= 0, let decoder, let stream = context.pointee.streams[Int(index)] else {
            return .neverStarted("That address answered, but it is not sending any video this device can read.")
        }

        guard let codecContext = avcodec_alloc_context3(decoder) else {
            return .neverStarted("This device could not set up a decoder for that camera.")
        }
        var codecHolder: UnsafeMutablePointer<AVCodecContext>? = codecContext
        defer { avcodec_free_context(&codecHolder) }
        _ = avcodec_parameters_to_context(codecContext, stream.pointee.codecpar)
        codecContext.pointee.flags |= FFmpegCodes.lowDelayFlag

        var hardware: UnsafeMutablePointer<AVBufferRef>?
        let usingHardware = av_hwdevice_ctx_create(&hardware, AV_HWDEVICE_TYPE_VIDEOTOOLBOX, nil, nil, 0) >= 0
        if usingHardware, let hardware {
            codecContext.pointee.hw_device_ctx = av_buffer_ref(hardware)
            codecContext.pointee.get_format = pickHardwareFormat
        }
        defer { av_buffer_unref(&hardware) }

        let opening = avcodec_open2(codecContext, decoder, nil)
        guard opening >= 0 else {
            return .neverStarted("This device cannot decode that camera's video (\(FFmpegCodes.text(opening))).")
        }

        let codecName = String(cString: decoder.pointee.name)
        EventLog.action("feed.stream.opened", [
            "address": logAddress,
            "codec": codecName,
            "width": Int(codecContext.pointee.width),
            "height": Int(codecContext.pointee.height),
            "hardware": usingHardware,
            "transport": isRTSP ? (rtspOverUDP ? "udp" : "tcp") : (isUDP ? "udp" : "other")
        ])

        guard let packet = av_packet_alloc(), let frame = av_frame_alloc() else {
            return .neverStarted("This device ran out of memory opening that camera.")
        }
        var packetHolder: UnsafeMutablePointer<AVPacket>? = packet
        var frameHolder: UnsafeMutablePointer<AVFrame>? = frame
        defer {
            av_packet_free(&packetHolder)
            av_frame_free(&frameHolder)
        }

        let framesAtStart = framesDelivered
        while !interrupt.isStopped {
            interrupt.arm(10)
            let read = av_read_frame(context, packet)
            if interrupt.isStopped { return .stopped }
            if read < 0 {
                let reason = read == FFmpegCodes.exit
                    ? "No video arrived for ten seconds."
                    : friendly(read)
                return framesDelivered > framesAtStart ? .dropped(reason) : .neverStarted(reason)
            }
            if packet.pointee.stream_index == index, avcodec_send_packet(codecContext, packet) >= 0 {
                while avcodec_receive_frame(codecContext, frame) == 0 {
                    deliver(frame)
                    av_frame_unref(frame)
                }
            }
            av_packet_unref(packet)
        }
        return .stopped
    }

    // MARK: Frames

    private func deliver(_ frame: UnsafeMutablePointer<AVFrame>) {
        // The pipeline strides its own layers; anything faster than 30 a second
        // only costs power.
        let now = Date()
        guard now.timeIntervalSince(lastDelivered) >= 1.0 / 30.0 else { return }

        let format = frame.pointee.format
        var output: CVPixelBuffer?
        if format == AV_PIX_FMT_VIDEOTOOLBOX.rawValue, let raw = frame.pointee.data.3 {
            let decoded = Unmanaged<CVPixelBuffer>.fromOpaque(UnsafeRawPointer(raw)).takeUnretainedValue()
            if CVPixelBufferGetPixelFormatType(decoded) == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange {
                output = decoded
            } else {
                output = converter.buffer(from: CIImage(cvPixelBuffer: decoded))
            }
        } else {
            output = softwareCopy(frame)
        }
        guard let output else { return }

        lastDelivered = now
        framesDelivered += 1
        if framesDelivered == 1 {
            EventLog.action("feed.stream.firstFrame", [
                "address": logAddress,
                "width": CVPixelBufferGetWidth(output),
                "height": CVPixelBufferGetHeight(output),
                "hardware": format == AV_PIX_FMT_VIDEOTOOLBOX.rawValue
            ])
        }
        onFrame?(output, CMTime(seconds: now.timeIntervalSince1970, preferredTimescale: 600))
    }

    /// The rare camera whose video the hardware decoder will not take (MJPEG over
    /// RTSP, mostly) arrives as planar YUV and is copied into the capture format.
    private func softwareCopy(_ frame: UnsafeMutablePointer<AVFrame>) -> CVPixelBuffer? {
        let format = frame.pointee.format
        let planar = format == AV_PIX_FMT_YUV420P.rawValue || format == AV_PIX_FMT_YUVJ420P.rawValue
        let nv12 = format == AV_PIX_FMT_NV12.rawValue
        guard planar || nv12 else {
            if !reportedUnsupported {
                reportedUnsupported = true
                EventLog.action("feed.stream.unsupportedFormat", ["address": logAddress, "format": Int(format)])
            }
            return nil
        }
        let width = Int(frame.pointee.width) & ~1
        let height = Int(frame.pointee.height) & ~1
        guard width > 0, height > 0 else { return nil }

        if softwarePool == nil || softwareSize != (width, height) {
            let attrs: [String: Any] = [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
                kCVPixelBufferWidthKey as String: width,
                kCVPixelBufferHeightKey as String: height,
                kCVPixelBufferIOSurfacePropertiesKey as String: [:] as CFDictionary
            ]
            var pool: CVPixelBufferPool?
            CVPixelBufferPoolCreate(kCFAllocatorDefault, nil, attrs as CFDictionary, &pool)
            softwarePool = pool
            softwareSize = (width, height)
        }
        guard let pool = softwarePool else { return nil }
        var created: CVPixelBuffer?
        guard CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &created) == kCVReturnSuccess,
              let out = created,
              let y = frame.pointee.data.0, let plane1 = frame.pointee.data.1 else { return nil }

        CVPixelBufferLockBaseAddress(out, [])
        defer { CVPixelBufferUnlockBaseAddress(out, []) }
        guard let lumaBase = CVPixelBufferGetBaseAddressOfPlane(out, 0),
              let chromaBase = CVPixelBufferGetBaseAddressOfPlane(out, 1) else { return nil }
        let luma = lumaBase.assumingMemoryBound(to: UInt8.self)
        let chroma = chromaBase.assumingMemoryBound(to: UInt8.self)
        let lumaStride = CVPixelBufferGetBytesPerRowOfPlane(out, 0)
        let chromaStride = CVPixelBufferGetBytesPerRowOfPlane(out, 1)
        let ls0 = Int(frame.pointee.linesize.0)
        let ls1 = Int(frame.pointee.linesize.1)

        for row in 0..<height {
            memcpy(luma + row * lumaStride, y + row * ls0, width)
        }
        if nv12 {
            for row in 0..<(height / 2) {
                memcpy(chroma + row * chromaStride, plane1 + row * ls1, width)
            }
        } else if let plane2 = frame.pointee.data.2 {
            let ls2 = Int(frame.pointee.linesize.2)
            for row in 0..<(height / 2) {
                let d = chroma + row * chromaStride
                let u = plane1 + row * ls1
                let v = plane2 + row * ls2
                for x in 0..<(width / 2) {
                    d[2 * x] = u[x]
                    d[2 * x + 1] = v[x]
                }
            }
        }
        return out
    }

    // MARK: Problems

    /// Turns FFmpeg's error into something the operator can act on.
    private func friendly(_ code: Int32) -> String {
        let raw = FFmpegCodes.text(code)
        let lower = raw.lowercased()
        let what: String
        if lower.contains("401") || lower.contains("unauthorized") {
            what = "That camera wants a username and password. Put them in the address: rtsp://user:password@camera-address/path"
        } else if lower.contains("404") || lower.contains("not found") {
            what = "That camera answered, but there is no video at that path. Check the stream path in the camera's own app or manual."
        } else if lower.contains("refused") {
            what = "That camera refused the connection. Check the address and port (RTSP is usually 554)."
        } else if code == FFmpegCodes.exit || lower.contains("timed out") || lower.contains("timeout") {
            what = isUDP
                ? "No video arrived. Make sure this phone is on the camera's Wi-Fi and the camera is awake."
                : "That camera did not answer in time. Check it is on and on the same network as this device."
        } else if lower.contains("protocol not found") {
            what = "This kind of address is not supported yet."
        } else {
            what = "That camera could not be opened: \(raw)."
        }
        EventLog.action("feed.stream.problem", ["address": logAddress, "code": Int(code), "detail": raw])
        return what
    }

    private func report(_ text: String) {
        let handler = onProblem
        DispatchQueue.main.async { handler?(text) }
    }
}

// MARK: - GoPro

/// A GoPro's live picture. The phone joins the GoPro's own Wi-Fi (its network
/// shows up in Settings → Wi-Fi once wireless is on in the camera), then this
/// asks the camera to start its preview stream, which it sends to this phone as
/// MPEG-TS over UDP port 8554, and keeps the camera from timing the session out.
///
/// Addresses and endpoints are GoPro's published Open GoPro HTTP API:
/// http://10.5.5.9:8080/gopro/camera/stream/start?port=8554, /stream/stop and
/// /gopro/camera/keep_alive.
final class GoProFeed: ExternalFeed {
    var onFrame: ((CVPixelBuffer, CMTime) -> Void)? {
        didSet { inner.onFrame = onFrame }
    }
    var onProblem: ((String) -> Void)?
    var describing: String { "GoPro" }

    static let host = "10.5.5.9"
    static let port = 8554
    private static var base: String { "http://\(host):8080" }

    private let inner: StreamFeed
    private let session: URLSession
    private var keepAlive: DispatchSourceTimer?
    private let queue = DispatchQueue(label: "feed.gopro")
    private var stopped = false

    init() {
        inner = StreamFeed(
            url: URL(string: "udp://0.0.0.0:\(GoProFeed.port)")!,
            label: "GoPro")
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 5
        config.allowsCellularAccess = false
        session = URLSession(configuration: config)
    }

    func start() {
        stopped = false
        inner.onProblem = { [weak self] text in self?.onProblem?(text) }
        EventLog.action("feed.gopro.start", [:])
        Task { [weak self] in
            guard let self else { return }
            // A preview left running from an earlier session refuses a new start.
            _ = try? await self.get("/gopro/camera/stream/stop")
            do {
                let code = try await self.get("/gopro/camera/stream/start?port=\(GoProFeed.port)")
                guard (200...299).contains(code) else {
                    self.fail("The GoPro answered but would not start its live view (error \(code)). Stop any recording on the camera and try again.")
                    return
                }
            } catch {
                self.fail("Can't reach the GoPro. Turn on the camera's wireless connection, then join the GoPro's Wi-Fi network in Settings → Wi-Fi on this device, and try again.")
                return
            }
            guard !self.stopped else { return }
            EventLog.action("feed.gopro.previewStarted", [:])
            self.inner.start()
            self.startKeepAlive()
        }
    }

    func stop() {
        stopped = true
        keepAlive?.cancel()
        keepAlive = nil
        inner.stop()
        Task { [session] in
            var request = URLRequest(url: URL(string: GoProFeed.base + "/gopro/camera/stream/stop")!)
            request.timeoutInterval = 3
            _ = try? await session.data(for: request)
        }
        EventLog.action("feed.gopro.stop", [:])
    }

    private func startKeepAlive() {
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now() + 3, repeating: 3)
        t.setEventHandler { [weak self] in
            guard let self else { return }
            Task { _ = try? await self.get("/gopro/camera/keep_alive") }
        }
        keepAlive = t
        t.resume()
    }

    @discardableResult
    private func get(_ path: String) async throws -> Int {
        let request = URLRequest(url: URL(string: GoProFeed.base + path)!)
        let (_, response) = try await session.data(for: request)
        return (response as? HTTPURLResponse)?.statusCode ?? 0
    }

    private func fail(_ text: String) {
        EventLog.action("feed.gopro.problem", ["text": text])
        let handler = onProblem
        DispatchQueue.main.async { handler?(text) }
    }
}

// MARK: - Finding the RTSP path on a discovered camera

/// Asks a camera's RTSP server about each common stream path with DESCRIBE and
/// keeps the first that answers 200 (works) or 401 (works, needs a password).
enum RTSPProbe {
    static let commonPaths = [
        "/", "/live", "/stream1", "/h264", "/live/ch00_0", "/Streaming/Channels/101",
        "/cam/realmonitor?channel=1&subtype=0", "/videoMain", "/live.sdp", "/11",
        "/onvif1", "/media/video1", "/ch0_0.h264", "/av0_0", "/unicast"
    ]

    struct Result {
        let url: URL
        let needsPassword: Bool
    }

    static func find(host: String, port: UInt16) async -> Result? {
        for path in commonPaths {
            let address = "rtsp://\(host):\(port)\(path)"
            guard let url = URL(string: address) else { continue }
            if let code = await describe(host: host, port: port, url: address) {
                if code == 200 { return Result(url: url, needsPassword: false) }
                if code == 401 { return Result(url: url, needsPassword: true) }
            }
        }
        return nil
    }

    /// One DESCRIBE request over a plain TCP connection; returns the status code.
    private static func describe(host: String, port: UInt16, url: String) async -> Int? {
        guard let nwPort = NWEndpoint.Port(rawValue: port) else { return nil }
        let connection = NWConnection(host: NWEndpoint.Host(host), port: nwPort, using: .tcp)
        let done = OnceFlag()
        return await withCheckedContinuation { (cont: CheckedContinuation<Int?, Never>) in
            func finish(_ value: Int?) {
                guard done.claim() else { return }
                connection.cancel()
                cont.resume(returning: value)
            }
            connection.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    let request = "DESCRIBE \(url) RTSP/1.0\r\nCSeq: 2\r\nAccept: application/sdp\r\nUser-Agent: MotionSentry\r\n\r\n"
                    connection.send(content: Data(request.utf8), completion: .contentProcessed { error in
                        if error != nil { finish(nil) }
                    })
                    connection.receive(minimumIncompleteLength: 12, maximumLength: 4096) { data, _, _, _ in
                        guard let data, let head = String(data: data.prefix(64), encoding: .utf8) else {
                            finish(nil); return
                        }
                        // "RTSP/1.0 200 OK"
                        let parts = head.split(separator: " ")
                        finish(parts.count > 1 ? Int(parts[1]) : nil)
                    }
                case .failed, .cancelled:
                    finish(nil)
                default:
                    break
                }
            }
            connection.start(queue: .global(qos: .utility))
            DispatchQueue.global().asyncAfter(deadline: .now() + 3) { finish(nil) }
        }
    }
}
