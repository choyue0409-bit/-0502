# 在场 · 照片导入与 hero 取色：实现交接

给接手实现的人/agent。**已决定的部分不要重开**，未决的三件在最后单列——不要自行假设。

---

## 0. 一句话架构

原生是取色的唯一实现；调色板在导入时算一次、持久化进记录、随记录同步、带算法版本号。
因此「web 与原生取色结果必须可比」这个约束**已作废**，随之作废的还有跨端 kernel 差异、
色域裁剪差异、以及围绕它们的整套容差验收。web 原型降级为设计期规格文档。

唯一存活的质量风险是**分桶近似平局**（算法自身性质，与跨端无关），用更大采样量 +
邻域 argmax + 确定性 tie-break 解决，用 golden 测试锁住。

---

## 0.5 状态图例（先读这一节，再读任何别的）

这份文档里的语句分四类。**混读它们是本文档最大的使用风险**——占位算法、未决的存储
策略和已定的产品规则长得一样，照着实现很容易顺手把范围扩大到没定案的部分。

| 标签 | 含义 | 实施者可以做什么 |
|---|---|---|
| 🟢 **产品规则** | 已由产品方定案 | 照做，不要改，不要「优化」 |
| 🔵 **技术方案** | 我提的建议，方向确定但细节可改 | 可以换更好的实现，但要说明 |
| 🟡 **未验证** | 需要实验才能确定的系统行为 | **先跑实验**，不要基于推测实现 |
| 🔴 **未决** | 需要产品方拍板 | **停下来问**，不要自行决定 |

### 分节索引

| 节 | 内容 | 状态 |
|---|---|---|
| 1 | 架构决定 | 🟢 除表内另标者 |
| 2 | 导入管线（PHPicker / ImageIO / 写文件） | 🔵 |
| 2 · ProRAW 走 `IfAbsent` | 内嵌 preview 是否真的返回 | 🟡 需实测 |
| 3 | 分桶 / 邻域 argmax / tie-break | 🔵 已有 golden 锁住 |
| 3 · highlight 改 P92 | 视觉变更，不是迁移 | 🔴 |
| 3.5 | Hero palette 写入规则、逐 case 表 | 🟢 |
| 3.5 · v1 快照迁移 | 做法确定，前置条件未确认 | 🔵 + 🔴（见下） |
| 3.6 | 视频不取色、抽帧两用途分离 | 🟢 |
| 3.6 · 视频存储量级 / 档位 | 一条 4K 抵几十张照片 | 🔴 |
| 4 | Live Photo 落地与播放 API | 🔵 |
| 4 · 免权限下能否拿到 mov、编辑过是否保配对、iCloud 未下载 | 探针的全部目的 | 🟡 **先跑探针** |
| 5 | 磁盘布局（`Media/<mediaId>/` 原子目录） | 🔵 |
| 5 · CloudKit schema 粒度 | 每媒体项一条 Record | 🔵 |
| 5 · original / mov 是否同步、归档档位 | 产品承诺的边界 | 🔴 **不要由代码作者决定** |
| 5 · sRGB vs P3 | 已收口为 sRGB | 🟢 |
| 6 | A 层 golden | 🔵 已实现 |
| 6 · B 层 | 只有设计，无 fixture | 🟡 只能在有设备和真实照片的机器上做 |
| 6 · 三档色推导 | `PLACEHOLDER-hsl-v0` | 🔴 **切换前必须解决** |
| 7 | 未决三件 | 🔴 |
| 8 | 陷阱清单 | 🔵 |

### 这份文档**不是**什么

- 不是完成的实现说明。当前 app 的 native 取色桥接、原生全屏查看器、Live Photo 播放、
  display 缓存、CloudKit 同步**全部是后续工作**，一行都还没写。
- `golden/` 只验证算法规则，**不是上传功能本身**，也不能整体复制进 app。
  唯一将来会进 app 的是 `PaletteReference` 那 ~60 行，而它接收的是已经降采样好的
  buffer，不含 ImageIO 解码、不写文件、不碰存储和 webview。
- `LivePhotoPairingProbe.swift` 是**调查工具**：确认不同来源能否配对。
  它不代表功能已支持，**也不代表必须马上申请完整相册权限**。

---

## 1. 已决定（不要重开）

| # | 决定 |
|---|---|
| 1 | 原生唯一取色实现。web 侧不再取色，由原生传三个 hex 过去 |
| 2 | 调色板作为记录字段**持久化**并作为 CKRecord 字段**同步**，附算法版本号。改算法不追溯性重上色 |
| 3 | 每张**照片**存自己的 palette（视频行为 null）。但它**不是 Hero 的输入**——见第 3.5 节，那里的规则优先 |
| 4 | 全屏单张查看器**整体原生化**（它同时要捏合、Live 播放、HEIC 解码） |
| 5 | Live Photo **只在全屏播**，网格与 hero 只显示静止帧 + LIVE 角标 |
| 6 | `display` 是**缓存不是数据**：放 `Caches/`，惰性生成，LRU 上限 |
| 7 | 全程 sRGB，**并写进设计说明当作主动的降饱和调色决策**，不是技术约束 |
| 8 | 无条件剥 HDR gain map（它会破坏「压低的暖纸 + 颗粒」的亮度关系） |
| 9 | 默认**不申请**完整照片库权限（走免权限 PHPicker），除第 7 节探针推翻它 |
| 10 | 三处长按阈值（480/420/500ms）统一为 **0.5s**。全屏内长按未被占用，「手势冲突」是伪冲突——那三处在三个不同界面 |

---

## 2. 导入管线（精确规格）

### PHPicker

```swift
var config = PHPickerConfiguration()          // 不传 photoLibrary: → 免权限模式
config.filter = .images
config.selectionLimit = 0
config.preferredAssetRepresentationMode = .current
```

`.current` 是**必须显式设的**。默认 `.automatic` 时系统可能替你把 HEIC 转成 JPEG，
那样整条「HEIC 解码」链路就没在测。`.current` 只保证不转码，**不保证未编辑**——
PHPicker 给的是编辑后渲染版，这是可接受的（用户在相册里看到的就是那张）。

`loadFileRepresentation` 给的 URL **只在 completion closure 内有效**，必须在 closure
返回前同步拷走。

### 一次 CGImageSource，两次 CreateThumbnailAtIndex

两条路径都是**短边约束**，共用一个 helper：

```swift
func maxPixelSize(shortEdge target: Int, longEdge: Int, shortEdge: Int, cap: Int?) -> Int {
    let v = Int(ceil(Double(target) * Double(longEdge) / Double(shortEdge)))
    return cap.map { min(v, $0) } ?? v
}
```

| | 短边目标 | cap | 4:3 结果 | 6:1 全景 | 后处理 |
|---|---|---|---|---|---|
| 取色 | 64 | 无 | 85×64 = 5440 px | 384×64 = 24576 px | **直接分桶，不拉伸不裁切** |
| thumb | 512 | 1024 | 683 → 裁 | 1024（短边不足，CSS 兜） | 中心裁 **512×512**，q0.78，~55KB |

**取色为什么按短边而不是长边**：按长边约束时采样量随比例变化（4:3 得 3072 px，
6:1 全景只剩 704 px），而分桶稀疏性是唯一存活风险，全景正好落在最稀的一端。
按短边约束让采样量**有下界（≥4096）**而不是有上界，代价为零（取色不在乎图有多宽，
所以这一路不需要 cap）。

**取色不要拉伸成正方形。** 那个拉伸当初只为对齐 web 的 `drawImage(…,64,64)`，
web 取色一撤理由就没了。多一次重采样，且若写成等比居中会引入零填充（见第 8 节）。

### ImageIO 选项

```
kCGImageSourceCreateThumbnailFromImageAlways: true    // DNG 例外，见下
kCGImageSourceThumbnailMaxPixelSize:          <上表>
kCGImageSourceCreateThumbnailWithTransform:   true    // EXIF 方向，竖拍必需
kCGImageSourceDecodeRequest: kCGImageSourceDecodeToSDR // iOS 17+，要版本保护
kCGImageSourceShouldCache:                    false
```

`DecodeToSDR` 在缩略图路径上**没有文档保证被遵守**。设它无害，但要用断言而不是信任：
拿一张确定带 gain map 的照片，比较缩略图像素与显式 HDR 解码的像素，把差异写成测试。

**ProRAW / DNG 单独处理**：改用 `kCGImageSourceCreateThumbnailFromImageIfAbsent`，
吃内嵌 JPEG preview。理由：`FromImageAlways` 会触发 RAW demosaic + baseline 渲染，
结果和 Photos.app 显示的、和用户导出的都不一样（偏冷偏平），而且慢（48MP 可到秒级）。
内嵌 preview 是 Apple 完整 pipeline 的产物，**更接近用户预期**——这里「更保真」和
「更符合预期」是相反的，选后者。（此路径需实测确认 ImageIO 对 DNG 确实返回内嵌 preview。）

### 位图上下文

显式 `CGColorSpace.sRGB` + `byteOrder32Big | noneSkipLast`。
用 `noneSkipLast` 而不是 `premultipliedLast`，杜绝 alpha 预乘污染 RGB。

### 写派生图

```swift
CGImageDestinationAddImage(dest, cgImage, props)      // ✅
CGImageDestinationAddImageFromSource(dest, src, i, p) // ❌ 绝对不要
```

`AddImageFromSource` 会把 gain map 作为 auxiliary image 一起写进 JPEG，WebKit 显示时
自动 HDR 渲染，hero 旁边就多一张亮度关系被抬高的照片。症状极隐蔽，容易误判成 CSS 问题。
写完用 `CGImageSourceCopyAuxiliaryDataInfoAtIndex` 断言输出里没有
`kCGImageAuxiliaryDataTypeHDRGainMap`。副作用：换成 `AddImage` 会丢全部 EXIF，
对 display/thumb 反而是好事（顺手剥 GPS）。

### 并发与内存

导入并发 **2–3**，每张包 `autoreleasepool`。12MP 的 RGBA 位图是 48MB，20 张并发解码
≈ 960MB 会 jetsam。始终走 `CGImageSourceCreateThumbnailAtIndex`，不要
`UIImage(contentsOfFile:)` + 重绘（后者把全分辨率位图搬进你的地址空间）。

**thumb 导入时预生成**（网格首屏依赖，惰性会 pop-in）；
**display 惰性生成**（一场 20 张用户只点开 2–3 张）。

---

## 3. 取色算法（精确规格）

```
5-bit 分桶：  v >> 3           ← 不是 round(v/8)
线性索引：    (r5 << 10) | (g5 << 5) | b5      范围 0..<32768
直方图：      [Int32](repeating: 0, count: 32768)   ← 定长数组
邻域求和：    3×3×3，边界钳位不环绕，中心限 count > 0
tie-break：   按索引序遍历 + 严格 >  ⇒ 平局取最小索引
```

**直方图必须是定长数组，绝对不能是 Dictionary。** Swift 的 `Hasher` 默认每进程随机
播种，Dictionary 遍历顺序在不同进程间会变，于是 `histogram.max(by:)` 在近似平局时
给出不同答案——**同一张照片重新导入可能得到不同的 hero 色**。128KB 定长数组顺带更快。
（JS 里整数键的对象遍历是升序，所以 web 原型没这个 bug；它只在原生侧出现，且表现成
「原生不稳定」而不是 tie-break 问题。）

**邻域中心限 count > 0**，否则可能返回图里根本不存在的颜色。

**为什么要邻域求和**：主色区常被自然噪点摊在多个相邻桶上，次色区却集中在单桶。
普通 argmax 会选次色区。具体例子见 `golden/fixtures/palette_v2_spread_vs_concentrated`：
主色 6 桶各 340（邻域和 2040）vs 次色单桶 800，普通 argmax 选 (5,9,22)，
邻域 argmax 选 (24,15,7)。

**highlight 档建议改为取亮度分位数（如 P92）** 而不是从冠军桶推——gain map 照片的
SDR base 高光被刻意压过，对混合素材更稳。

---

## 3.5 Hero palette 的写入规则（优先于其他一切描述）

**只有照片能取色。视频永远不产生 palette。** 因此规格里所有「首张 / 第一张」一律指
**第一张照片**，视频不计入这个计数。

数据模型——两者**没有依赖关系**：

```
Show.heroPalette                 三个 hex，渲染 hero 渐变的唯一来源
Show.heroPaletteAlgoVersion
Show.heroPaletteSourceMediaId?   可空，且允许悬空 ← 不要加外键约束 / 级联删除
Media.palette?                   每张照片自己的；视频为 null；纯信息，不是 Hero 的输入
```

`heroPalette` 的**唯一**写入时机：

> 该场的**照片数**（视频不计）从 0 变为 ≥1 的那一刻，取新增批次里排序最靠前的那张照片。

其余情况一律不写。逐 case 展开：

| 情形 | heroPalette |
|---|---|
| 空场 → 导入若干视频 | 不写，用默认调色板常量（见下） |
| 空场 → 一次选中 [视频, 照片A, 照片B] | 取**照片A**（第一张照片，不是第一个媒体项） |
| 只有视频的场 → 之后导入第一张照片 | **写**（照片数 0→1），默认色被真实色替换 |
| 已有照片的场 → 继续导入任何东西 | 不写 |
| 删除部分照片（含删掉当初的来源照片） | 不写，保留旧色 |
| 照片全删只剩视频 | 不写，保留旧色 |
| 全部删光 | 不写，保留旧色 |
| 全部删光 → 再导入第一张照片 | **写**（照片数 0→1） |

`SourceMediaId` 悬空是**特性不是 bug**：它记录来源却不产生依赖。

**只有视频的场需要一个明确定义的默认调色板常量**，不是「无」——hero 渐变总要渲染。
之后来了第一张照片会替换掉它，这是 Hero 在已有内容之后发生变化的唯一场景，
属于「默认色 → 真实色」的改善而非身份变更，但要作为明示决策而非意外。

### 现有记录的迁移（在切换到原生取色**之前**做）

> **这一步让「原生必须和 web 算得一样」这个要求整体消失。**
> 「和 web 逐位一致」与「不改变现有记录的颜色」是两个不同目标，后者才是要的，
> 而且便宜得多：每条记录只被一个产出者写一次，记录之间从不互相比较。
> 反过来，如果不做快照而去追 bit-exact parity，就回到了本项目一开始被否掉的
> 那条昂贵路线（跨引擎 kernel 差异、色域裁剪、桶稀疏性全部要处理）。

**前置条件已确认 🟢**：palette 是持久化的，不是渲染时算的。上传第一张照片时调用
`paletteFromMediaUrl(...)`，结果经 `saveShowRecord` 写入 `palette` + `paletteSource: 'photo'`，
详情页直接读 `show.palette`。所以：

- **冻结的是值，不是算法。** 现有记录已经持有旧算法的输出，打个标记就完成冻结，
  零重算、零视觉变化。**改动前那份算法代码可以直接删——你永远不需要再跑它。**
  需要长期保留的反而是改动后算法的 golden，因为那才是原生将来要复现的目标。
- 要冻结的不是「12 个配色」（那 12 个是**月份默认配色常量**，与取色无关），
  而是**每条记录自己的 `palette`**，可能条条不同。`paletteSource` 区分两者。

### 🔴 时间敏感：记录集可能已经混杂

web 取色算法已被改成短边采样 + 固定 5-bit 直方图 + 邻域投票（正好是本规格第 3 节
那三项硬化）。**如果这次改动已经上线**，那么部署前创建的记录持有旧输出、之后的持有
新输出，而两者没有任何标记区分。这条分界线只能靠「部署时间 + 记录创建时间」事后重建，
且只在部署时间还查得到的前提下。每过一天可恢复性就更差。

因此顺序是：**加字段 → 按分界打标 → 打标完成前不要再让未标记的记录继续产生。**

### 版本号标「产出者」，用字符串不用整数

```
paletteVersion: 'web-1' | 'web-2' | 'native-1'
```

整数 `2` 会暗示「web 的新算法」和「原生实现」等价。两者算法族相同但重采样器不同，
在没证明等价之前不该共用一个号。标产出者是诚实的，成本为零。

### 🟡 现状里唯一可能已经出错的地方

HEIC 导入时 `paletteFromMediaUrl` 拿到的 URL 指向什么？

- 指向**原生已生成的 JPEG** → web 拿到的已是 sRGB、EXIF 已应用，剩下的只是重采样器差异
- 直接指向**原始 HEIC** → 取决于该版 WebKit 对 HEIC 的支持。解不开则取色失败、
  静默回落到月份默认色，意味着**已经有记录本该是照片取色、实际却是月份默认色**。
  查 `paletteSource` 能定位是哪些。

这不是未来的风险，是现状里该先查的一件事。


现有记录没存过 palette，补算会改变老记录的 Hero 色，违反「票根视觉身份」。
所以先跑一次性脚本，**把当前 web 算出的颜色快照成 v1 palette 写进记录**。
之后老记录永久冻结在 v1，新记录走 v2，任何算法演进都不回溯。
这一步不改变任何显示结果，零风险，可与探针 / golden 并行，且它让后面每一步都可回退。

---

## 3.6 视频（规格空白，需单独定案）

原三问只覆盖照片 + Live Photo，视频是后加入链路的，以下是已定与待定的分界。

**已定**：视频不参与取色。见 3.5。

**抽帧的两个用途必须分开对待——同一个 API，一个必须做一个禁止做**：

| 用途 | 裁决 |
|---|---|
| 生成 thumb（网格要显示视频） | **必须做**，`AVAssetImageGenerator` |
| 取色 | **禁止**，视频不产生 palette |

不要因为「既然抽了帧，顺手取个色」把两者合并。

thumb 抽帧**不要取 t=0**：大量视频开头是黑场或淡入，会得到全黑缩略图。
取 t≈0.5s 或第一个 keyframe，并处理短于 0.5s 的视频（退回 t=0）。
`requestedTimeToleranceBefore/After` 设宽一点可以显著加快。

**待定**：

- PHPicker filter 要改成 `.any(of: [.images, .videos])`，`.current` 同样关键
  （避免 HEVC 被转码成 H.264）。
- **存储量级要重算。** 第 5 节的基准是 600 张 × ~2MB。一条 30s 1080p ≈ 50MB，
  4K ≈ 150MB；混进 10 条 4K 就 1.5GB，比整个 original 层还大。
  CloudKit 档位的算术必须重做，视频可能需要自己的档位。
- 三层派生模型对视频不成立：没有 `display.jpg`，全屏直接播原件。
- 全屏用 `AVPlayerViewController`。四种类型（HEIC / 普通图 / Live Photo / 视频）
  只有原生层能统一处理——这条加强了「全屏原生化」的决定。

---

## 4. Live Photo

### 取数据

两次 **串行** `loadFileRepresentation`：`public.heic` + `com.apple.quicktime-movie`。
不要并发——同一 itemProvider 的并发文件请求没有文档保证，且第二次的临时文件生命周期
会和第一次的 closure 交错。

（备选：`loadObject(ofClass: PHLivePhoto.self)` 免权限且能直接喂 `PHLivePhotoView`，
但拿不到文件落地，无法自己归档。）

### 播放

```swift
PHLivePhoto.request(withResourceFileURLs: [stillURL, movURL],
                    placeholderImage: nil, targetSize: .zero, contentMode: .aspectFit) { live, info in ... }
```
→ 喂 `PHLivePhotoView`。拿到系统原生的渐隐 / 静止帧到视频的无缝交接 / 音频淡入。
**不需要 remux 到 fMP4，不需要 `<video>`。**

两个必须处理的：

- **resultHandler 可能被调用多次**，先 degraded 再完整。
  只有 `live != nil && !degraded` 才算成功；检查 `PHLivePhotoInfoIsDegradedKey`。
- **配对靠两侧 content identifier 相等**：HEIC 的
  `kCGImagePropertyMakerAppleDictionary["17"]` == mov 的
  `com.apple.quicktime.content.identifier`。
  ⇒ **`original.heic` 和 mov 必须逐字节原样归档**：不剥 metadata、不重编码，
  否则 `request` 返回 nil。剥 GPS 只能在 display/thumb 上做。

### 交互

进入全屏**自动播一次** + 长按重播 + LIVE 角标（= Photos.app 行为，零学习成本）。
全屏内长按未被占用，所以不需要新阈值。

**LIVE 角标的状态必须在渲染时从文件实际存在派生，不能读导入时存的 bool。**
Caches 驱逐、换设备、用户关掉 Live 归档，三种情况都会留下一个长按没反应的角标——
而 bool 是同步字段，它会在新设备上言之凿凿地说「有」。

### 不要做的

原生视图覆盖在 WKWebView 上做 Live 播放，除全屏之外的任何位置。真要做的话正解是
把原生 view 加为 `webView.scrollView` 的 subview 用内容坐标定位（滚动自动跟随，
不要用 JS 上报 scroll 事件——惯性滚动期间事件被节流 + 跨进程 IPC 延迟会明显漂移）。
但它的硬约束（宿主元素不能在嵌套滚动容器 / `position: sticky` / 带 CSS transform 的
父级里；捏合缩放要重写一套同步；WebKit 自身的长按要压制）不值得为网格或 hero 付。
全屏原生化让这些问题全部消失。

---

## 5. 存储与同步

基准：30 场 × 20 张 = 600 张。**未计入视频**，见 3.6——视频会推翻这张表的量级。

### 磁盘布局：让「两份资源一起处理」成为目录的性质

Live Photo 是静态图 + MOV + 配对标识三者一体。「删除 / 恢复 / 备份时始终一起处理」
不该靠纪律，该靠布局让它结构上无法分开：

```
Media/<mediaId>/                  ← 删除 / 恢复 / 备份的最小单位是这个目录
    original.<真实扩展名>          ← 不要一律叫 .heic，见下
    live.mov                      ← 可选
    thumb.jpg
Trash/<mediaId>/                  ← 回收站 = 移动整个目录
Caches/display/<mediaId>.jpg      ← 单独放，因为它可丢弃
```

删除 = 移动整个 `<mediaId>/`。原子性来自布局，不是一条要有人记住的规则。

**原件命名不能一律 `.heic`**：用户会导入 JPEG / PNG / DNG / 编辑后的其他格式 / 视频。
存 `original.<ext>` + `uti` + `mimeType`。连带影响：PNG 截图没有 MakerApple 字典，
所以本节末尾那个「免权限指纹」的第一个字段会缺，得靠 captureDate + 像素尺寸兜。

### CloudKit schema（记录粒度：每个媒体项一条）

单条 CKRecord 的非 asset 字段总量上限 1MB。20 张 thumb × 55KB = 1.1MB 会撞上限，
所以 thumb **不能**都塞进同一条票根 Record：

```
Show          id, title, date,
              heroPalette, heroPaletteAlgoVersion, heroPaletteSourceMediaId?
Media         id, showId(ref), sortIndex, kind(photo|video|livePhoto),
              thumbData(~55KB), palette?, algoVersion,
              uti, mimeType, originalExt, pixelWidth/Height, captureDate,
              contentIdentifier?, hasLiveVideo(Bool)
MediaOriginal id, mediaId(ref), asset(CKAsset), liveVideoAsset(CKAsset?)
```

`hasLiveVideo` 作为**元数据**有用（新设备上还没拉 MediaOriginal 时要知道值不值得拉），
但 **LIVE 角标仍然只能读本地文件是否存在**，绝不能读这个字段——否则就把第 4 节警告过的
那个 bug 放回来了。两件事必须分开。

| 层 | 规格 | 600 张 | 性质 | 同步 |
|---|---|---|---|---|
| `original.heic` | 原样，不改一个字节 | 1.3GB（48MP HEIF Max 3.6GB） | 不可再生 | 是，可配置档位 |
| Live `mov` | 原样 | ~750MB（半数是 Live） | 不可再生 | **否**，明写成产品决策 |
| `display.jpg` | 2048 长边 q0.85 | LRU 上限钉死 | **缓存**，`Caches/` | 否 |
| `thumb.jpg` | 512×512 中心裁 q0.78 | 33MB | 派生 | 是（塞 CKRecord data field） |
| palette | 三个 hex + 算法版本号 | 几十 KB | **用户可见状态** | **是** |

几个容易搞错的点：

- **display 保 JPEG 的理由不是「WKWebView 解不了 HEIC」**（全屏原生化后这个约束消失），
  而是它一旦是 LRU 上限缓存，总量已被上限钉死，格式省 40% 不再买到任何东西——
  选型只剩首帧解码延迟和可预测性。
- **2048 只在实现了渐进替换的前提下才对**：捏合 >1.5× 时从 original 解全分辨率、
  后台替换（Photos.app 就这么做）。不做替换的话这一层该是 2796（iPhone 屏物理长边），
  否则每张全屏照片都是 0.73× 原生分辨率。原方案的 3024 是两头不靠：比全屏需要的多 8%，
  比 2× 捏合需要的 5592 差得远。
- **thumb 塞 CKRecord data field 而不是 CKAsset**：随 record fetch 一起到，
  新设备同步完 record 立刻有完整网格。若用 `NSPersistentCloudKitContainer`，
  Binary Data 属性要**关掉 "Allows External Storage"**，否则会被自动转成 CKAsset。
- **original 用独立 record type**。理由不是「CKAsset 会随 record 一起下载」
  （有 `desiredKeys` 可以排除），而是用 `NSPersistentCloudKitContainer` / `CKSyncEngine`
  时你控制不了 `desiredKeys`，拆实体是唯一不依赖调用点纪律的做法。
- **`display` 惰性重建依赖 original 在本地。** 如果 original 走 CloudKit 且本地被驱逐，
  离线时重建会失败。两个策略必须一起定。

### original 归档档位

唯一建议给用户的开关，且用**归档分辨率**表述而不是「是否同步」：
全分辨率（48MP 用户 3.6GB）/ 12MP 等效（~1.3GB）/ 仅本地。
三档都是「拥有字节」，只是拥有多少像素。这比「云端尽力而为」这种承诺缩水更好交流。

**不管落在哪档，这是产品承诺的边界，必须明确写下来，不能是 CloudKit 默认行为的残留物。**
（原则一致地适用会推出 original + mov + palette 都该同步 ≈ 2GB 起，不进 5GB 免费 iCloud 档。
这个冲突要被显式决定，不能默认掉。）

### 恢复线索（可选，不是存储替代）

`PHCloudIdentifier` 作为存储替代**已否决**（相册删了原片 → 记录永久断裂，
对一个存记忆的 app 不可接受）。作为**恢复线索**可以：CloudKit 里有原件时它闲置，
只在新设备缺原件时提示「可以从你的照片库找回 18 张」，找不回也只是回到本来就有的状态。

**但机制有个洞**：cloud identifier 要从 `PHAsset.localIdentifier` 换取，
而免权限 PHPicker 根本不给 localIdentifier——**导入时没权限就拿不到那个字符串**，
「把弹窗推迟到恢复时」和「导入时记下线索」不能同时成立。

替代机制保住全部想要的性质：导入时存一个**免权限指纹**——
`MakerApple["17"]` + EXIF `DateTimeOriginal`（含亚秒）+ 像素尺寸。
恢复时才申请权限，用指纹匹配。匹配是启发式的，失败模式良性。
边际成本接近零：那份 metadata 为了 Live Photo 配对本来就要读。

---

## 6. 测试

### A 层（已实现，见 `golden/`）

输入是签进仓库的 64×48 RGBX raw buffer，**不经过 ImageIO**。纯函数，断言精确相等，
不受 ImageIO 缩放 kernel 的版本漂移影响。

- `specs/specs.json` 是唯一真源；`make_buffers.py` 确定性重建 `.bin`（SplitMix64，无第三方依赖，
  CI 里不需要 Xcode），并自校验每份 fixture 真的构造出了它声称的情形。
- 期望值由 Python 参考实现产出，与测试文件里的 Swift 参考实现互为独立移植——所以
  「两边一致」有信息量，不是循环论证。
- 四份 fixture：`dominant`（仅健全性，单独通过说明不了任何事）、
  `near_tie_distant`（前两名差 2，钉住 tie-break，也是 Dictionary bug 的探测器）、
  `boundary_straddle`（平坦色横跨桶边界）、
  **`spread_vs_concentrated`（唯一真正检验邻域求和的样本；若你的实现里 plain 与
  neighborhood 给出相同答案，说明邻域求和没生效，前三份都发现不了）**。
- fixture 是 3072 px，**刻意低于生产采样下界 4096**：近似平局在采样量最小时最脆弱。

```bash
python3 make_buffers.py            # 重新生成
python3 make_buffers.py --check    # CI：校验 .bin 与 spec 一致
```

### B 层（未实现，设计如下）

几张真实 HEIC，断言 ΔE00。三条规则：

1. **baseline 在 sRGB 转换之后取**，这样色域策略的任何变动会显红而不是静默改色。
2. **红了要分诊**：ImageIO kernel 漂移（重新 baseline）vs 色彩管线被人改了（回退）。
   两者现象一样，区分靠 git ⇒ **baseline 更新必须单独 commit 并附原因**。
3. **三档色分别报 ΔE00，不取平均。** 阈值语义是**「容一次相邻桶翻转，不容两次」**：

   | 档 | 1 次翻转 | 2 次 | 阈值 |
   |---|---|---|---|
   | shadow (16→24→32) | 2.18 | 4.69 | ≤ 2.5 |
   | midtone (128→136→144) | 2.94 | 5.70 | ≤ 5 |
   | highlight (216→224→232) | 1.88 | ~3.8 | ≤ 3 |

   **不要硬编码这三个数**，在测试里从期望值现算
   `threshold = 1.5 × ΔE00(expected, expected 沿主导通道 +8)`。

   shadow 收紧的理由**不是**「暗部 ΔE00 数值大」（恰好相反：S_L 在 L̄≈6.5 时约 1.65，
   把 ΔL\*=3.6 压到 2.18；sRGB 的 gamma 编码本就让 8-bit 步长近似感知均匀，
   这正是 8 bit 够用的原因）。真实理由是 ① ΔE00 在 L\* < 10–15 验证很差、系统性低估；
   ② hero 是大面积色场，而 ΔE00 拟合语料是 ~2° 色块对，大面积分辨阈值更低。
   约 1.5–2 倍敏感度差 ⇒ 落 2.5 不落 2。**banding 不是这里的机制**——B 层比的是
   两版调色板的全局位移，不是图内空间不连续。

### 已作废的验收方案（不要重新引入）

原拟的「8 张真实照片两端跑同一算法，各通道 |Δ| ≤ 6 通过，7–12 不阻塞」：

- `≤6` 推不通：桶边界在 8 的整数倍上，值 7 和 9 只差 2 但跨桶，值 1 和 6 差 5 但同桶。
  「Δ ≤ 6」既不充分也不必要地对应「同桶」。
- 逐通道 |Δ| 是错的度量：暗部过严、中亮度饱和色过松，且误差分布是三峰
  （同桶 0–3 / 相邻桶翻转 ~8 视觉无害 / 不同色区夺冠 30–80），中间那档会被误判失败。
- 8 张测不出低概率翻转率。8 张只能当 smoke gate（判 8/8 且无单样本 ΔE00 > 10，
  它捕捉的是零填充、方向、色域、静默转码这类系统性破坏）。
- 「桶序前三名不同则不通过」过严：只用冠军桶时第 2、3 名的排名对输出无影响。

原生唯一实现之后，跨端对比整体不需要。若要跑语料，测的应该是**扰动稳定性**
（同图 ±1px 缩略图尺寸、不同 kernel、64 vs 100 短边，冠军桶翻转率是多少，
邻域求和能压到多少），这是个纯 Swift 单测。

---

## 7. 未决三件（需要人回答，不要自行假设）

1. **三档色怎么从冠军桶推出来的？** 桶代表色 + 明度偏移，还是落入冠军桶的像素取均值？
   翻 web 原型代码确认。当前 `derive_tiers` 是占位实现（HSL 明度偏移），
   `.expected.json` 标成 `PLACEHOLDER-hsl-v0`，测试对三档色只做软校验。
   确认后替换 → 重跑 → 改 `tiers_derivation` → 硬断言自动接管。
   **分桶层的断言不受此影响，现在就有效。**

2. **Live Photo 配对在哪一类来源上断？** 跑 `LivePhotoPairingProbe.swift`，
   五类样本（相机直出 / **在相册里编辑过** / 关掉 Live / AirDrop 或共享相册 / 静态对照）。
   看的是配对在哪类断，不是「能不能播」。这决定要不要申请完整照片库权限，
   而那个决定卡在其余工作前面。

3. **`original` 归档档位的默认值落在哪一档？** 见第 5 节。这是产品承诺的边界。

---

## 8. 陷阱清单（每条都会静默出错）

| 陷阱 | 后果 |
|---|---|
| `preferredAssetRepresentationMode` 不设 | 拿到 JPEG 转码版，测的不是 HEIC 链路 |
| 等比居中画进正方形 context | 零填充是 premultiplied 透明黑 = RGBA(0,0,0,0)，26% 像素落进 bucket (0,0,0) 并夺冠，**取色全线变黑** |
| `loadFileRepresentation` 的 URL 在 closure 外用 | 文件已被删除 |
| 两次 `loadFileRepresentation` 并发 | 临时文件生命周期交错，行为无文档保证 |
| 直方图用 Dictionary | 同一张照片重新导入得到不同 hero 色（Hasher 每进程随机播种） |
| `v >> 3` 写成 `round(v/8)` | 198 跑到桶 25 而不是 24 |
| `AddImageFromSource` 写 display.jpg | gain map 被带过去，WebKit 自动 HDR，hero 旁边亮度关系不对 |
| 剥 metadata 后归档 heic/mov | content identifier 丢失，`PHLivePhoto.request` 返回 nil |
| LIVE 角标读同步来的 bool | 新设备上角标在但长按没反应 |
| 20 张并发全分辨率解码 | ~960MB 峰值，jetsam |
| `createImageBitmap` 不传 `imageOrientation: 'from-image'` | 竖拍方向错（旧规范默认 `'none'`；`<img>` 标签则默认应用 EXIF） |
| web canvas 单步 80× 缩小 | Skia 极端降采样滤波质量低、aliasing 明显（若仍需 web 侧取色，设 `imageSmoothingQuality='high'` 或逐次折半） |

---

## 9. 执行顺序

1. **定第 1 节的架构决定**（纯决定，无需测量；它一落地，第 6 节「已作废」那一整块就掉出关键路径）
2. **算法硬化**：短边 64 采样 + 3×3×3 邻域 argmax + highlight 改亮度分位数 —— **趁还没有真实记录**
3. **跑探针** → 决定权限走向
4. **全屏原生化** + display 降为 `Caches` 按需缓存
5. **存储承诺落笔** + CloudKit 分层
6. 确认三档色推导 → golden 软断言转硬
