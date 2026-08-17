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
//    2. 在选择器里一次性选中五类样本（顺序无所谓，报告按选择顺序编号）：
//         A. 相机直出、未编辑的 Live Photo
//         B. 在「照片」里编辑过的 Live Photo（裁切或滤镜都算）
//         C. 在「照片」里把 Live 关掉、只留关键帧的照片
//         D. AirDrop / 共享相册 / 第三方 app 写入的 Live Photo
//         E. 普通静态照片（对照组，用来确认否定路径是干净的）
//    3. 读 Xcode console 里最后那张表。
//
//  判定要点：
//    - movie UTI 未注册 ≠ 失败。C 类的正确结果就是「无 mov」，要确认它干净地
//      走到无 mov 分支而不是抛错。
//    - PHLivePhoto.request 的 resultHandler 可能被调用多次，先 degraded 再完整。
//      拿到 degraded 就判成功是误判，所以这里记录**每一次**回调。
//    - 两次 loadFileRepresentation 严格串行。同一 itemProvider 的并发文件请求
//      没有文档保证，且临时文件生命周期会和上一个 closure 交错。
//

import AVFoundation
import ImageIO
import Photos
import PhotosUI
import UIKit
import UniformTypeIdentifiers

// MARK: - 报告行

struct ProbeRow {
    var index: Int
    var registeredTypeIdentifiers: [String] = []

    var stillRequestedUTI: String?
    var stillFileBytes: Int?
    var stillContentID: String?          // MakerApple dict, key "17"
    var stillLoadError: String?

    var movUTIRegistered = false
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
        if stillLoadError != nil { return "STILL-LOAD-FAILED" }
        if !movUTIRegistered { return "NO-MOV (静态或已关闭 Live)" }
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

// MARK: - 探针

@MainActor
final class ProbeViewController: UIViewController, PHPickerViewControllerDelegate {

    /// 决策相关：默认 .automatic 时系统可能替你把 HEIC 转成 JPEG。
    /// 探针必须用生产环境打算用的值，否则测的不是同一条链路。
    private let representationMode: PHPickerConfiguration.AssetRepresentationMode = .current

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
            switch await loadFile(provider, uti: stillUTI, into: workDir, name: "still-\(index)") {
            case .success(let url):
                stillURL = url
                row.stillFileBytes = fileSize(url)
                row.stillContentID = appleContentIdentifier(ofStillAt: url)
            case .failure(let e):
                row.stillLoadError = String(describing: e)
            }
        } else {
            row.stillLoadError = "没有可用的 still UTI"
        }

        // ---- mov（串行，在 still 完成之后）----
        let movUTI = UTType.quickTimeMovie.identifier      // "com.apple.quicktime-movie"
        row.movUTIRegistered = row.registeredTypeIdentifiers.contains(movUTI)
        var movURL: URL?
        if row.movUTIRegistered {
            switch await loadFile(provider, uti: movUTI, into: workDir, name: "mov-\(index)") {
            case .success(let url):
                movURL = url
                row.movFileBytes = fileSize(url)
                row.movContentID = await quickTimeContentIdentifier(ofMovieAt: url)
            case .failure(let e):
                row.movLoadError = String(describing: e)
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
    ) async -> Result<URL, Error> {
        await withCheckedContinuation { cont in
            let once = Once()
            provider.loadFileRepresentation(forTypeIdentifier: uti) { url, error in
                guard let url else {
                    once.run { cont.resume(returning: .failure(error ?? ProbeError.noURL)) }
                    return
                }
                // ↓ 必须在这个 closure 返回前完成，之后 url 就失效了
                let dest = dir.appendingPathComponent("\(name).\(url.pathExtension)")
                do {
                    try? FileManager.default.removeItem(at: dest)
                    try FileManager.default.copyItem(at: url, to: dest)
                    once.run { cont.resume(returning: .success(dest)) }
                } catch {
                    once.run { cont.resume(returning: .failure(error)) }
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

    private func fileSize(_ url: URL) -> Int? {
        (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int) ?? nil
    }

    // MARK: 报告

    private func printReport(_ rows: [ProbeRow]) {
        var out = "\n════════ Live Photo 配对探针 ════════\n"
        out += "preferredAssetRepresentationMode = .\(representationMode == .current ? "current" : "other")\n"
        out += "PHPickerConfiguration 未传 photoLibrary:（免相册权限模式）\n\n"

        for r in rows {
            out += "──── #\(r.index)  \(r.verdict)\n"
            out += "  registeredTypeIdentifiers (\(r.registeredTypeIdentifiers.count)):\n"
            for t in r.registeredTypeIdentifiers { out += "      \(t)\n" }
            out += "  still: uti=\(r.stillRequestedUTI ?? "—")"
                + "  bytes=\(r.stillFileBytes.map(String.init) ?? "—")\n"
            out += "  still contentID (MakerApple#17): \(r.stillContentID ?? "‹缺失›")\n"
            if let e = r.stillLoadError { out += "  still 加载错误: \(e)\n" }
            out += "  mov  registered=\(r.movUTIRegistered)"
                + "  bytes=\(r.movFileBytes.map(String.init) ?? "—")\n"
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
        out += String(format: "%-4@ %-10@ %-10@ %-8@ %@\n",
                      "#" as NSString, "mov UTI" as NSString, "ID 匹配" as NSString,
                      "回调数" as NSString, "判定" as NSString)
        for r in rows {
            out += String(format: "%-4d %-10@ %-10@ %-8d %@\n",
                          r.index,
                          (r.movUTIRegistered ? "有" : "无") as NSString,
                          (r.pairingIDsMatch.map { $0 ? "是" : "否" } ?? "—") as NSString,
                          r.livePhotoCallbacks.count,
                          r.verdict as NSString)
        }
        out += "\n落地文件保留在: \(workDir.path)\n"
        out += "════════════════════════════════════\n"
        print(out)
    }
}

enum ProbeError: Error { case noURL }
