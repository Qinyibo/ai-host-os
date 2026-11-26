//! ai-desktop —— 「真桌面」本体
//!
//! 为什么需要它：桌面以前是一个**全屏 Chromium toplevel**，在 sway 眼里和普通应用窗口平级，
//! 所以一开应用就被挤成一条、没有标题栏。真桌面必须分层：
//!
//!   ① 背景层（本程序）：wlr-layer-shell 的 `background` 层，`exclusive_zone = -1` 不占空间、
//!      永远在应用窗口之下 —— 壁纸 + 桌面图标 + 双击启动应用
//!   ② 应用窗口：sway 平铺/浮动在背景层之上，`default_border normal` 给它们标题栏
//!   ③ 面板层：那个 Chromium shell 页改成**浮动窗口**（底部「AI 胶囊」），压在应用之上
//!
//! 纯 CPU 绘制：tiny-skia 画到 wl_shm 缓冲，文字用 fontdue + 镜像里的 OPPO Sans（真 TTF，
//! 覆盖所需汉字，见 tools/qemu-ci/_cmap.py 的校验），不依赖 GPU / GTK / Qt。
//!
//! 数据全部真读：/api/apps（真扫 .desktop）、/api/icon（真图标文件）、POST /api/launch（白名单启动）。

use std::collections::HashMap;
use std::io::{Read, Write};
use std::net::TcpStream;
use std::os::fd::AsFd;
use std::time::{Duration, Instant};

use ab_glyph::{Font as _, FontRef, PxScale, ScaleFont};
use tiny_skia::{
    Color, FillRule, GradientStop, LinearGradient, Paint, PathBuilder, Pixmap, PixmapPaint, Rect,
    SpreadMode, Transform,
};

use wayland_client::protocol::{wl_buffer, wl_compositor, wl_pointer, wl_seat, wl_shm, wl_shm_pool, wl_surface};
use wayland_client::{Connection, Dispatch, QueueHandle, WEnum};
use wayland_protocols_wlr::layer_shell::v1::client::{zwlr_layer_shell_v1, zwlr_layer_surface_v1};

/// 默认字体：Noto Sans SC 子集（3.1MB）。
/// 不能用 OPPO Sans 那个 22.7MB 全量 TTF：字形解析会把它顶到 159MB RSS，
/// 而桌面背景层的预算是 <30MB（4GB 机）。子集的覆盖由 tools/qemu-ci/_cmap.py 校验过
/// （文/件/终/端/未/安/装/浏/览/器…全在，GB2312+ASCII）。
const FONT_PATH: &str = "/usr/share/fonts/opentype/noto-sc/NotoSansSC-Regular-subset.otf";
const MAX_BUFFERS: usize = 2;

// ---------------------------------------------------------------- 应用清单

#[derive(Clone, Debug)]
struct App {
    id: String,
    name: String,
}

/// 桌面 6 个槽位，挑选规则与 os-image/ui/app.js 的 DESK_SLOTS 一致，
/// 免得起「起点菜单」和「桌面图标」两套说法。
const SLOTS: &[(&str, &[&str])] = &[
    ("文件", &["文件", "Files", "Nautilus", "Thunar", "PCManFM", "pcmanfm"]),
    ("浏览器", &["浏览器", "Chromium", "Firefox", "Web"]),
    ("ArtCraft", &["ArtCraft", "artcraft"]),
    ("终端", &["终端", "Terminal", "foot", "Konsole", "XTerm"]),
    ("设置", &["设置", "Settings", "控制面板", "配置", "configtool", "Preferences"]),
    ("快照", &["快照", "Snapshot", "Timeshift"]),
];

fn pick_apps(apps: &[App]) -> Vec<(String, Option<usize>)> {
    SLOTS
        .iter()
        .filter_map(|(label, keys)| {
            let mut hit = None;
            'outer: for k in keys.iter() {
                let kl = k.to_lowercase();
                for (i, a) in apps.iter().enumerate() {
                    if a.name.to_lowercase().contains(&kl) || a.id.to_lowercase().contains(&kl) {
                        hit = Some(i);
                        break 'outer;
                    }
                }
            }
            // 没装的不上桌面：桌面上不放「未安装」的半成品（要装什么看开始菜单的占位分组）。
            // 2026-11-26 Chief 定：桌面就剩装好的那几个，干净比凑数重要。
            hit.map(|i| (label.to_string(), Some(i)))
        })
        .collect()
}

// ---------------------------------------------------------------- 极简 HTTP（只连 127.0.0.1）

fn http(port: u16, method: &str, path: &str, token: &str, body: Option<&str>) -> Option<Vec<u8>> {
    let mut s = TcpStream::connect(("127.0.0.1", port)).ok()?;
    s.set_read_timeout(Some(Duration::from_secs(5))).ok()?;
    s.set_write_timeout(Some(Duration::from_secs(5))).ok()?;
    let body = body.unwrap_or("");
    let req = format!(
        "{method} {path} HTTP/1.1\r\nHost: 127.0.0.1\r\nX-Ai-Token: {token}\r\nConnection: close\r\nContent-Type: application/json\r\nContent-Length: {}\r\n\r\n{body}",
        body.len()
    );
    s.write_all(req.as_bytes()).ok()?;
    let mut raw = Vec::new();
    s.read_to_end(&mut raw).ok()?;
    let pos = raw.windows(4).position(|w| w == b"\r\n\r\n")?;
    let head = String::from_utf8_lossy(&raw[..pos]);
    if !head.starts_with("HTTP/1.1 200") && !head.starts_with("HTTP/1.0 200") {
        return None;
    }
    Some(raw[pos + 4..].to_vec())
}

fn read_trim(path: &str) -> Option<String> {
    std::fs::read_to_string(path).ok().map(|s| s.trim().to_string())
}

fn fetch_apps(port: u16, token: &str) -> Vec<App> {
    let Some(body) = http(port, "GET", "/api/apps", token, None) else {
        return Vec::new();
    };
    let v: serde_json::Value = match serde_json::from_slice(&body) {
        Ok(v) => v,
        Err(_) => return Vec::new(),
    };
    v["apps"]
        .as_array()
        .map(|arr| {
            arr.iter()
                .filter_map(|a| {
                    Some(App {
                        id: a["id"].as_str()?.to_string(),
                        name: a["name"].as_str()?.to_string(),
                    })
                })
                .collect()
        })
        .unwrap_or_default()
}

fn launch(port: u16, token: &str, id: &str) -> bool {
    let body = format!("{{\"id\":\"{}\"}}", urlish(id));
    http(port, "POST", "/api/launch", token, Some(&body)).is_some()
}

fn urlish(s: &str) -> String {
    let mut out = String::new();
    for b in s.bytes() {
        match b {
            b'A'..=b'Z' | b'a'..=b'z' | b'0'..=b'9' | b'-' | b'_' | b'.' | b'~' => out.push(b as char),
            _ => out.push_str(&format!("%{b:02X}")),
        }
    }
    out
}

/// /api/icon → 真图标 PNG → tiny-skia 解码 → 双线性缩放到 64×64（预乘 RGBA）
fn fetch_icon(port: u16, token: &str, id: &str) -> Option<Pixmap> {
    let body = http(port, "GET", &format!("/api/icon?id={}", urlish(id)), token, None)?;
    let src = Pixmap::decode_png(&body).ok()?;
    Some(scale_to(&src, 64, 64))
}

fn scale_to(src: &Pixmap, dw: u32, dh: u32) -> Pixmap {
    let mut dst = Pixmap::new(dw, dh).unwrap();
    let (sw, sh) = (src.width() as f32, src.height() as f32);
    let sd = src.data();
    let dd = dst.data_mut();
    for y in 0..dh {
        let sy = ((y as f32 + 0.5) * sh / dh as f32 - 0.5).max(0.0);
        let y0 = sy.floor() as u32;
        let y1 = (y0 + 1).min(src.height().saturating_sub(1));
        let fy = sy - y0 as f32;
        for x in 0..dw {
            let sx = ((x as f32 + 0.5) * sw / dw as f32 - 0.5).max(0.0);
            let x0 = sx.floor() as u32;
            let x1 = (x0 + 1).min(src.width().saturating_sub(1));
            let fx = sx - x0 as f32;
            let idx = |px: u32, py: u32| ((py * src.width() + px) * 4) as usize;
            let di = ((y * dw + x) * 4) as usize;
            for k in 0..4 {
                let p00 = sd[idx(x0, y0) + k] as f32;
                let p10 = sd[idx(x1, y0) + k] as f32;
                let p01 = sd[idx(x0, y1) + k] as f32;
                let p11 = sd[idx(x1, y1) + k] as f32;
                let top = p00 * (1.0 - fx) + p10 * fx;
                let bot = p01 * (1.0 - fx) + p11 * fx;
                dd[di + k] = (top * (1.0 - fy) + bot * fy).round() as u8;
            }
        }
    }
    dst
}

// ---------------------------------------------------------------- 绘制

const PAPER_TOP: (u8, u8, u8) = (245, 243, 234);
const PAPER_BOTTOM: (u8, u8, u8) = (231, 226, 211);
const INK: (u8, u8, u8) = (36, 36, 38);
const MUTED: (u8, u8, u8) = (150, 146, 138);
const SELECT_BG: (u8, u8, u8, u8) = (222, 216, 200, 205);

struct Grid {
    x0: f32,
    y0: f32,
    cell_w: f32,
    cell_h: f32,
    cols: usize,
}

impl Grid {
    fn new() -> Self {
        // 单列竖排：桌面图标只占左侧 x=34–152，而 AI 面板展开时占 x=190–1090，
        // 两列布局会让右列图标被面板压住（实测「桌面图标仍可见 5/6」是半遮着数的）。
        // 单列后图标永远完整可见，判据也不再依赖「被盖住多少还算可见」。
        Grid { x0: 34.0, y0: 48.0, cell_w: 118.0, cell_h: 126.0, cols: 1 }
    }
    fn cell(&self, i: usize) -> (f32, f32) {
        let cx = (i % self.cols) as f32;
        let cy = (i / self.cols) as f32;
        (self.x0 + cx * self.cell_w, self.y0 + cy * self.cell_h)
    }
    fn hit(&self, x: f64, y: f64, n: usize) -> Option<usize> {
        for i in 0..n {
            let (cx, cy) = self.cell(i);
            if x >= cx as f64
                && x <= (cx + self.cell_w - 8.0) as f64
                && y >= cy as f64
                && y <= (cy + self.cell_h - 8.0) as f64
            {
                return Some(i);
            }
        }
        None
    }
}

struct TextEngine {
    font: FontRef<'static>,
    data: &'static [u8],
    advances: HashMap<(char, u32), f32>,
}

impl TextEngine {
    fn new() -> Option<Self> {
        // ab_glyph 是「按需读表」，不像 fontdue 一开始就把整张字形表摊开：
        // 同样 3.1MB 的字体，RSS 从 67MB 降到 ~10MB。
        // 用 Box::leak 拿 'static 数据，进程活多久它活多久（只有一两份，可接受）。
        let path = std::env::var("AID_FONT").unwrap_or_else(|_| FONT_PATH.to_string());
        let data: &'static [u8] = Box::leak(std::fs::read(&path).ok()?.into_boxed_slice());
        eprintln!("ai-desktop: 字体 {} {}KB，读入后 RSS {}MB", path, data.len() / 1024, rss_kb() / 1024);
        let font = FontRef::try_from_slice(data).ok()?;
        eprintln!("ai-desktop: 解析后 RSS {}MB", rss_kb() / 1024);
        Some(TextEngine { font, data, advances: HashMap::new() })
    }

    fn advance(&mut self, ch: char, size: u32) -> f32 {
        if let Some(a) = self.advances.get(&(ch, size)) {
            return *a;
        }
        let sf = self.font.as_scaled(PxScale::from(size as f32));
        let gid = self.font.glyph_id(ch);
        let a = sf.h_advance(gid);
        self.advances.insert((ch, size), a);
        a
    }

    /// 在 (x, baseline_y) 处画一行文本；超过 max_w 就截断
    fn draw(&mut self, pm: &mut Pixmap, text: &str, x: f32, baseline_y: f32, max_w: f32, size: u32, rgb: (u8, u8, u8)) {
        let scale = PxScale::from(size as f32);
        let mut pen = x;
        for ch in text.chars() {
            let adv = self.advance(ch, size);
            if pen + adv > x + max_w {
                break;
            }
            let gid = self.font.glyph_id(ch);
            let glyph = gid.with_scale_and_position(scale, ab_glyph::point(pen, baseline_y));
            if let Some(outlined) = self.font.outline_glyph(glyph) {
                let bounds = outlined.px_bounds();
                outlined.draw(|gx, gy, cov| {
                    if cov > 0.003 {
                        let px = bounds.min.x as i32 + gx as i32;
                        let py = bounds.min.y as i32 + gy as i32;
                        blend(pm, px, py, rgb, (cov * 255.0) as u32);
                    }
                });
            }
            pen += adv;
        }
    }

    fn width(&mut self, text: &str, size: u32) -> f32 {
        text.chars().map(|c| self.advance(c, size)).sum()
    }
}

fn blend(pm: &mut Pixmap, x: i32, y: i32, rgb: (u8, u8, u8), cov: u32) {
    let (w, h) = (pm.width() as i32, pm.height() as i32);
    if x < 0 || y < 0 || x >= w || y >= h || cov == 0 {
        return;
    }
    let idx = ((y * w + x) * 4) as usize;
    let d = pm.data_mut();
    let inv = 255 - cov;
    let s = [rgb.0 as u32, rgb.1 as u32, rgb.2 as u32];
    for k in 0..3 {
        let dst = d[idx + k] as u32;
        d[idx + k] = ((s[k] * cov + dst * inv) / 255) as u8;
    }
    let da = d[idx + 3] as u32;
    d[idx + 3] = ((255 * cov + da * inv) / 255) as u8;
}

fn round_rect(pm: &mut Pixmap, x: f32, y: f32, w: f32, h: f32, r: f32, rgba: (u8, u8, u8, u8)) {
    if w <= 0.0 || h <= 0.0 {
        return;
    }
    let r = r.min(w / 2.0).min(h / 2.0);
    let mut pb = PathBuilder::new();
    pb.move_to(x + r, y);
    pb.line_to(x + w - r, y);
    pb.quad_to(x + w, y, x + w, y + r);
    pb.line_to(x + w, y + h - r);
    pb.quad_to(x + w, y + h, x + w - r, y + h);
    pb.line_to(x + r, y + h);
    pb.quad_to(x, y + h, x, y + h - r);
    pb.line_to(x, y + r);
    pb.quad_to(x, y, x + r, y);
    pb.close();
    let Some(path) = pb.finish() else { return };
    let mut paint = Paint::default();
    paint.set_color(Color::from_rgba8(rgba.0, rgba.1, rgba.2, rgba.3));
    pm.fill_path(&path, &paint, FillRule::Winding, Transform::identity(), None);
}

struct Desktop {
    apps: Vec<App>,
    slots: Vec<(String, Option<usize>)>,
    icons: Vec<Option<Pixmap>>,
    selected: Option<usize>,
    grid: Grid,
}

impl Desktop {
    fn render(&self, w: u32, h: u32, text: &mut TextEngine) -> Option<Pixmap> {
        let mut pm = Pixmap::new(w, h)?;
        let shader = LinearGradient::new(
            tiny_skia::Point::from_xy(0.0, 0.0),
            tiny_skia::Point::from_xy(w as f32 * 0.85, h as f32 * 1.1),
            vec![
                GradientStop::new(0.0, Color::from_rgba8(PAPER_TOP.0, PAPER_TOP.1, PAPER_TOP.2, 255)),
                GradientStop::new(1.0, Color::from_rgba8(PAPER_BOTTOM.0, PAPER_BOTTOM.1, PAPER_BOTTOM.2, 255)),
            ],
            SpreadMode::Pad,
            Transform::identity(),
        )?;
        let mut paint = Paint::default();
        paint.shader = shader;
        pm.fill_rect(Rect::from_xywh(0.0, 0.0, w as f32, h as f32)?, &paint, Transform::identity(), None);

        for (i, (label, _hit)) in self.slots.iter().enumerate() {
            let (cx, cy) = self.grid.cell(i);
            if self.selected == Some(i) {
                round_rect(&mut pm, cx - 4.0, cy - 4.0, self.grid.cell_w - 10.0, self.grid.cell_h - 18.0, 16.0, SELECT_BG);
            }
            round_rect(&mut pm, cx + 20.0, cy + 4.0, 64.0, 64.0, 14.0, (255, 255, 255, 232));
            if let Some(Some(icon)) = self.icons.get(i) {
                pm.draw_pixmap(
                    cx as i32 + 20,
                    cy as i32 + 4,
                    icon.as_ref(),
                    &PixmapPaint::default(),
                    Transform::identity(),
                    None,
                );
            } else {
                let initial: String = label.chars().take(1).collect();
                text.draw(&mut pm, &initial, cx + 44.0, cy + 52.0, 40.0, 26, INK);
            }
            let tw = text.width(label, 13);
            let tx = (cx + 52.0 - tw / 2.0).max(cx + 2.0);
            text.draw(&mut pm, label, tx, cy + 88.0, self.grid.cell_w - 12.0, 13, INK);
            // 不再画「未安装」小字：没装的应用根本不在 self.slots 里（真的没装就没有这个图标）
        }
        Some(pm)
    }
}

// ---------------------------------------------------------------- Wayland 状态机

struct Buf {
    buffer: wl_buffer::WlBuffer,
    mmap: memmap2::MmapMut,
    _file: std::fs::File,
    busy: bool,
}

struct State {
    qh: QueueHandle<State>,
    shm: wl_shm::WlShm,
    surface: wl_surface::WlSurface,
    layer: zwlr_layer_surface_v1::ZwlrLayerSurfaceV1,
    buffers: Vec<Buf>,
    width: u32,
    height: u32,
    dirty: bool,
    configured: bool,
    pointer: Option<wl_pointer::WlPointer>,
    pointer_at: (f64, f64),
    last_click: Option<(Instant, usize)>,
    desktop: Desktop,
    text: TextEngine,
    port: u16,
    token: String,
    exit: bool,
    shm_seq: u32,
    draws: u32,
}

impl State {
    fn draw(&mut self) {
        if !self.configured || self.width == 0 || self.height == 0 {
            return;
        }
        let Some(pm) = self.desktop.render(self.width, self.height, &mut self.text) else { return };
        let stride = (self.width * 4) as i32;
        let size = (stride * self.height as i32) as usize;

        let idx = match self.buffers.iter().position(|b| !b.busy) {
            Some(i) => i,
            None => {
                if self.buffers.len() >= MAX_BUFFERS {
                    return; // 等 Release 再画，别无限分配
                }
                if self.new_buf(size as u64, stride).is_none() {
                    return;
                }
                self.buffers.len() - 1
            }
        };
        {
            let b = &mut self.buffers[idx];
            b.mmap[..size].copy_from_slice(&pm.data()[..size]);
            self.surface.attach(Some(&b.buffer), 0, 0);
        }
        self.surface.damage_buffer(0, 0, self.width as i32, self.height as i32);
        self.surface.commit();
        self.buffers[idx].busy = true;
        self.dirty = false;
        self.draws += 1;
    }

    fn new_buf(&mut self, size: u64, stride: i32) -> Option<()> {
        self.shm_seq += 1;
        // /dev/shm 是 tmpfs，够 wl_shm 用；命名带 pid+序号，映射后立刻 unlink，不留文件
        let path = format!("/dev/shm/ai-desktop-{}-{}.buf", std::process::id(), self.shm_seq);
        let file = std::fs::OpenOptions::new().read(true).write(true).create_new(true).open(&path).ok()?;
        let _ = std::fs::remove_file(&path);
        file.set_len(size).ok()?;
        let mmap = unsafe { memmap2::MmapMut::map_mut(&file).ok()? };
        let pool = self.shm.create_pool(file.as_fd(), size as i32, &self.qh, ());
        let buffer = pool.create_buffer(0, self.width as i32, self.height as i32, stride, wl_shm::Format::Abgr8888, &self.qh, ());
        pool.destroy();
        self.buffers.push(Buf { buffer, mmap, _file: file, busy: false });
        Some(())
    }
}

impl Dispatch<wayland_client::protocol::wl_registry::WlRegistry, wayland_client::globals::GlobalListContents> for State {
    fn event(
        _: &mut Self,
        _: &wayland_client::protocol::wl_registry::WlRegistry,
        _: wayland_client::protocol::wl_registry::Event,
        _: &wayland_client::globals::GlobalListContents,
        _: &Connection,
        _: &QueueHandle<Self>,
    ) {
    }
}

impl Dispatch<wl_compositor::WlCompositor, ()> for State {
    fn event(_: &mut Self, _: &wl_compositor::WlCompositor, _: wl_compositor::Event, _: &(), _: &Connection, _: &QueueHandle<Self>) {}
}

impl Dispatch<wl_surface::WlSurface, ()> for State {
    fn event(_: &mut Self, _: &wl_surface::WlSurface, _: wl_surface::Event, _: &(), _: &Connection, _: &QueueHandle<Self>) {}
}

impl Dispatch<wl_shm::WlShm, ()> for State {
    fn event(_: &mut Self, _: &wl_shm::WlShm, _: wl_shm::Event, _: &(), _: &Connection, _: &QueueHandle<Self>) {}
}

impl Dispatch<wl_shm_pool::WlShmPool, ()> for State {
    fn event(_: &mut Self, _: &wl_shm_pool::WlShmPool, _: wl_shm_pool::Event, _: &(), _: &Connection, _: &QueueHandle<Self>) {}
}

impl Dispatch<wl_buffer::WlBuffer, ()> for State {
    fn event(state: &mut Self, buf: &wl_buffer::WlBuffer, event: wl_buffer::Event, _: &(), _: &Connection, _: &QueueHandle<Self>) {
        if let wl_buffer::Event::Release = event {
            for b in state.buffers.iter_mut() {
                if &b.buffer == buf {
                    b.busy = false;
                }
            }
            if state.dirty {
                state.draw();
            }
        }
    }
}

impl Dispatch<wl_seat::WlSeat, ()> for State {
    fn event(state: &mut Self, seat: &wl_seat::WlSeat, event: wl_seat::Event, _: &(), _: &Connection, qh: &QueueHandle<Self>) {
        if let wl_seat::Event::Capabilities { capabilities: WEnum::Value(caps) } = event {
            eprintln!("ai-desktop: seat capabilities {:?}", caps);
            if caps.contains(wl_seat::Capability::Pointer) && state.pointer.is_none() {
                state.pointer = Some(seat.get_pointer(qh, ()));
                eprintln!("ai-desktop: pointer 已创建");
            }
        }
    }
}

impl Dispatch<wl_pointer::WlPointer, ()> for State {
    fn event(state: &mut Self, _: &wl_pointer::WlPointer, event: wl_pointer::Event, _: &(), _: &Connection, _: &QueueHandle<Self>) {
        match event {
            wl_pointer::Event::Enter { surface_x, surface_y, .. } => {
                state.pointer_at = (surface_x, surface_y);
                eprintln!("ai-desktop: pointer enter {:?}", state.pointer_at);
            }
            wl_pointer::Event::Motion { surface_x, surface_y, .. } => {
                state.pointer_at = (surface_x, surface_y);
            }            wl_pointer::Event::Button { button, state: WEnum::Value(btn), .. } => {
                eprintln!("ai-desktop: pointer button {button} {:?} at {:?}", btn, state.pointer_at);
                if btn == wl_pointer::ButtonState::Pressed && button == 0x110 {
                    if let Some(idx) = state.desktop.grid.hit(state.pointer_at.0, state.pointer_at.1, state.desktop.slots.len()) {
                        let now = Instant::now();
                        let dbl = matches!(state.last_click, Some((t, i)) if i == idx && now.duration_since(t) < Duration::from_millis(700));
                        state.desktop.selected = Some(idx);
                        state.draw();
                        if dbl {
                            state.last_click = None;
                            if let Some(Some(app_i)) = state.desktop.slots.get(idx).map(|s| s.1) {
                                let id = state.desktop.apps[app_i].id.clone();
                                if !launch(state.port, &state.token, &id) {
                                    eprintln!("ai-desktop: 启动失败 {id}");
                                } else {
                                    eprintln!("ai-desktop: 启动 {id}");
                                }
                            }
                        } else {
                            state.last_click = Some((now, idx));
                        }
                    } else {
                        state.desktop.selected = None;
                        state.draw();
                    }
                }
            }
            _ => {}
        }
    }
}

impl Dispatch<zwlr_layer_shell_v1::ZwlrLayerShellV1, ()> for State {
    fn event(_: &mut Self, _: &zwlr_layer_shell_v1::ZwlrLayerShellV1, _: zwlr_layer_shell_v1::Event, _: &(), _: &Connection, _: &QueueHandle<Self>) {}
}

impl Dispatch<zwlr_layer_surface_v1::ZwlrLayerSurfaceV1, ()> for State {
    fn event(state: &mut Self, layer: &zwlr_layer_surface_v1::ZwlrLayerSurfaceV1, event: zwlr_layer_surface_v1::Event, _: &(), _: &Connection, _: &QueueHandle<Self>) {
        match event {
            zwlr_layer_surface_v1::Event::Configure { serial, width, height } => {
                layer.ack_configure(serial);
                state.width = width.max(1);
                state.height = height.max(1);
                state.configured = true;
                state.dirty = true;
                // 关键：Configure 到了就立刻画一次。不要依赖定时器——
                // 之前用 calloop 定时器 + blocking_dispatch，没有 wayland 事件时定时器永远轮不到，
                // 结果「自己以为画了」，屏幕上其实一直是合成器的底色。
                state.draw();
            }
            zwlr_layer_surface_v1::Event::Closed => state.exit = true,
            _ => {}
        }
    }
}

// ---------------------------------------------------------------- main

fn rss_kb() -> u64 {
    std::fs::read_to_string("/proc/self/status")
        .ok()
        .and_then(|s| {
            s.lines()
                .find(|l| l.starts_with("VmRSS:"))
                .and_then(|l| l.split_whitespace().nth(1).and_then(|v| v.parse().ok()))
        })
        .unwrap_or(0)
}

fn main() {
    let t0 = Instant::now();
    let port: u16 = read_trim("/run/ai-host/ui.port").and_then(|s| s.parse().ok()).unwrap_or(0);
    if port == 0 {
        eprintln!("ai-desktop: 没有 /run/ai-host/ui.port");
        std::process::exit(1);
    }
    let token = read_trim("/run/ai-host/ui.token").unwrap_or_default();

    let mut apps = Vec::new();
    for _ in 0..120 {
        apps = fetch_apps(port, &token);
        if !apps.is_empty() {
            break;
        }
        std::thread::sleep(Duration::from_millis(500));
    }
    if apps.is_empty() {
        eprintln!("ai-desktop: /api/apps 为空，只画壁纸");
    }
    let slots = pick_apps(&apps);
    let icons: Vec<Option<Pixmap>> = slots
        .iter()
        .map(|(_, hit)| match hit {
            Some(i) => fetch_icon(port, &token, &apps[*i].id),
            None => None,
        })
        .collect();

    let text = match TextEngine::new() {
        Some(t) => t,
        None => {
            eprintln!("ai-desktop: 字体加载失败 {FONT_PATH}");
            std::process::exit(1);
        }
    };
    eprintln!("ai-desktop: 字体加载后 RSS {}MB", rss_kb() / 1024);
    eprintln!(
        "ai-desktop: 启动耗时 {}ms，初始化后 RSS {}MB（图标 {} 个已取）",
        t0.elapsed().as_millis(),
        rss_kb() / 1024,
        icons.iter().filter(|i| i.is_some()).count()
    );

    let conn = match Connection::connect_to_env() {
        Ok(c) => c,
        Err(e) => {
            eprintln!("ai-desktop: 连不上 Wayland: {e}");
            std::process::exit(1);
        }
    };
    let (globals, mut queue) = match wayland_client::globals::registry_queue_init::<State>(&conn) {
        Ok(v) => v,
        Err(e) => {
            eprintln!("ai-desktop: registry 失败: {e}");
            std::process::exit(1);
        }
    };
    let qh = queue.handle();
    let _compositor = globals.bind::<wl_compositor::WlCompositor, _, _>(&qh, 1..=4, ()).unwrap();
    let shm = globals.bind::<wl_shm::WlShm, _, _>(&qh, 1..=1, ()).unwrap();
    let layer_shell = match globals.bind::<zwlr_layer_shell_v1::ZwlrLayerShellV1, _, _>(&qh, 1..=4, ()) {
        Ok(l) => l,
        Err(e) => {
            eprintln!("ai-desktop: 合成器没有 wlr-layer-shell: {e}");
            std::process::exit(1);
        }
    };
    // 指针只能在 wl_seat.capabilities 事件里声明「本 seat 有 pointer」之后再取，
    // 提前 get_pointer 会被合成器判协议错误（踩过：wl_seat.get_pointer called when no pointer capability）
    let _seat = globals.bind::<wl_seat::WlSeat, _, _>(&qh, 1..=7, ()).ok();

    let surface = _compositor.create_surface(&qh, ());
    let layer = layer_shell.get_layer_surface(
        &surface,
        None,
        zwlr_layer_shell_v1::Layer::Background,
        "ai-desktop".to_string(),
        &qh,
        (),
    );
    layer.set_anchor(
        zwlr_layer_surface_v1::Anchor::Top
            | zwlr_layer_surface_v1::Anchor::Bottom
            | zwlr_layer_surface_v1::Anchor::Left
            | zwlr_layer_surface_v1::Anchor::Right,
    );
    layer.set_exclusive_zone(-1);
    layer.set_size(0, 0);
    layer.set_keyboard_interactivity(zwlr_layer_surface_v1::KeyboardInteractivity::None);
    surface.commit();

    let mut state = State {
        qh: qh.clone(),
        shm,
        surface,
        layer,
        buffers: Vec::new(),
        width: 0,
        height: 0,
        dirty: false,
        configured: false,
        pointer: None,
        pointer_at: (0.0, 0.0),
        last_click: None,
        desktop: Desktop { apps, slots, icons, selected: None, grid: Grid::new() },
        text,
        port,
        token,
        exit: false,
        shm_seq: 0,
        draws: 0,
    };

    loop {
        if let Err(e) = queue.blocking_dispatch(&mut state) {
            eprintln!("ai-desktop: dispatch 结束: {e:?}");
            break;
        }
        if state.exit {
            break;
        }
    }
    eprintln!("ai-desktop: 退出（draws={}）", state.draws);
    let _ = state.layer.destroy();
}
