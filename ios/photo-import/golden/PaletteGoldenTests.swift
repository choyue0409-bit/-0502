//
//  PaletteGoldenTests.swift  —— A 层 golden 测试
//
//  A 层的定义：输入是签进仓库的 64x48 RGBX raw buffer，**不经过 ImageIO**。
//  所以它是纯函数测试，不受 ImageIO 缩放 kernel 的版本漂移影响，断言写成精确相等。
//  （B 层是几张真实 HEIC + ΔE00 容差，在另一个 target，见 golden/README.md。）
//
//  接线：
//    1. 把 golden/fixtures/*.bin 和 *.expected.json 加进测试 target 的 Copy Bundle Resources。
//    2. 把下面的 typealias 指向生产实现：
//         typealias PaletteUnderTest = ZaiChang.PaletteExtractor
//       生产实现需要暴露 plainArgmaxIndex —— 没有它，spread_vs_concentrated
//       那条断言写不出来，邻域求和是否真的生效就无法证明。
//
//  这个文件里自带一份 Swift 参考实现。它和 make_buffers.py 里的 Python 参考实现
//  是两份独立移植，所以「两边一致」有信息量。生产实现接上之后如果对不上，
//  差异在生产实现那边 —— 不要改期望值绕过它。
//

import CryptoKit
import XCTest

/// 换成生产实现即可，其余不用动。
typealias PaletteUnderTest = PaletteReference

// MARK: - 期望值模型（对应 make_buffers.py 写出的 .expected.json）

struct GoldenExpectation: Decodable {
    struct Buffer: Decodable {
        let width: Int
        let height: Int
        let bytes_per_pixel: Int
    }
    struct BucketRef: Decodable {
        let bucket5: [Int]
        let bucket_index: Int
    }
    struct NeighborhoodRef: Decodable {
        let bucket5: [Int]
        let bucket_index: Int
        let neighborhood_sum: Int
    }
    struct Swatch: Decodable {
        let rgb: [Int]
        let hex: String
    }
    struct Result: Decodable {
        let occupied_buckets: Int
        let plain_argmax: BucketRef
        let neighborhood_argmax: NeighborhoodRef
        let plain_equals_neighborhood: Bool
        let top_two_count_margin: Int?
        let tiers_derivation: String
        let palette: [String: Swatch]
    }
    let fixture: String
    let why: String
    let algorithm_version: Int
    let buffer: Buffer
    let buffer_sha256: String
    let human_verified: Bool
    let result: Result
}

// MARK: - 测试

final class PaletteGoldenTests: XCTestCase {

    /// 顺序即优先级：dominant 只是健全性检查，后三个才是真正防回归的。
    static let fixtures = [
        "palette_v2_dominant",
        "palette_v2_near_tie_distant",
        "palette_v2_boundary_straddle",
        "palette_v2_spread_vs_concentrated",
    ]

    // MARK: 主测试

    func test_allFixturesMatchFrozenExpectations() throws {
        for name in Self.fixtures {
            try XCTContext.runActivity(named: name) { _ in
                let (buffer, expected) = try load(name)

                // .bin 没被手改过
                let digest = SHA256.hash(data: Data(buffer))
                    .map { String(format: "%02x", $0) }.joined()
                XCTAssertEqual(digest, expected.buffer_sha256,
                               "\(name).bin 与 .expected.json 记录的 sha256 不符 —— "
                               + "要么 .bin 被手改了，要么该重跑 make_buffers.py")

                XCTAssertEqual(buffer.count,
                               expected.buffer.width * expected.buffer.height * expected.buffer.bytes_per_pixel,
                               "\(name): buffer 尺寸与 spec 不符")

                let got = PaletteUnderTest.analyse(
                    rgbx: buffer,
                    bytesPerPixel: expected.buffer.bytes_per_pixel
                )

                // ── 分桶层：这是真正要锁的东西 ──
                XCTAssertEqual(got.winningIndex, expected.result.neighborhood_argmax.bucket_index,
                               "\(name): 冠军桶不符（期望 \(expected.result.neighborhood_argmax.bucket5)，"
                               + "实际 \(Self.bucket5(got.winningIndex))）")
                XCTAssertEqual(got.winningNeighborhoodSum, expected.result.neighborhood_argmax.neighborhood_sum,
                               "\(name): 冠军桶的邻域和不符")
                XCTAssertEqual(got.plainArgmaxIndex, expected.result.plain_argmax.bucket_index,
                               "\(name): plain argmax 不符（期望 \(expected.result.plain_argmax.bucket5)，"
                               + "实际 \(Self.bucket5(got.plainArgmaxIndex))）")
                XCTAssertEqual(got.occupiedBuckets, expected.result.occupied_buckets,
                               "\(name): 非空桶数不符")
                XCTAssertEqual(got.topTwoMargin, expected.result.top_two_count_margin,
                               "\(name): 前两名计数差不符")

                // ── 三档色层：推导方式未定案，PLACEHOLDER 时只做软校验 ──
                if expected.result.tiers_derivation.hasPrefix("PLACEHOLDER") {
                    // 原型里三档色到底是「桶代表色 + 明度偏移」还是「桶内像素均值」还没确认。
                    // 确认后把 make_buffers.py 的 derive_tiers 换成真实推导、重跑、
                    // 把 tiers_derivation 改成正式名字，这个分支就会自动转成硬断言。
                    print("⚠️ \(name): 三档色推导仍是 \(expected.result.tiers_derivation)，跳过调色板断言")
                } else {
                    for tier in ["midtone", "highlight", "shadow"] {
                        let want = try XCTUnwrap(expected.result.palette[tier]).rgb
                        let have = try XCTUnwrap(got.palette[tier])
                        XCTAssertEqual(have, want, "\(name): \(tier) 档不符")
                    }
                }
            }
        }
    }

    // MARK: 邻域求和必须真的被执行到

    /// 如果这条挂了，说明邻域求和没生效或被写错成了普通 argmax。
    /// 只有主色明确的 fixture 通过是没有意义的 —— 那条分支根本没被走到。
    func test_neighborhoodSumChangesTheAnswer_onSpreadFixture() throws {
        let (buffer, expected) = try load("palette_v2_spread_vs_concentrated")
        XCTAssertFalse(expected.result.plain_equals_neighborhood,
                       "fixture 自身失效：它应该构造出 plain 与 neighborhood 分歧的情形")

        let got = PaletteUnderTest.analyse(rgbx: buffer, bytesPerPixel: 4)
        XCTAssertNotEqual(got.plainArgmaxIndex, got.winningIndex,
                          "邻域求和没有改变答案。主色区摊在 6 个相邻桶（各 340），"
                          + "次色区集中在单桶（800）—— 普通 argmax 会选次色区，这是它要修的 bug。")
        XCTAssertEqual(Self.bucket5(got.winningIndex), [24, 15, 7])
        XCTAssertEqual(Self.bucket5(got.plainArgmaxIndex), [5, 9, 22])
    }

    // MARK: 顺序无关性

    /// 邻域求和在**颜色空间**做，与像素排列无关。这条断言把这个性质钉住：
    /// 以后若有人改成空间感知（局部平均、边缘加权），这里会红，提示 fixture 需要重设计。
    func test_resultIsIndependentOfPixelOrder() throws {
        for name in Self.fixtures {
            let (buffer, _) = try load(name)
            let base = PaletteUnderTest.analyse(rgbx: buffer, bytesPerPixel: 4)
            let shuffled = Self.shuffledPixels(buffer, bytesPerPixel: 4, seed: 0xC0FFEE)
            let after = PaletteUnderTest.analyse(rgbx: shuffled, bytesPerPixel: 4)
            XCTAssertEqual(base.winningIndex, after.winningIndex, "\(name): 结果依赖了像素顺序")
            XCTAssertEqual(base.plainArgmaxIndex, after.plainArgmaxIndex, "\(name): plain argmax 依赖了像素顺序")
        }
    }

    // MARK: 冻结前的人工核验闸门

    /// 期望值是由 Python 参考实现产出的，不是手算的，但仍必须被人工核验一次再冻结。
    /// 这条会一直红到你把生产实现跑过一遍、逐字段对上、把 human_verified 改成 true。
    /// 这是清单项，不是缺陷。
    func test_goldenBaselinesAreHumanVerified() throws {
        var unverified: [String] = []
        for name in Self.fixtures where !(try load(name).1.human_verified) {
            unverified.append(name)
        }
        XCTAssertTrue(unverified.isEmpty,
                      "以下 golden 还没人工核验过，冻结前不能算数：\(unverified.joined(separator: ", "))")
    }

    // MARK: 辅助

    private func load(_ name: String) throws -> ([UInt8], GoldenExpectation) {
        let bundle = Bundle(for: Self.self)
        let binURL = try XCTUnwrap(bundle.url(forResource: name, withExtension: "bin"),
                                   "找不到 \(name).bin —— 加进测试 target 的 Copy Bundle Resources 了吗？")
        let jsonURL = try XCTUnwrap(bundle.url(forResource: name + ".expected", withExtension: "json"),
                                    "找不到 \(name).expected.json")
        let buffer = [UInt8](try Data(contentsOf: binURL))
        let expected = try JSONDecoder().decode(GoldenExpectation.self, from: try Data(contentsOf: jsonURL))
        return (buffer, expected)
    }

    private static func bucket5(_ index: Int) -> [Int] {
        [(index >> 10) & 31, (index >> 5) & 31, index & 31]
    }

    /// 与 make_buffers.py 同一个 SplitMix64 + Fisher-Yates，保证跨语言可复现。
    private static func shuffledPixels(_ buf: [UInt8], bytesPerPixel bpp: Int, seed: UInt64) -> [UInt8] {
        var pixels: [[UInt8]] = stride(from: 0, to: buf.count, by: bpp).map { Array(buf[$0..<$0 + bpp]) }
        var rng = SplitMix64(seed: seed)
        var i = pixels.count - 1
        while i > 0 {
            let j = Int(rng.below(UInt64(i + 1)))
            pixels.swapAt(i, j)
            i -= 1
        }
        return pixels.flatMap { $0 }
    }
}

// MARK: - SplitMix64（与 Python 侧逐位一致）

struct SplitMix64 {
    private var s: UInt64
    init(seed: UInt64) { s = seed }

    mutating func next() -> UInt64 {
        s = s &+ 0x9E37_79B9_7F4A_7C15
        var z = s
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }

    mutating func below(_ n: UInt64) -> UInt64 { next() % n }
}

// MARK: - Swift 参考实现
//
// 接上生产实现后这一段可以删掉，但建议留着：它是 v2 算法的可执行规格，
// 而且给了你一个「两份独立实现」的交叉验证点。

enum PaletteReference {

    static let bucketSide = 32
    static let histSize = 32768

    struct Analysis {
        var plainArgmaxIndex: Int
        var winningIndex: Int
        var winningNeighborhoodSum: Int
        var occupiedBuckets: Int
        var topTwoMargin: Int?
        var palette: [String: [Int]]
    }

    static func analyse(rgbx buf: [UInt8], bytesPerPixel bpp: Int) -> Analysis {
        // ⚠️ 直方图必须是定长数组，不能是 Dictionary。
        // Swift 的 Hasher 默认每进程随机播种，Dictionary 的遍历顺序在不同进程间会变，
        // 于是 `histogram.max(by:)` 在近似平局时会给出不同答案 —— 同一张照片重新导入
        // 可能得到不同的 hero 色。128KB 定长数组顺带还更快。
        // near_tie_distant 那个 fixture 就是这个 bug 的探测器：用 Dictionary 时它会间歇性挂。
        var hist = [Int32](repeating: 0, count: histSize)
        var off = 0
        while off + 2 < buf.count {
            let idx = (Int(buf[off] >> 3) << 10)
                | (Int(buf[off + 1] >> 3) << 5)
                | Int(buf[off + 2] >> 3)          // 第 4 字节是 skip，不读
            hist[idx] += 1
            off += bpp
        }

        // plain argmax：按索引序遍历 + 严格 > ⇒ 平局取索引最小
        var plainIdx = -1
        var plainCount: Int32 = -1
        for i in 0..<histSize where hist[i] > plainCount {
            plainIdx = i
            plainCount = hist[i]
        }

        // 3x3x3 邻域求和。只有 count > 0 的桶可以当中心，
        // 否则可能返回一个图里根本不存在的颜色。边界钳位，不环绕。
        var bestIdx = -1
        var bestSum: Int32 = -1
        var occupied = 0
        for i in 0..<histSize where hist[i] > 0 {
            occupied += 1
            let r = (i >> 10) & 31, g = (i >> 5) & 31, b = i & 31
            var sum: Int32 = 0
            for dr in -1...1 {
                let rr = r + dr
                guard rr >= 0, rr < bucketSide else { continue }
                for dg in -1...1 {
                    let gg = g + dg
                    guard gg >= 0, gg < bucketSide else { continue }
                    for db in -1...1 {
                        let bb = b + db
                        guard bb >= 0, bb < bucketSide else { continue }
                        sum += hist[(rr << 10) | (gg << 5) | bb]
                    }
                }
            }
            if sum > bestSum {          // 严格 > ⇒ 平局取索引最小
                bestSum = sum
                bestIdx = i
            }
        }

        // 前两名计数差 —— 只用于诊断「这张图有多接近抛硬币」
        var counts: [Int32] = []
        for i in 0..<histSize where hist[i] > 0 { counts.append(hist[i]) }
        counts.sort(by: >)
        let margin: Int? = counts.count > 1 ? Int(counts[0] - counts[1]) : nil

        let b5 = ((bestIdx >> 10) & 31, (bestIdx >> 5) & 31, bestIdx & 31)
        return Analysis(
            plainArgmaxIndex: plainIdx,
            winningIndex: bestIdx,
            winningNeighborhoodSum: Int(bestSum),
            occupiedBuckets: occupied,
            topTwoMargin: margin,
            palette: deriveTiers(b5)
        )
    }

    // MARK: 三档色 —— PLACEHOLDER，等原型代码确认后替换

    static func deriveTiers(_ b5: (Int, Int, Int)) -> [String: [Int]] {
        let mid = [(b5.0 << 3) | 4, (b5.1 << 3) | 4, (b5.2 << 3) | 4]
        let (h, l, s) = rgbToHls(Double(mid[0]) / 255, Double(mid[1]) / 255, Double(mid[2]) / 255)

        func toRGB(_ lightness: Double) -> [Int] {
            let (r, g, b) = hlsToRgb(h, min(max(lightness, 0), 1), s)
            // Python 的 round() 是 round-half-to-even，Swift 默认是 away-from-zero。
            // 不用 .toNearestOrEven 会在恰好 .5 的边界上和 Python 参考实现差 1。
            return [r, g, b].map { Int(($0 * 255).rounded(.toNearestOrEven)) }
        }

        return [
            "midtone": mid,
            "highlight": toRGB(l + (1.0 - l) * 0.35),
            "shadow": toRGB(l * 0.55),
        ]
    }

    // MARK: colorsys 的忠实移植（行为必须和 Python 侧一致）

    private static func pyMod(_ x: Double, _ d: Double) -> Double {
        let m = x.truncatingRemainder(dividingBy: d)
        return m < 0 ? m + d : m          // Python 的 % 对正模数总返回非负
    }

    static func rgbToHls(_ r: Double, _ g: Double, _ b: Double) -> (Double, Double, Double) {
        let maxc = max(r, max(g, b)), minc = min(r, min(g, b))
        let sumc = maxc + minc, rangec = maxc - minc
        let l = sumc / 2.0
        if minc == maxc { return (0, l, 0) }
        let s = l <= 0.5 ? rangec / sumc : rangec / (2.0 - maxc - minc)
        let rc = (maxc - r) / rangec, gc = (maxc - g) / rangec, bc = (maxc - b) / rangec
        var h: Double
        if r == maxc { h = bc - gc }
        else if g == maxc { h = 2.0 + rc - bc }
        else { h = 4.0 + gc - rc }
        return (pyMod(h / 6.0, 1.0), l, s)
    }

    static func hlsToRgb(_ h: Double, _ l: Double, _ s: Double) -> (Double, Double, Double) {
        if s == 0 { return (l, l, l) }
        let m2 = l <= 0.5 ? l * (1.0 + s) : l + s - (l * s)
        let m1 = 2.0 * l - m2
        return (v(m1, m2, h + 1.0 / 3.0), v(m1, m2, h), v(m1, m2, h - 1.0 / 3.0))
    }

    private static func v(_ m1: Double, _ m2: Double, _ hue: Double) -> Double {
        let hue = pyMod(hue, 1.0)
        if hue < 1.0 / 6.0 { return m1 + (m2 - m1) * hue * 6.0 }
        if hue < 0.5 { return m2 }
        if hue < 2.0 / 3.0 { return m1 + (m2 - m1) * (2.0 / 3.0 - hue) * 6.0 }
        return m1
    }
}
