//! ai-cursord —— 液态指针 3a（cursor pass 几何 + 命中一致性自测）
//!
//! 设计红线（docs/specs/LIQUID-CURSOR.md）：
//!   - 视觉效果是「事后绘制」，**命中永远用原生坐标**；
//!   - Precise 态（光标形态命中 / 用户静默）：形变与吸附参数必须全为 0；
//!   - 速度 > 1500px/s：只保留轻微拉伸（防晕）。
//!
//! 本程序 = 几何 + 状态机 + `--cursor-test`（1000 次命中一致性，一次不一致 exit 1）。
//! 真正的 GPU 绘制留到合成器阶段；这里只保证「命中不漂移」这条 DoD。

use std::process::ExitCode;

const APPROACH_PX: f64 = 24.0;
const APPROACH_SPEED: f64 = 300.0;
const DENSE_BOX_PX: f64 = 24.0;
const DENSE_GAP_PX: f64 = 8.0;
const FAST_SPEED: f64 = 1500.0;

/// 精确模式触发的光标形态（wp_cursor_shape_v1）
const PRECISE_SHAPES: [&str; 9] = [
    "text", "ew-resize", "ns-resize", "nwse-resize", "nesw-resize", "grab", "grabbing",
    "crosshair", "move",
];

#[derive(Clone, Copy, Debug, PartialEq)]
pub enum State {
    Free,
    Approach,
    Wrap,
    Dense,
    Precise,
}

#[derive(Clone, Copy, Debug)]
pub struct Rect {
    pub x: f64,
    pub y: f64,
    pub w: f64,
    pub h: f64,
}

impl Rect {
    fn contains(&self, x: f64, y: f64) -> bool {
        x >= self.x && x <= self.x + self.w && y >= self.y && y <= self.y + self.h
    }
    fn center(&self) -> (f64, f64) {
        (self.x + self.w / 2.0, self.y + self.h / 2.0)
    }
}

#[derive(Clone, Debug)]
pub struct PassParams {
    /// 形变系数（0 = 不形变；Procecise 时必须 0）
    pub stretch: f64,
    /// 吸附/包裹（0 = 关闭）
    pub snap: f64,
    /// 光点（0 = 关闭）
    pub dot: f64,
}

impl PassParams {
    fn zero() -> Self {
        Self { stretch: 0.0, snap: 0.0, dot: 0.0 }
    }
    fn is_zero(&self) -> bool {
        self.stretch == 0.0 && self.snap == 0.0 && self.dot == 0.0
    }
}

/// 命中永远是原生坐标：selector 只影响视觉，不参与命中
pub fn hit_object(px: f64, py: f64, targets: &[Rect]) -> Option<usize> {
    targets.iter().position(|r| r.contains(px, py))
}

/// cursor pass：输入指针位置/速度、目标几何、光标形态、静默标志 → 状态 + 视觉参数
pub fn cursor_pass(
    px: f64,
    py: f64,
    vx: f64,
    vy: f64,
    targets: &[Rect],
    shape: &str,
    quiet: bool,
) -> (State, PassParams, Option<usize>) {
    let hit = hit_object(px, py, targets);
    let speed = (vx * vx + vy * vy).sqrt();

    // 1) Precise：形态命中或用户静默 → 全部归零
    if quiet || PRECISE_SHAPES.contains(&shape) {
        return (State::Precise, PassParams::zero(), hit);
    }

    // 2) Wrap：指针已进入某个目标
    if let Some(i) = hit {
        return (State::Wrap, PassParams { stretch: 0.0, snap: 1.0, dot: 0.0 }, Some(i));
    }

    // 3) 先找最近目标（用于 Approach / Dense 判定；只看指针附近的）
    let mut near: Option<(f64, usize)> = None;
    for (i, r) in targets.iter().enumerate() {
        let (cx, cy) = r.center();
        let d = ((px - cx).powi(2) + (py - cy).powi(2)).sqrt();
        if d < APPROACH_PX && near.map(|(nd, _)| d < nd).unwrap_or(true) {
            near = Some((d, i));
        }
    }

    // 4) Dense：最近目标过小，或附近两个目标过近（不看屏幕远端的小按钮）
    if let Some((_, i)) = near {
        let r = &targets[i];
        let small = r.w < DENSE_BOX_PX || r.h < DENSE_BOX_PX;
        let crowded = targets.iter().any(|o| {
            if std::ptr::eq(o, r) { return false; }
            let (ax, ay) = r.center();
            let (bx, by) = o.center();
            ((ax - bx).powi(2) + (ay - by).powi(2)).sqrt() < DENSE_GAP_PX
        });
        if small || crowded {
            return (State::Dense, PassParams { stretch: 0.0, snap: 0.0, dot: 1.0 }, None);
        }
    }

    // 5) Approach：距离 < 24px 且速度 < 300px/s
    if let Some((d, i)) = near {
        if speed < APPROACH_SPEED {
            let stretch = (1.0 - d / APPROACH_PX).clamp(0.0, 1.0) * 0.35;
            return (State::Approach, PassParams { stretch, snap: 0.0, dot: 0.0 }, Some(i));
        }
    }

    // 5) Free（高速只保留轻微拉伸）
    let stretch = if speed > FAST_SPEED { 0.05 } else { 0.0 };
    (State::Free, PassParams { stretch, snap: 0.0, dot: 0.0 }, None)
}

/// 20×20 按钮网格（间距 12px），用于 --cursor-test
fn grid() -> Vec<Rect> {
    let mut v = Vec::new();
    for gy in 0..20 {
        for gx in 0..20 {
            v.push(Rect { x: (gx * 32) as f64, y: (gy * 32) as f64, w: 20.0, h: 20.0 });
        }
    }
    v
}

/// 简易确定性 PRNG（xorshift64*），保证测试可复现
struct Rng(u64);
impl Rng {
    fn next_u64(&mut self) -> u64 {
        let mut x = self.0;
        x ^= x >> 12;
        x ^= x << 25;
        x ^= x >> 27;
        self.0 = x;
        x.wrapping_mul(0x2545_F491_4F6C_DD1D)
    }
    fn f64(&mut self) -> f64 {
        (self.next_u64() >> 11) as f64 / (1u64 << 53) as f64
    }
    fn range(&mut self, a: f64, b: f64) -> f64 {
        a + (b - a) * self.f64()
    }
}

/// --cursor-test：1000 次「高亮对象 == 实际命中对象」一致性
fn cursor_test(iterations: usize) -> ExitCode {
    let targets = grid();
    let mut rng = Rng(0xA1B2_C3D4_E5F6_0789);
    let shapes = ["default", "text", "ew-resize", "grab", "crosshair"];
    let mut mismatches = 0usize;
    let mut precise_checked = 0usize;
    let mut stats = [0usize; 5]; // Free/Approach/Wrap/Dense/Precise

    for i in 0..iterations {
        // 一半在网格内随机点，一半在按钮附近（制造 Approach/Wrap）
        let px = if i % 2 == 0 {
            rng.range(0.0, 640.0)
        } else {
            let t = &targets[(rng.next_u64() as usize) % targets.len()];
            t.x + rng.range(-30.0, 50.0)
        };
        let py = if i % 2 == 0 {
            rng.range(0.0, 640.0)
        } else {
            let t = &targets[(rng.next_u64() as usize) % targets.len()];
            t.y + rng.range(-30.0, 50.0)
        };
        let speed = rng.range(0.0, 2000.0);
        let ang = rng.range(0.0, std::f64::consts::TAU);
        let (vx, vy) = (speed * ang.cos(), speed * ang.sin());
        let shape = shapes[(rng.next_u64() as usize) % shapes.len()];
        let quiet = rng.f64() < 0.1;

        let (state, params, highlighted) = cursor_pass(px, py, vx, vy, &targets, shape, quiet);
        // 命中永远用原生坐标重算，不看高亮结果
        let actual = hit_object(px, py, &targets);

        // 一致性：高亮对象必须等于实际命中；且视觉参数绝不改变命中
        if highlighted != actual {
            mismatches += 1;
            eprintln!(
                "MISMATCH #{i}: pos=({px:.1},{py:.1}) state={state:?} highlighted={highlighted:?} actual={actual:?}"
            );
        }
        if matches!(state, State::Precise) {
            precise_checked += 1;
            if !params.is_zero() {
                mismatches += 1;
                eprintln!("PRECISE_PARAMS_NOT_ZERO #{i}: {params:?}");
            }
        }
        stats[match state {
            State::Free => 0,
            State::Approach => 1,
            State::Wrap => 2,
            State::Dense => 3,
            State::Precise => 4,
        }] += 1;
    }

    println!(
        "cursor-test: iterations={iterations} mismatches={mismatches} precise_checked={precise_checked}"
    );
    println!(
        "states: free={} approach={} wrap={} dense={} precise={}",
        stats[0], stats[1], stats[2], stats[3], stats[4]
    );
    if mismatches == 0 {
        println!("CURSOR_TEST=PASS");
        ExitCode::SUCCESS
    } else {
        println!("CURSOR_TEST=FAIL");
        ExitCode::FAILURE
    }
}

fn main() -> ExitCode {
    let args: Vec<String> = std::env::args().collect();
    if args.iter().any(|a| a == "--cursor-test") {
        let n = args
            .iter()
            .position(|a| a == "--iterations")
            .and_then(|i| args.get(i + 1))
            .and_then(|v| v.parse::<usize>().ok())
            .unwrap_or(1000);
        return cursor_test(n);
    }
    eprintln!("ai-cursord: 3a 几何/自测进程");
    eprintln!("用法: ai-cursord --cursor-test [--iterations 1000]");
    eprintln!("（绘制层在合成器阶段接入；本进程只负责命中一致性与 Precise 回退）");
    ExitCode::SUCCESS
}
