#!/usr/bin/env python3
"""
A 层 golden fixture 生成器。

规则：specs/specs.json 是唯一真源；.bin 和 .expected.json 都是它的确定性产物。
不要手改 .bin，也不要手算期望值 —— 改描述、重跑、人工核验一次、冻结。

这里附带一份 v2 取色算法的**参考实现**（Python），用来产出 .expected.json。
它和 Swift 生产实现是两份独立实现，所以「两边一致」是有信息量的信号：
    一致  → 期望值可以冻结
    不一致 → 两份里有一份是错的，这正是你想在导入真实记录之前找到的差异

用法：
    python3 make_buffers.py                  # 生成到 fixtures/
    python3 make_buffers.py --check          # 只校验现有 fixtures 与 spec 是否一致（CI 用）

无第三方依赖，任何 Python 3.9+ 都能跑，不需要 Xcode。
"""

from __future__ import annotations

import argparse
import colorsys
import json
import pathlib
import sys

HERE = pathlib.Path(__file__).parent
SPEC_PATH = HERE / "specs" / "specs.json"
OUT_DIR = HERE / "fixtures"

MASK64 = (1 << 64) - 1
BUCKET_BITS = 5
BUCKET_SIDE = 1 << BUCKET_BITS          # 32
HIST_SIZE = BUCKET_SIDE ** 3            # 32768


# ─────────────────────────── 确定性 PRNG ───────────────────────────
# 不用 random 模块：Mersenne Twister 的跨版本行为没有保证，而 fixture 必须
# 十年后还能逐字节重建。SplitMix64 五行写完，Swift 侧也能一比一照抄。

class SplitMix64:
    def __init__(self, seed: int) -> None:
        self.s = seed & MASK64

    def next_u64(self) -> int:
        self.s = (self.s + 0x9E3779B97F4A7C15) & MASK64
        z = self.s
        z = ((z ^ (z >> 30)) * 0xBF58476D1CE4E5B9) & MASK64
        z = ((z ^ (z >> 27)) * 0x94D049BB133111EB) & MASK64
        return z ^ (z >> 31)

    def below(self, n: int) -> int:
        # 有可忽略的模偏（n << 2^64）。fixture 不需要统计质量，只需要可复现。
        return self.next_u64() % n


def shuffle_in_place(items: list, rng: SplitMix64) -> None:
    for i in range(len(items) - 1, 0, -1):
        j = rng.below(i + 1)
        items[i], items[j] = items[j], items[i]


# ─────────────────────────── 桶工具 ───────────────────────────

def bucket5(rgb: tuple[int, int, int]) -> tuple[int, int, int]:
    return (rgb[0] >> 3, rgb[1] >> 3, rgb[2] >> 3)


def bucket_index(b5: tuple[int, int, int]) -> int:
    return (b5[0] << (2 * BUCKET_BITS)) | (b5[1] << BUCKET_BITS) | b5[2]


def index_to_bucket5(idx: int) -> tuple[int, int, int]:
    return (idx >> (2 * BUCKET_BITS)) & 31, (idx >> BUCKET_BITS) & 31, idx & 31


def bucket_center(b5: tuple[int, int, int]) -> tuple[int, int, int]:
    return ((b5[0] << 3) | 4, (b5[1] << 3) | 4, (b5[2] << 3) | 4)


# ────────────────── v2 参考实现（与 Swift 侧必须逐位一致） ──────────────────

def histogram(buf: bytes, bpp: int) -> list[int]:
    hist = [0] * HIST_SIZE
    for off in range(0, len(buf), bpp):
        idx = ((buf[off] >> 3) << 10) | ((buf[off + 1] >> 3) << 5) | (buf[off + 2] >> 3)
        hist[idx] += 1
    return hist


def plain_argmax(hist: list[int]) -> int:
    """计数最高的桶。相等取索引最小 —— 必须按索引序遍历、用严格 >。"""
    best, best_count = -1, -1
    for idx in range(HIST_SIZE):
        c = hist[idx]
        if c > best_count:
            best, best_count = idx, c
    return best


def neighborhood_sums(hist: list[int]) -> dict[int, int]:
    """只有 count > 0 的桶才能当中心，否则可能返回图里不存在的颜色。"""
    sums: dict[int, int] = {}
    occupied = [i for i in range(HIST_SIZE) if hist[i] > 0]
    for idx in occupied:
        r, g, b = index_to_bucket5(idx)
        total = 0
        for dr in (-1, 0, 1):
            rr = r + dr
            if not 0 <= rr < BUCKET_SIDE:
                continue
            for dg in (-1, 0, 1):
                gg = g + dg
                if not 0 <= gg < BUCKET_SIDE:
                    continue
                for db in (-1, 0, 1):
                    bb = b + db
                    if not 0 <= bb < BUCKET_SIDE:
                        continue
                    total += hist[(rr << 10) | (gg << 5) | bb]
        sums[idx] = total
    return sums


def neighborhood_argmax(hist: list[int]) -> int:
    sums = neighborhood_sums(hist)
    best, best_sum = -1, -1
    for idx in sorted(sums):                      # 索引序 → tie-break 取最小
        if sums[idx] > best_sum:
            best, best_sum = idx, sums[idx]
    return best


# ─────────── 三档色推导：占位实现，等原型代码确认后替换 ───────────
# 未决问题：三档色是从桶索引确定性推导（→ Δ ∈ {0} ∪ 8的倍数），
# 还是把落入冠军桶的像素取均值再推（→ Δ 连续）。
# 这里先按「桶代表色 + HSL 明度偏移」实现，并在输出里标成 PLACEHOLDER，
# 这样一旦和 Swift 侧不一致，责任立刻可归因，不会被误读成分桶逻辑的差异。
TIERS_DERIVATION = "PLACEHOLDER-hsl-v0"


def derive_tiers(b5: tuple[int, int, int]) -> dict[str, list[int]]:
    mid = bucket_center(b5)
    h, l, s = colorsys.rgb_to_hls(*[c / 255 for c in mid])

    def to_rgb(lightness: float) -> list[int]:
        r, g, b = colorsys.hls_to_rgb(h, max(0.0, min(1.0, lightness)), s)
        return [round(r * 255), round(g * 255), round(b * 255)]

    return {
        "midtone": list(mid),
        "highlight": to_rgb(l + (1.0 - l) * 0.35),
        "shadow": to_rgb(l * 0.55),
    }


def hexstr(rgb: list[int] | tuple[int, ...]) -> str:
    return "#%02X%02X%02X" % tuple(rgb)


# ─────────────────────────── buffer 构造 ───────────────────────────

def forbidden_indices(region_b5: list[tuple[int, int, int]]) -> set[int]:
    """所有 region 桶的 ±1 立方体。噪声不许落进来，否则会扰动邻域和。"""
    out: set[int] = set()
    for (r, g, b) in region_b5:
        for dr in (-1, 0, 1):
            for dg in (-1, 0, 1):
                for db in (-1, 0, 1):
                    rr, gg, bb = r + dr, g + dg, b + db
                    if 0 <= rr < BUCKET_SIDE and 0 <= gg < BUCKET_SIDE and 0 <= bb < BUCKET_SIDE:
                        out.add((rr << 10) | (gg << 5) | bb)
    return out


def build_fixture(fx: dict, buf_cfg: dict) -> tuple[bytes, dict]:
    w, h, bpp = buf_cfg["width"], buf_cfg["height"], buf_cfg["bytes_per_pixel"]
    total_px = w * h
    rng = SplitMix64(fx["seed"])

    region_b5 = [bucket5(tuple(r["rgb"])) for r in fx["regions"]]
    banned = forbidden_indices(region_b5)

    pixels: list[tuple[int, int, int]] = []

    # region 像素：数量精确，并在桶内抖动低 3 位。
    # 抖动是有意的：它能抓住把 v>>3 写成 round(v/8) 的实现（198 会跑到桶 25）。
    for region in fx["regions"]:
        b5 = bucket5(tuple(region["rgb"]))
        base = (b5[0] << 3, b5[1] << 3, b5[2] << 3)
        for _ in range(region["count"]):
            pixels.append((
                base[0] | rng.below(8),
                base[1] | rng.below(8),
                base[2] | rng.below(8),
            ))

    # 噪声：均匀撒在 region 桶 ±1 之外
    noise_count = fx["noise"]["count"]
    placed = 0
    while placed < noise_count:
        idx = rng.below(HIST_SIZE)
        if idx in banned:
            continue
        r5, g5, b5n = index_to_bucket5(idx)
        pixels.append((
            (r5 << 3) | rng.below(8),
            (g5 << 3) | rng.below(8),
            (b5n << 3) | rng.below(8),
        ))
        placed += 1

    if len(pixels) != total_px:
        raise SystemExit(
            f"[{fx['name']}] 像素数不匹配：spec 合计 {len(pixels)}，buffer 需要 {total_px}"
        )

    # 确定性打乱：当前算法与像素顺序无关（邻域求和在颜色空间做），
    # 打乱只是让 fixture 不呈条带状。Swift 测试里有一条顺序无关性断言在守这个性质。
    shuffle_in_place(pixels, rng)

    buf = bytearray(total_px * bpp)
    for i, (r, g, b) in enumerate(pixels):
        o = i * bpp
        buf[o] = r
        buf[o + 1] = g
        buf[o + 2] = b
        if bpp == 4:
            buf[o + 3] = 255          # 实现必须忽略这一字节
    return bytes(buf), {"noise_placed": placed}


def analyse(buf: bytes, bpp: int) -> dict:
    hist = histogram(buf, bpp)
    sums = neighborhood_sums(hist)
    plain = plain_argmax(hist)
    nbhd = neighborhood_argmax(hist)

    occupied = sorted(
        ((i, hist[i]) for i in range(HIST_SIZE) if hist[i] > 0),
        key=lambda t: (-t[1], t[0]),
    )
    top = [
        {
            "bucket5": list(index_to_bucket5(i)),
            "bucket_index": i,
            "count": c,
            "neighborhood_sum": sums[i],
            "center_hex": hexstr(bucket_center(index_to_bucket5(i))),
        }
        for i, c in occupied[:5]
    ]

    winner_b5 = index_to_bucket5(nbhd)
    tiers = derive_tiers(winner_b5)
    margin = occupied[0][1] - occupied[1][1] if len(occupied) > 1 else None

    return {
        "occupied_buckets": len(occupied),
        "top_buckets_by_count": top,
        "plain_argmax": {
            "bucket5": list(index_to_bucket5(plain)),
            "bucket_index": plain,
            "center_hex": hexstr(bucket_center(index_to_bucket5(plain))),
        },
        "neighborhood_argmax": {
            "bucket5": list(winner_b5),
            "bucket_index": nbhd,
            "neighborhood_sum": sums[nbhd],
        },
        "plain_equals_neighborhood": plain == nbhd,
        "top_two_count_margin": margin,
        "tiers_derivation": TIERS_DERIVATION,
        "palette": {
            k: {"rgb": v, "hex": hexstr(v)} for k, v in tiers.items()
        },
    }


def check_asserts(name: str, asserts: dict, result: dict) -> list[str]:
    """spec 里的 asserts 是 fixture 的自校验：fixture 必须真的构造出它声称的情形。"""
    fails = []
    if "plain_equals_neighborhood" in asserts:
        want = asserts["plain_equals_neighborhood"]
        got = result["plain_equals_neighborhood"]
        if got != want:
            fails.append(f"plain_equals_neighborhood 期望 {want}，实际 {got}")
    if "winner_bucket5" in asserts:
        want = asserts["winner_bucket5"]
        got = result["neighborhood_argmax"]["bucket5"]
        if got != want:
            fails.append(f"冠军桶期望 {want}，实际 {got}")
    if "plain_winner_bucket5" in asserts:
        want = asserts["plain_winner_bucket5"]
        got = result["plain_argmax"]["bucket5"]
        if got != want:
            fails.append(f"plain argmax 期望 {want}，实际 {got}")
    if "runner_up_margin_at_most" in asserts:
        want = asserts["runner_up_margin_at_most"]
        got = result["top_two_count_margin"]
        if got is None or got > want:
            fails.append(f"前两名计数差期望 ≤{want}，实际 {got}")
    if "winner_within_one_bucket_of" in asserts:
        want = asserts["winner_within_one_bucket_of"]
        got = result["neighborhood_argmax"]["bucket5"]
        if any(abs(a - b) > 1 for a, b in zip(got, want)):
            fails.append(f"冠军桶 {got} 不在 {want} 的 ±1 之内")
    return fails


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--check", action="store_true",
                    help="不写文件，只校验现有 fixtures 与 spec 一致（CI 用）")
    args = ap.parse_args()

    spec = json.loads(SPEC_PATH.read_text())
    buf_cfg = spec["buffer"]
    version = spec["algorithm_version"]
    OUT_DIR.mkdir(parents=True, exist_ok=True)

    all_fails: list[str] = []
    for fx in spec["fixtures"]:
        stem = f"palette_v{version}_{fx['name']}"
        buf, _ = build_fixture(fx, buf_cfg)
        result = analyse(buf, buf_cfg["bytes_per_pixel"])

        fails = check_asserts(fx["name"], fx.get("asserts", {}), result)
        for f in fails:
            all_fails.append(f"[{fx['name']}] {f}")

        expected = {
            "fixture": fx["name"],
            "why": fx["why"],
            "algorithm_version": version,
            "buffer": {k: buf_cfg[k] for k in ("width", "height", "bytes_per_pixel")},
            "buffer_sha256": __import__("hashlib").sha256(buf).hexdigest(),
            "generated_from": "specs/specs.json + make_buffers.py 参考实现",
            "human_verified": False,
            "_freeze_note": (
                "把 Swift 实现跑一遍这份 .bin，逐字段对上之后再把 human_verified 改成 true。"
                "对不上说明两份实现有一份错了 —— 那就是你要找的东西，不要改期望值绕过它。"
            ),
            "result": result,
        }

        bin_path = OUT_DIR / f"{stem}.bin"
        exp_path = OUT_DIR / f"{stem}.expected.json"

        if args.check:
            if not bin_path.exists() or bin_path.read_bytes() != buf:
                all_fails.append(f"[{fx['name']}] {bin_path.name} 与 spec 不一致（需重新生成）")
            else:
                print(f"✓ {bin_path.name} 与 spec 一致")
        else:
            bin_path.write_bytes(buf)
            exp_path.write_text(json.dumps(expected, indent=2, ensure_ascii=False) + "\n")
            w = result["neighborhood_argmax"]["bucket5"]
            p = result["plain_argmax"]["bucket5"]
            flag = "" if result["plain_equals_neighborhood"] else "  ← 邻域求和改变了答案"
            print(f"写出 {bin_path.name} ({len(buf)} B)  plain={p}  nbhd={w}{flag}")

    if all_fails:
        print("\n✗ 自校验失败：", file=sys.stderr)
        for f in all_fails:
            print("   " + f, file=sys.stderr)
        return 1
    print("\n全部 fixture 自校验通过。")
    return 0


if __name__ == "__main__":
    sys.exit(main())
