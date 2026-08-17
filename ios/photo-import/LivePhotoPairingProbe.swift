//
//  LivePhotoPairingProbe.swift
//
//  一次性探针，不是产品代码。丢弃前不要清理它。
//
//  要回答的问题不是「能不能播」，而是：在免相册权限（PHPicker only）路径下，
//  still + mov 的 Live Photo 配对在**哪一类来源**上会断。
//
//  用法：
//    1. 把这个文件丢进任意 iOS app target，从任意地方 present ProbeViewController()。
//    2. 在选择器里一次性选中样本（顺序无所谓，报告按选择顺序编号）：
//
//       ── 配对本身 ──
//         A. 相机直出、未编辑的 Live Photo
//         B. 在「照片」里编辑过的 Live Photo（裁切或滤镜都算）
//         C. 在「照片」里把 Live 关掉、只留关键帧的照片
//         D. AirDrop / 共享相册 / 第三方 app 写入的 Live Photo
//         E. 普通静态照片（对照组，用来确认否定路径是干净的）
//
//       ── iCloud 资源路径（决定要不要等待/进度/重试，必须跑）──
//         F. iCloud 已优化、本地未下载，网络正常
//         G. 同上，但断开网络（飞行模式）
//         H. 同上，下载中途取消 / 超时  ← 把 cancelAfterSeconds 设成 2 再跑一遍
//
//       「用户在系统相册里看得到」≠「app 已经拿到本地文件」。F/G/H 直接决定：
//       是否需要等待下载、是否需要导入进度、失败要不要重试、以及**配对会不会
//       在云端资源路径上断掉**（比如 still 下来了、mov 没下来 → 部分配对）。
//
//    3. 读 Xcode console 里最后那张表。
//
//  判定要点：
//    - movie UTI 未注册 ≠ 失败。C 类的正确结果就是「无 mov」，要确认它干净地
//      走到无 mov 分支而不是抛错。
//    - PHLivePhoto.request 的 resultHandler 可能被调用多次，先 degraded 再完整。
//      拿到 degraded 就判成功是误判，所以这里记录**每一次**回调。
//    - 两次 loadFileRepresentation 严格串行。同一 itemProvider 的并发文件请求
//      没有文档保证，且临时文件生命周期会和上一个 closure 交错。
//    - 每次 load 都记录耗时、Progress 采样、以及结局（完成/超时/取消/错误）。
//      本地文件是毫秒级；F 类会是秒级，那个差值就是「需要显示进度」的证据。
//

import AVFoundation
import ImageIO
import Photos
import PhotosUI
import UIKit
import UniformTypeIdentifiers

// MARK: - 报告行

/// 一次 loadFileRepresentation 的完整结局。本地文件和 iCloud 未下载的文件在这里
/// 长得完全不同，而那个差别就是导入 UX 的设计依据。
struct LoadOutcome {
    enum Result: String {
        case completed          // 拿到文件
        case timedOut           // 超过 loadTimeout 仍未回调
        case cancelledByProbe   // cancelAfterSeconds 触发，模拟用户取消
        case failed             // 系统返回 error
    }
    var result: Result
    var elapsedMs: Int
    var bytes: Int?
    var url: URL?
    var error: String?
    /// Progress.fractionCompleted 的采样（每 250ms 一次）。本地文件通常是空的或只有 1.0；
    /// iCloud 下载会看到爬升过程 —— 有爬升就意味着必须显示进度。
    var progressSamples: [Double] = []

    var summary: String {
        var s = "\(result.rawValue) \(elapsedMs)ms"
        if let bytes { s += " \(bytes)B" }
        if !progressSamples.isEmpty {
            s += " progress=[" + progressSamples.map { String(format: "%.2f", $0) }.joined(separator: ",") + "]"
        }
        if let error { s += " error=\(error)" }
        return s
    }
}

struct ProbeRow {
    var index: Int
    var registeredTypeIdentifiers: [String] = []

    var stillRequestedUTI: String?
    var stillLoad: LoadOutcome?
    var stillFileBytes: Int?
    var stillContentID: String?          // MakerApple dict, key "17"
    var stillLoadError: String?

    var movUTIRegistered = false
    var movLoad: LoadOutcome?
    var movFileBytes: Int?
    var movContentID: String?            // com.apple.quicktime.content.identifier
    var movLoadError: String?

    /// PHLivePhoto.request 的每一次回调，按到达顺序
    var livePhotoCallbacks: [String] = []
    var livePhotoResolved: String = "—"  // 最终判定

    var pairingIDsMatch: Bool? {
        guard let a = stillContentID, let b = movContentID else { return nil }
        return a == b
    }

    var verdict: String {
        if let s = stillLoad, s.result != .completed { return "STILL-\(s.result.rawValue.uppercased())" }
        if stillLoadError != nil { return "STILL-LOAD-FAILED" }
        if !movUTIRegistered { return "NO-MOV (静态或已关闭 Live)" }
        // ↓ still 拿到了但 mov 没拿到 —— 这就是「配对在云端资源路径上断掉」，
        //   和「这张本来就没有 mov」是完全不同的结论，不能混为一谈。
        if let m = movLoad, m.result != .completed {
            return "PARTIAL: still ✓ / mov \(m.result.rawValue)"
        }
        if movLoadError != nil { return "MOV-LOAD-FAILED" }
        switch pairingIDsMatch {
        case .some(true):  return livePhotoResolved
        case .some(false): return "ID-MISMATCH → 配对已断"
        case .none:        return "ID-MISSING → 配对已断"
        }
    }
}

// MARK: - 只执行一次的收口

private final class Once {
    private let lock = NSLock()
    private var done = false
    func run(_ body: () -> Void) {
        lock.lock()
        let shouldRun = !done
        done = true
        lock.unlock()
        if shouldRun { body() }
    }
}

/// Progress 采样在定时器队列上写、在 completion 队列上读，必须加锁——
/// 无锁的 Array 跨线程 append 会直接崩。`finished` 让定时器自己收摊，
/// 这样即使 completion 同步回调（本地文件有可能）也不会漏一个永久重复的 timer。
private final class SampleBox {
    private let lock = NSLock()
    private var samples: [Double] = []
    private var finished = false

    func append(_ v: Double) -> Bool {
        lock.lock(); defer { lock.unlock() }
        if finished { return false }
        if samples.last != v { samples.append(v) }
        return true
    }

    func finish() -> [Double] {
        lock.lock(); defer { lock.unlock() }
        finished = true
        return samples
    }

    var snapshot: [Double] {
        lock.lock(); defer { lock.unlock() }
        return samples
    }
}

// MARK: - 探针

@MainActor
final class ProbeViewController: UIViewController, PHPickerViewControllerDelegate {

    /// 决策相关：默认 .automatic 时系统可能替你把 HEIC 转成 JPEG。
    /// 探针必须用生产环境打算用的值，否则测的不是同一条链路。
    private let representationMode: PHPickerConfiguration.AssetRepresentationMode = .current

    /// 单次 loadFileRepresentation 的超时。G 类（断网 + iCloud 未下载）最可能挂在这里。
    /// 想看清系统到底会不会自己放弃，把它调到 120 跑一遍。
    private let loadTimeout: TimeInterval = 30

    /// H 类样本：非 nil 时，每次 load 都在这个时间点 progress.cancel()，
    /// 模拟用户在 iCloud 下载中途取消。跑 A–G 时留 nil，跑 H 时设成 2。
    private let cancelAfterSeconds: TimeInterval? = nil

    private var workDir: URL = {
        let dir = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("livephoto-probe", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }()

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        presentPicker()
    }

    private func presentPicker() {
        var config = PHPickerConfiguration()          // 注意：不传 photoLibrary:，即免权限模式
        config.filter = .images                       // 不用 .livePhotos，否则选不到 C/E 类样本
        config.selectionLimit = 0
        config.preferredAssetRepresentationMode = representationMode
        let picker = PHPickerViewController(configuration: config)
        picker.delegate = self
        present(picker, animated: true)
    }

    func picker(_ picker: PHPickerViewController, didFinishPicking results: [PHPickerResult]) {
        picker.dismiss(animated: true)
        Task { @MainActor in
            var rows: [ProbeRow] = []
            for (i, result) in results.enumerated() {
                rows.append(await probe(result, index: i + 1))   // 逐项串行
            }
            printReport(rows)
        }
    }

    // MARK: 单项探测

    private func probe(_ result: PHPickerResult, index: Int) async -> ProbeRow {
        var row = ProbeRow(index: index)
        let provider = result.itemProvider
        row.registeredTypeIdentifiers = provider.registeredTypeIdentifiers

        // ---- still ----
        let stillUTI = pickStillUTI(from: row.registeredTypeIdentifiers)
        row.stillRequestedUTI = stillUTI
        var stillURL: URL?
        if let stillUTI {
            let outcome = await loadFile(provider, uti: stillUTI, into: workDir, name: "still-\(index)")
            row.stillLoad = outcome
            if outcome.result == .completed, let url = outcome.url {
                stillURL = url
                row.stillFileBytes = outcome.bytes
                row.stillContentID = appleContentIdentifier(ofStillAt: url)
            } else {
                row.stillLoadError = outcome.summary
            }
        } else {
            row.stillLoadError = "没有可用的 still UTI"
        }

        // ---- mov（串行，在 still 完成之后）----
        let movUTI = UTType.quickTimeMovie.identifier      // "com.apple.quicktime-movie"
        row.movUTIRegistered = row.registeredTypeIdentifiers.contains(movUTI)
        var movURL: URL?
        if row.movUTIRegistered {
            let outcome = await loadFile(provider, uti: movUTI, into: workDir, name: "mov-\(index)")
            row.movLoad = outcome
            if outcome.result == .completed, let url = outcome.url {
                movURL = url
                row.movFileBytes = outcome.bytes
                row.movContentID = await quickTimeContentIdentifier(ofMovieAt: url)
            } else {
                row.movLoadError = outcome.summary
            }
        }

        // ---- 完整回环：从落地的两个文件重建 PHLivePhoto ----
        if let stillURL, let movURL {
            let (callbacks, resolved) = await requestLivePhoto(stillURL: stillURL, movURL: movURL)
            row.livePhotoCallbacks = callbacks
            row.livePhotoResolved = resolved
        }

        return row
    }

    private func pickStillUTI(from registered: [String]) -> String? {
        for candidate in [UTType.heic.identifier, UTType.jpeg.identifier, UTType.image.identifier] {
            if registered.contains(candidate) { return candidate }
        }
        return registered.first
    }

    // MARK: 文件落地（URL 只在 closure 内有效，必须同步拷走）

    private func loadFile(
        _ provider: NSItemProvider,
        uti: String,
        into dir: URL,
        name: String
    ) async -> LoadOutcome {
        let started = CFAbsoluteTimeGetCurrent()
        func ms() -> Int { Int((CFAbsoluteTimeGetCurrent() - started) * 1000) }

        let box = SampleBox()
        let timeout = loadTimeout
        let cancelAfter = cancelAfterSeconds

        return await withCheckedContinuation { (cont: CheckedContinuation<LoadOutcome, Never>) in
            let once = Once()

            let progress = provider.loadFileRepresentation(forTypeIdentifier: uti) { url, error in
                let elapsed = ms()
                let finish: (LoadOutcome) -> Void = { var o = $0
                    o.progressSamples = box.finish()      // finish() 同时让定时器收摊
                    once.run { cont.resume(returning: o) }
                }
                guard let url else {
                    // Progress.cancel() 会以 NSUserCancelledError 形式回来
                    let wasCancelled = (error as NSError?)?.code == NSUserCancelledError
                    finish(LoadOutcome(
                        result: wasCancelled ? .cancelledByProbe : .failed,
                        elapsedMs: elapsed, bytes: nil, url: nil,
                        error: error.map { String(describing: $0) } ?? "no URL, no error"))
                    return
                }
                // ↓ 必须在这个 closure 返回前完成，之后 url 就失效了
                let dest = dir.appendingPathComponent("\(name).\(url.pathExtension)")
                do {
                    try? FileManager.default.removeItem(at: dest)
                    try FileManager.default.copyItem(at: url, to: dest)
                    let bytes = (try? FileManager.default
                        .attributesOfItem(atPath: dest.path)[.size] as? Int) ?? nil
                    finish(LoadOutcome(result: .completed, elapsedMs: elapsed,
                                       bytes: bytes, url: dest, error: nil))
                } catch {
                    finish(LoadOutcome(result: .failed, elapsedMs: elapsed,
                                       bytes: nil, url: nil, error: "拷贝失败: \(error)"))
                }
            }

            // Progress 采样：本地文件基本采不到东西；iCloud 下载会看到爬升。
            // append 返回 false 说明已经收摊了，定时器自己取消——不依赖外部变量。
            let timer = DispatchSource.makeTimerSource(queue: .global())
            timer.schedule(deadline: .now() + 0.25, repeating: 0.25)
            timer.setEventHandler { [weak timer] in
                if !box.append(progress.fractionCompleted) { timer?.cancel() }
            }
            timer.resume()

            // H 类样本：模拟用户在 iCloud 下载中途取消
            if let cancelAfter {
                DispatchQueue.global().asyncAfter(deadline: .now() + cancelAfter) {
                    progress.cancel()
                }
            }

            // 超时兜底：G 类（断网）最可能挂在这里
            DispatchQueue.global().asyncAfter(deadline: .now() + timeout) {
                once.run {
                    progress.cancel()
                    cont.resume(returning: LoadOutcome(
                        result: .timedOut, elapsedMs: ms(),
                        bytes: nil, url: nil,
                        error: "\(Int(timeout))s 内未回调",
                        progressSamples: box.finish()))
                }
            }
        }
    }

    // MARK: content identifier 两端

    /// HEIC/JPEG 侧：MakerApple 字典的 key "17"
    private func appleContentIdentifier(ofStillAt url: URL) -> String? {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any],
              let maker = props[kCGImagePropertyMakerAppleDictionary] as? [String: Any]
        else { return nil }
        return maker["17"] as? String
    }

    /// mov 侧：com.apple.quicktime.content.identifier
    private func quickTimeContentIdentifier(ofMovieAt url: URL) async -> String? {
        let asset = AVURLAsset(url: url)
        do {
            let all = try await asset.loadMetadata(for: .quickTimeMetadata)
            let matched = AVMetadataItem.metadataItems(
                from: all,
                filteredByIdentifier: .quickTimeMetadataContentIdentifier
            )
            guard let item = matched.first else { return nil }
            return try await item.load(.stringValue)
        } catch {
            return "‹metadata 读取失败: \(error.localizedDescription)›"
        }
    }

    // MARK: 回环 —— 记录每一次回调，degraded 不算成功

    private func requestLivePhoto(stillURL: URL, movURL: URL) async -> ([String], String) {
        var callbacks: [String] = []
        var resolved = "TIMEOUT (3s 内没有非降级结果)"

        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            let once = Once()
            let finish = { once.run { cont.resume() } }

            let timeout = DispatchWorkItem { finish() }
            DispatchQueue.main.asyncAfter(deadline: .now() + 3.0, execute: timeout)

            PHLivePhoto.request(
                withResourceFileURLs: [stillURL, movURL],
                placeholderImage: nil,
                targetSize: .zero,
                contentMode: .aspectFit
            ) { livePhoto, info in
                // 回调线程本身是探针数据的一部分，文档没保证是主线程
                let onMain = Thread.isMainThread
                let degraded = (info[PHLivePhotoInfoIsDegradedKey] as? NSNumber)?.boolValue ?? false
                let cancelled = (info[PHLivePhotoInfoCancelledKey] as? NSNumber)?.boolValue ?? false
                let err = info[PHLivePhotoInfoErrorKey] as? NSError

                let line = "livePhoto=\(livePhoto != nil ? "非nil" : "nil")"
                    + " degraded=\(degraded)"
                    + " cancelled=\(cancelled)"
                    + " mainThread=\(onMain)"
                    + (err.map { " error=\($0.domain)/\($0.code)" } ?? "")

                DispatchQueue.main.async {
                    callbacks.append(line)
                    if livePhoto != nil && !degraded {
                        resolved = "PAIRED ✓（非降级结果，第 \(callbacks.count) 次回调）"
                        timeout.cancel()
                        finish()
                    } else if err != nil || cancelled {
                        resolved = "FAILED（见回调日志）"
                        timeout.cancel()
                        finish()
                    }
                }
            }
        }

        if callbacks.isEmpty { resolved = "无任何回调" }
        return (callbacks, resolved)
    }

    // MARK: 报告

    private func printReport(_ rows: [ProbeRow]) {
        var out = "\n════════ Live Photo 配对探针 ════════\n"
        out += "preferredAssetRepresentationMode = .\(representationMode == .current ? "current" : "other")\n"
        out += "PHPickerConfiguration 未传 photoLibrary:（免相册权限模式）\n"
        out += "loadTimeout = \(Int(loadTimeout))s"
            + "，cancelAfterSeconds = \(cancelAfterSeconds.map { "\(Int($0))s" } ?? "关")\n\n"

        for r in rows {
            out += "──── #\(r.index)  \(r.verdict)\n"
            out += "  registeredTypeIdentifiers (\(r.registeredTypeIdentifiers.count)):\n"
            for t in r.registeredTypeIdentifiers { out += "      \(t)\n" }
            out += "  still: uti=\(r.stillRequestedUTI ?? "—")\n"
            out += "  still load: \(r.stillLoad?.summary ?? "—")\n"
            out += "  still contentID (MakerApple#17): \(r.stillContentID ?? "‹缺失›")\n"
            if let e = r.stillLoadError { out += "  still 加载错误: \(e)\n" }
            out += "  mov  registered=\(r.movUTIRegistered)\n"
            out += "  mov  load: \(r.movLoad?.summary ?? "—")\n"
            out += "  mov  contentID: \(r.movContentID ?? "‹缺失›")\n"
            if let e = r.movLoadError { out += "  mov 加载错误: \(e)\n" }
            out += "  ID 匹配: \(r.pairingIDsMatch.map { $0 ? "是" : "否" } ?? "无法判定")\n"
            if r.livePhotoCallbacks.isEmpty {
                out += "  PHLivePhoto.request: 未调用（缺 still 或 mov）\n"
            } else {
                out += "  PHLivePhoto.request 回调 \(r.livePhotoCallbacks.count) 次:\n"
                for (i, c) in r.livePhotoCallbacks.enumerated() { out += "      [\(i + 1)] \(c)\n" }
            }
            out += "\n"
        }

        out += "──── 汇总 ────\n"
        out += "#   still(ms)  mov(ms)   mov UTI  ID匹配  回调  判定\n"
        for r in rows {
            let sMs = r.stillLoad.map { "\($0.elapsedMs)" } ?? "—"
            let mMs = r.movLoad.map { "\($0.elapsedMs)" } ?? "—"
            out += String(format: "%-3d %-10@ %-9@ %-8@ %-7@ %-5d %@\n",
                          r.index,
                          sMs as NSString,
                          mMs as NSString,
                          (r.movUTIRegistered ? "有" : "无") as NSString,
                          (r.pairingIDsMatch.map { $0 ? "是" : "否" } ?? "—") as NSString,
                          r.livePhotoCallbacks.count,
                          r.verdict as NSString)
        }
        out += "\n耗时是关键列：本地文件应是毫秒级。看到秒级 ⇒ 走了 iCloud 下载 ⇒ 导入流程\n"
        out += "必须有进度和失败重试。still 成功而 mov 超时（PARTIAL）⇒ 配对会在云端路径上断。\n"
        out += "\n落地文件保留在: \(workDir.path)\n"
        out += "════════════════════════════════════\n"
        print(out)
    }
}

