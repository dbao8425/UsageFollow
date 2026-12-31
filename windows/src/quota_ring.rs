//! Two concentric quota rings (inner = 5 hours, outer = week) drawn to an in-memory PNG.
//! WinUI's own `ProgressRing` has a single value and always uses the accent color.

use std::cell::RefCell;
use std::collections::HashMap;
use std::io::Write;
use std::sync::Arc;

use flate2::{write::ZlibEncoder, Compression, Crc};

use crate::tile_grid::TileId;

pub type Rgb = (u8, u8, u8);

/// Pixels per DIP, enough for 300% display scaling.
const SCALE: f64 = 3.0;

/// (5-hour tone, weekly tone), the same palette as on macOS.
pub fn palette(id: TileId) -> (Rgb, Rgb) {
    match id {
        TileId::Claude => ((255, 173, 115), (217, 82, 36)),
        TileId::Antigravity => ((153, 184, 255), (97, 87, 219)),
        TileId::Gemini => ((128, 209, 255), (36, 112, 224)),
        TileId::AiStudio => ((112, 230, 179), (20, 138, 199)),
        TileId::ChatGpt => ((122, 230, 194), (15, 143, 107)),
        TileId::Perplexity => ((117, 224, 230), (20, 138, 148)),
        TileId::Grok => ((169, 173, 186), (107, 115, 138)),
        TileId::Poe => ((173, 158, 255), (92, 71, 214)),
        TileId::DeepSeek => ((133, 179, 255), (46, 97, 230)),
        TileId::Qwen => ((168, 148, 255), (92, 66, 219)),
        TileId::Activity => ((128, 128, 128), (128, 128, 128)),
    }
}

/// The provider's tone, replaced by amber from 80% and red from 95%.
pub fn tone(id: TileId, percent: f64, is_long_window: bool) -> Rgb {
    let (short, long) = palette(id);
    match (percent, is_long_window) {
        (p, true) if p >= 95.0 => (219, 31, 41),
        (p, false) if p >= 95.0 => (255, 115, 115),
        (p, true) if p >= 80.0 => (230, 107, 15),
        (p, false) if p >= 80.0 => (255, 189, 87),
        (_, true) => long,
        (_, false) => short,
    }
}

type CacheKey = (TileId, Option<u8>, Option<u8>, u32);

thread_local! {
    static CACHE: RefCell<HashMap<CacheKey, Arc<[u8]>>> = RefCell::new(HashMap::new());
}

pub fn ring_png(id: TileId, inner: Option<f64>, outer: Option<f64>, size: f64) -> Arc<[u8]> {
    let whole = |p: Option<f64>| p.map(|v| v.clamp(0.0, 100.0).round() as u8);
    let key = (id, whole(inner), whole(outer), size as u32);
    CACHE.with(|cache| {
        Arc::clone(
            cache
                .borrow_mut()
                .entry(key)
                .or_insert_with(|| render(id, inner, outer, size).into()),
        )
    })
}

/// How much of a pixel at (`x`, `y`) from the center an arc covers. The arc starts at the top,
/// runs clockwise over `fraction` of the circle and has round ends.
fn arc_coverage(x: f64, y: f64, radius: f64, width: f64, fraction: f64) -> f64 {
    let turn = std::f64::consts::TAU;
    let angle = x.atan2(-y).rem_euclid(turn);
    let sweep = fraction.min(1.0) * turn;
    let distance = if angle <= sweep {
        (x.hypot(y) - radius).abs()
    } else {
        let end = (radius * sweep.sin(), -radius * sweep.cos());
        x.hypot(y + radius).min((x - end.0).hypot(y - end.1))
    };
    (width / 2.0 + 0.5 - distance).clamp(0.0, 1.0)
}

fn render(id: TileId, inner: Option<f64>, outer: Option<f64>, size: f64) -> Vec<u8> {
    let side = (size * SCALE).round() as usize;
    let center = side as f64 / 2.0;
    let width = (size * 0.075).max(3.0) * SCALE;
    let outer_radius = center - width / 2.0 - 1.0;
    let inner_radius = outer_radius - width - 2.0 * SCALE;

    // (radius, color, alpha, fraction), painted in this order. The gray track works on both themes.
    let mut layers: Vec<(f64, Rgb, f64, f64)> = Vec::new();
    for (radius, percent, is_long) in [(outer_radius, outer, true), (inner_radius, inner, false)] {
        layers.push((radius, (128, 128, 128), 0.25, 1.0));
        if let Some(p) = percent {
            layers.push((radius, tone(id, p, is_long), 1.0, (p / 100.0).clamp(0.02, 1.0)));
        }
    }

    let mut rows = Vec::with_capacity(side * (side * 4 + 1));
    for py in 0..side {
        rows.push(0); // PNG filter type: none
        for px in 0..side {
            let (x, y) = (px as f64 + 0.5 - center, py as f64 + 0.5 - center);
            let mut color = [0.0f64; 3]; // premultiplied
            let mut alpha = 0.0;
            for &(radius, rgb, opacity, fraction) in &layers {
                let a = arc_coverage(x, y, radius, width, fraction) * opacity;
                for (c, v) in color.iter_mut().zip([rgb.0, rgb.1, rgb.2]) {
                    *c = v as f64 * a + *c * (1.0 - a);
                }
                alpha = a + alpha * (1.0 - a);
            }
            for c in color {
                rows.push(if alpha > 0.0 { (c / alpha).round() as u8 } else { 0 });
            }
            rows.push((alpha * 255.0).round() as u8);
        }
    }
    encode_png(side as u32, &rows)
}

/// Minimal RGBA PNG writer; `rows` already carries the filter bytes.
fn encode_png(side: u32, rows: &[u8]) -> Vec<u8> {
    fn chunk(out: &mut Vec<u8>, kind: &[u8; 4], data: &[u8]) {
        out.extend((data.len() as u32).to_be_bytes());
        out.extend(kind);
        out.extend(data);
        let mut crc = Crc::new();
        crc.update(kind);
        crc.update(data);
        out.extend(crc.sum().to_be_bytes());
    }
    let mut header = Vec::with_capacity(13);
    header.extend(side.to_be_bytes());
    header.extend(side.to_be_bytes());
    header.extend([8, 6, 0, 0, 0]); // 8-bit RGBA

    let mut zlib = ZlibEncoder::new(Vec::new(), Compression::fast());
    // Writing to a Vec cannot fail.
    let _ = zlib.write_all(rows);
    let data = zlib.finish().unwrap_or_default();

    let mut out = b"\x89PNG\r\n\x1a\n".to_vec();
    chunk(&mut out, b"IHDR", &header);
    chunk(&mut out, b"IDAT", &data);
    chunk(&mut out, b"IEND", &[]);
    out
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn png_is_well_formed_and_cached() {
        let a = ring_png(TileId::Claude, Some(16.0), Some(88.0), 52.0);
        assert_eq!(&a[1..4], b"PNG");
        assert_eq!(u32::from_be_bytes([a[16], a[17], a[18], a[19]]), 156);
        assert!(a.ends_with(&[0xAE, 0x42, 0x60, 0x82])); // CRC of an empty IEND
        assert!(Arc::ptr_eq(&a, &ring_png(TileId::Claude, Some(16.2), Some(88.0), 52.0)));
    }

    #[test]
    fn arc_covers_only_its_sweep() {
        assert_eq!(arc_coverage(0.0, -20.0, 20.0, 4.0, 0.25), 1.0); // top: start
        assert_eq!(arc_coverage(20.0, 0.0, 20.0, 4.0, 0.25), 1.0); // right: end
        assert_eq!(arc_coverage(0.0, 20.0, 20.0, 4.0, 0.25), 0.0); // bottom: outside
        assert_eq!(arc_coverage(-20.0, 0.0, 20.0, 4.0, 1.0), 1.0); // full circle
    }
}
