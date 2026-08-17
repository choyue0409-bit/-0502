# 照片导入 / 取色：探针与 golden 测试

两件独立的东西，优先级不同。

| | 是什么 | 生命周期 |
|---|---|---|
| `LivePhotoPairingProbe.swift` | 一次性探针，回答「免相册权限下 Live Photo 配对在哪类来源上会断」 | 用完即弃 |
| `golden/` | A 层 golden 测试 + fixture 生成器 | 长期维护 |

---

## 1. Live Photo 配对探针

**为什么它优先级最高**：它决定整条 Live Photo 路径成不成立，因此也决定要不要申请
完整照片库权限。这个决定卡在其余所有工作前面。

丢进任意 iOS target，`present(ProbeViewController())`，在选择器里一次性选中五类样本：

| 类别 | 样本 | 期望结果 |
|---|---|---|
| A | 相机直出、未编辑的 Live Photo | `PAIRED ✓` |
| B | **在「照片」里编辑过的** Live Photo | 这是最关键的一类 —— PHPicker 给的是编辑后渲染版，渲染过程有没有保住 content identifier 决定它还能不能播 |
| C | 在「照片」里关掉 Live、只留关键帧 | `NO-MOV`，且必须干净地走到无 mov 分支而不是抛错 |
| D | AirDrop / 共享相册 / 第三方 app 写入 | 配对最可能断的路径，而用户不知道来源有区别 |
| E | 普通静态照片（对照组） | `NO-MOV` |

报告里要看的是**配对在哪一类上断**，不是「能不能播」。所以每行都打出
`registeredTypeIdentifiers` 全量、两侧 content identifier 的实际值、
以及 `PHLivePhoto.request` 的**每一次**回调及其 `degraded` 标志。

探针里几个不能省的细节，都已写死在代码里：

- `preferredAssetRepresentationMode = .current`。默认 `.automatic` 时系统可能替你把
  HEIC 转成 JPEG，那样测的就不是同一条链路。
- 两次 `loadFileRepresentation` **串行**。同一 itemProvider 的并发文件请求没有文档
  保证，且第二次的临时文件生命周期会和第一次的 closure 交错。
- 临时文件 URL 只在 closure 内有效，必须同步拷走。
- `resultHandler` 可能被调用多次（先 degraded 再完整）。拿到 degraded 就判成功是误判，
  所以只有「非 nil 且非 degraded」才算 `PAIRED`，超时 3s 记为 `TIMEOUT`。
- 回调所在线程本身是探针数据（文档没保证是主线程），一并打出来。

配对靠 HEIC 的 `kCGImagePropertyMakerAppleDictionary["17"]` 与 mov 的
`com.apple.quicktime.content.identifier` 相等。**这意味着 `original.heic` 和 mov
必须逐字节原样归档** —— 不能剥 metadata、不能重编码，否则
`PHLivePhoto.request(withResourceFileURLs:)` 返回 nil。剥 GPS 那类操作只能在
`display` / `thumb` 上做。

---

## 2. A 层 golden

### 层次划分

**A 层**（这里实现了）：输入是签进仓库的 64×48 RGBX raw buffer，**不经过 ImageIO**。
纯函数，断言精确相等，不受 ImageIO 缩放 kernel 的版本漂移影响。它锁的是分桶、
邻域 argmax、三档推导这段真正属于你的逻辑。

**B 层**（未实现，设计如下）：几张真实 HEIC，断言 ΔE00 容差。对 ImageIO 漂移容忍，
红了才是真信号。三条规则：

1. **baseline 必须在 sRGB 转换之后取。** 这样色域策略的任何变动（渲染意图换了、
   将来决定保留 P3）会在 B 层显红，而不是静默改变新导入照片的颜色。
2. **红了要分诊**：ImageIO kernel 漂移（重新 baseline）vs 色彩管线被人改了（回退）。
   两者现象一样，区分靠 git —— 所以 **B 层 baseline 的更新必须单独 commit 并附原因**。
3. **三档色分别报 ΔE00，不取平均。** 阈值不对称：

   | 档 | 阈值 | 理由 |
   |---|---|---|
   | midtone / highlight | ≤ 5 | 常规色块分辨阈值 |
   | **shadow** | **≤ 2** | ΔE00 在 L\* < 10–15 区间验证很差、系统性低估可感知度；而 hero 是大面积平滑渐变，渐变的 banding 阈值远低于 ΔE00 拟合所用的色块对比 |

   注意方向：相邻桶翻转在暗部的 ΔE00 数值其实**更小**（CIEDE2000 的 S_L 项在
   L̄≈6.5 时约 1.65，把 ΔL\*=3.6 压到 ΔE00≈2.2；中间调 128→136 反而是 2.9），
   因为 sRGB 的 gamma 编码本就让 8-bit 步长近似感知均匀。所以 shadow 的风险是
   **闸门放得太松**，不能因为「暗部数值大」给它更宽额度 —— 那正好放过唯一会被看见的一档。

### 目录

```
golden/
  specs/specs.json          ← 唯一真源。改这里，不要手改 .bin
  make_buffers.py           ← 生成器 + Python 参考实现（无第三方依赖）
  fixtures/
    palette_v2_<name>.bin              ← 64×48 RGBX，12288 B
    palette_v2_<name>.expected.json    ← 期望值 + sha256 + why
  PaletteGoldenTests.swift  ← XCTest + Swift 参考实现
```

```bash
python3 make_buffers.py            # 重新生成
python3 make_buffers.py --check    # CI：只校验 .bin 与 spec 一致
```

### 四份 fixture 各防什么

| fixture | plain argmax | 邻域 argmax | 防的是 |
|---|---|---|---|
| `dominant` | (24,15,7) | 同 | 健全性。**只有这个通过不能说明任何事** |
| `near_tie_distant` | (24,15,7) | 同 | 前两名计数只差 **2**，且两桶在颜色空间上相距很远。tie-break 被钉死 |
| `boundary_straddle` | (24,15,7) | 同 | 平坦色横跨桶边界，~50/50 落进相邻两桶。不论哪边赢结果都在一桶之内 |
| `spread_vs_concentrated` | **(5,9,22)** | **(24,15,7)** | **唯一真正检验邻域求和的样本** |

最后一个是重点：主色区被噪点摊在 6 个相邻桶上（各 340，邻域和 2040），次色区集中
在单桶（800）。普通 argmax 会选次色区 —— 这正是邻域求和要修的 bug。**如果这两者
在你的实现里给出相同答案，说明邻域求和没生效。** 前三个 fixture 都无法发现这一点。

### 两条已经写进代码的硬约束

**直方图必须是定长 `[Int32]`(32768)，不能是 Dictionary。** Swift 的 `Hasher` 默认
每进程随机播种，Dictionary 遍历顺序在不同进程间会变，于是 `histogram.max(by:)` 在
近似平局时给出不同答案 —— **同一张照片重新导入可能得到不同的 hero 色**。128KB 定长
数组顺带还更快。`near_tie_distant` 就是这个 bug 的探测器：用 Dictionary 时它会间歇性挂。
（JS 里整数键的对象遍历是升序，所以 web 原型没有这个问题 —— 这个 bug 只在原生侧出现，
且表现成「原生不稳定」而不是 tie-break 问题。）

**平局一律取线性桶索引最小者。** 实现方式是按索引序遍历 + 严格 `>`，不需要额外代码。

### 期望值怎么来的

由 `make_buffers.py` 里的 **Python 参考实现**产出，不是手算的。它和
`PaletteGoldenTests.swift` 里的 **Swift 参考实现**是两份独立移植，所以「两边一致」
有信息量：

- 一致 → 期望值可以冻结
- 不一致 → 两份里有一份错了，这正是要在导入真实记录之前找到的差异

接上生产实现后如果对不上，差异在生产实现那边。**不要改期望值绕过它。**

`test_goldenBaselinesAreHumanVerified` 会一直红到你把生产实现跑过一遍、逐字段对上、
把各 `.expected.json` 的 `human_verified` 改成 `true`。这是清单项，不是缺陷。

### 版本号在文件名里

`palette_v2_*`。改算法时新增 v3 spec，**v2 的 spec 和 fixture 保留不删** —— 记录里有
v2 的持久化调色板，golden 是「当年是怎么上色的」的唯一凭证。buffer 几何也跟着版本走
（v1 是 50×50 拉伸，v2 是 ImageIO 缩略图原生尺寸不拉伸）。

---

## 待定项

**三档色怎么从冠军桶推出来的？** 桶代表色 + 明度偏移，还是落入冠军桶的像素取均值？
`make_buffers.py` 的 `derive_tiers` 目前是占位实现（HSL 明度偏移），
`.expected.json` 里标成 `PLACEHOLDER-hsl-v0`，测试对三档色只做软校验并打警告。
翻原型代码确认后：替换 `derive_tiers` → 重跑 → 把 `tiers_derivation` 改成正式名字，
测试里的硬断言分支会自动接管。

分桶层的断言不受这个未知影响，现在就是有效的。

---

## 与之相关的两条实现约定（不在本目录代码里，但会被这里的假设牵连）

**一次 `CGImageSource`，两次 `CreateThumbnailAtIndex`。** 取色和 thumb 生成共用同一次
source 打开，但不能共用同一次 thumbnail 调用：

- 取色：`MaxPixelSize = 64` → 64×48，**直接分桶，不拉伸不裁切**。
  （拉伸到 64×64 当初只为对齐 web 的 `drawImage(…,64,64)`；web 取色一撤这个理由就没了。）
- thumb：要 512×512 中心裁切，得先让**短边** ≥ 512 →
  `MaxPixelSize = min(1024, ceil(512 * longEdge / shortEdge))`，再裁。
  4:3 → 683，16:9 → 911。cap 1024 覆盖到 2:1；更极端的比例（全景）接受短边不足 512，
  由 CSS 兜住，这类图在演出照里本来就少。

**LIVE 角标的状态在渲染时从文件实际存在派生，不能读导入时存的 bool。** Caches 驱逐、
换设备、用户关掉 Live 归档，三种情况都会留下一个长按没反应的角标 —— 而 bool 是同步
字段，它会在新设备上言之凿凿地说「有」。
