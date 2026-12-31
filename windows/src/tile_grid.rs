//! Placement rules for the home tiles: which cell each tile sits in, and who moves aside when one
//! is dragged or resized. Pure logic, ported from `macos/Sources/UsageFollow/TileGrid.swift`.

use std::collections::{HashSet, VecDeque};

use serde::{Deserialize, Serialize};

pub const COLUMNS: i32 = 4;

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub enum TileId {
    Claude,
    Antigravity,
    Gemini,
    AiStudio,
    ChatGpt,
    Perplexity,
    Grok,
    Poe,
    DeepSeek,
    Qwen,
    Activity,
}

impl TileId {
    pub const ALL: [TileId; 11] = [
        TileId::Claude,
        TileId::Antigravity,
        TileId::Gemini,
        TileId::AiStudio,
        TileId::ChatGpt,
        TileId::Perplexity,
        TileId::Grok,
        TileId::Poe,
        TileId::DeepSeek,
        TileId::Qwen,
        TileId::Activity,
    ];

    /// Display name, which is also the provider name stored in the database.
    pub fn name(self) -> &'static str {
        match self {
            TileId::Claude => "Claude",
            TileId::Antigravity => "Antigravity",
            TileId::Gemini => "Gemini",
            TileId::AiStudio => "AI Studio",
            TileId::ChatGpt => "ChatGPT",
            TileId::Perplexity => "Perplexity",
            TileId::Grok => "Grok",
            TileId::Poe => "Poe",
            TileId::DeepSeek => "DeepSeek",
            TileId::Qwen => "Qwen",
            TileId::Activity => "Hoạt động",
        }
    }

    /// Website of the providers that are only tracked through the browser extension.
    pub fn web_url(self) -> Option<&'static str> {
        match self {
            TileId::Perplexity => Some("https://www.perplexity.ai"),
            TileId::Grok => Some("https://grok.com"),
            TileId::Poe => Some("https://poe.com"),
            TileId::DeepSeek => Some("https://chat.deepseek.com"),
            TileId::Qwen => Some("https://chat.qwen.ai"),
            _ => None,
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub enum TileStyle {
    Small,  // 1x1
    Medium, // 2x1
    Long,   // 3x1
    Wide,   // 4x1
    Large,  // 2x2
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub struct Tile {
    pub id: TileId,
    pub visible: bool,
    pub style: TileStyle,
    pub col: i32,
    pub row: i32,
}

impl Tile {
    /// Size in cells: (columns, rows).
    pub fn span(&self) -> (i32, i32) {
        match self.style {
            TileStyle::Small => (1, 1),
            TileStyle::Medium => (2, 1),
            TileStyle::Long => (3, 1),
            TileStyle::Wide => (4, 1),
            TileStyle::Large => (2, 2),
        }
    }

    fn cells(&self) -> Vec<(i32, i32)> {
        cells(self.col, self.row, self.span())
    }
}

fn cells(col: i32, row: i32, (cols, rows): (i32, i32)) -> Vec<(i32, i32)> {
    (0..rows)
        .flat_map(|r| (0..cols).map(move |c| (col + c, row + r)))
        .collect()
}

fn is_free(area: &[(i32, i32)], taken: &HashSet<(i32, i32)>) -> bool {
    area.iter().all(|cell| !taken.contains(cell))
}

pub fn row_count(tiles: &[Tile]) -> i32 {
    tiles
        .iter()
        .filter(|t| t.visible)
        .map(|t| t.row + t.span().1)
        .max()
        .unwrap_or(0)
}

pub fn occupied(tiles: &[Tile]) -> HashSet<(i32, i32)> {
    tiles
        .iter()
        .filter(|t| t.visible)
        .flat_map(|t| t.cells())
        .collect()
}

pub fn default_tiles() -> Vec<Tile> {
    let tile = |id, visible, style, col, row| Tile { id, visible, style, col, row };
    vec![
        tile(TileId::Claude, true, TileStyle::Medium, 0, 0),
        tile(TileId::Activity, true, TileStyle::Large, 2, 0),
        tile(TileId::Gemini, true, TileStyle::Medium, 0, 1),
        tile(TileId::Antigravity, true, TileStyle::Wide, 0, 2),
        tile(TileId::ChatGpt, true, TileStyle::Long, 0, 3),
        tile(TileId::AiStudio, true, TileStyle::Small, 3, 3),
        tile(TileId::Perplexity, false, TileStyle::Small, 0, 0),
        tile(TileId::Grok, false, TileStyle::Small, 0, 0),
        tile(TileId::Poe, false, TileStyle::Small, 0, 0),
        tile(TileId::DeepSeek, false, TileStyle::Small, 0, 0),
        tile(TileId::Qwen, false, TileStyle::Small, 0, 0),
    ]
}

/// Restores a saved layout. Missing, duplicate or overlapping tiles are repaired, never rejected.
pub fn from_json(json: &str) -> Vec<Tile> {
    let Ok(saved) = serde_json::from_str::<Vec<Tile>>(json) else {
        return default_tiles();
    };
    let mut out: Vec<Tile> = Vec::new();
    for tile in saved {
        if !out.iter().any(|t| t.id == tile.id) {
            out.push(Tile { visible: false, ..tile });
            if tile.visible {
                let fits = tile.col >= 0 && tile.row >= 0 && tile.col + tile.span().0 <= COLUMNS;
                if fits && is_free(&tile.cells(), &occupied(&out)) {
                    out.last_mut().expect("just pushed").visible = true;
                } else {
                    show(&mut out, tile.id);
                }
            }
        }
    }
    for tile in default_tiles() {
        if !out.iter().any(|t| t.id == tile.id) {
            out.push(Tile { visible: false, ..tile });
        }
    }
    out
}

pub fn to_json(tiles: &[Tile]) -> String {
    serde_json::to_string(tiles).unwrap_or_default()
}

/// Shows a hidden tile in the first free spot from the top left.
pub fn show(tiles: &mut [Tile], id: TileId) {
    let taken = occupied(tiles);
    let rows = row_count(tiles);
    let Some(tile) = tiles.iter_mut().find(|t| t.id == id && !t.visible) else {
        return;
    };
    let span = tile.span();
    let spot = (0..=rows)
        .flat_map(|row| (0..=COLUMNS - span.0).map(move |col| (col, row)))
        .find(|&(col, row)| is_free(&cells(col, row, span), &taken))
        .unwrap_or((0, rows));
    (tile.col, tile.row) = spot;
    tile.visible = true;
}

pub fn hide(tiles: &mut [Tile], id: TileId) {
    if let Some(tile) = tiles.iter_mut().find(|t| t.id == id) {
        tile.visible = false;
    }
}

/// Free spot nearest to `from` within the first `rows` rows; ties go to the top-left one.
fn nearest_free(
    span: (i32, i32),
    from: (i32, i32),
    rows: i32,
    taken: &HashSet<(i32, i32)>,
) -> Option<(i32, i32)> {
    (0..=rows - span.1)
        .flat_map(|row| (0..=COLUMNS - span.0).map(move |col| (col, row)))
        .filter(|&(col, row)| is_free(&cells(col, row, span), taken))
        .min_by_key(|&(col, row)| (col - from.0).abs() + (row - from.1).abs())
}

/// Puts `id` at the target cell, optionally in a new size. Tiles it does not touch stay put. A
/// covered tile moves to the nearest free spot in the existing rows; if nothing fits, it is pushed
/// straight down and the tiles below make room in turn.
pub fn placing(tiles: &[Tile], id: TileId, style: TileStyle, col: i32, row: i32) -> Vec<Tile> {
    let mut out = tiles.to_vec();
    let Some(index) = out.iter().position(|t| t.id == id && t.visible) else {
        return out;
    };
    out[index].style = style;
    let rows = row_count(&out);
    let span = out[index].span();
    out[index].col = col.clamp(0, COLUMNS - span.0);
    out[index].row = row.max(0);

    // Cells of the moved tile and of everything already pushed down.
    let mut locked: HashSet<(i32, i32)> = out[index].cells().into_iter().collect();
    let mut settled: HashSet<usize> = (0..out.len())
        .filter(|&i| i != index && out[i].visible)
        .collect();
    let mut queue: VecDeque<usize> = VecDeque::new();

    // Removes the settled tiles overlapping `area` and queues them, bigger ones first.
    fn evict(
        area: &HashSet<(i32, i32)>,
        out: &[Tile],
        settled: &mut HashSet<usize>,
        queue: &mut VecDeque<usize>,
    ) {
        let mut hit: Vec<usize> = settled
            .iter()
            .copied()
            .filter(|&i| !is_free(&out[i].cells(), area))
            .collect();
        hit.sort_by_key(|&i| {
            let (w, h) = out[i].span();
            (-(w * h), out[i].row, out[i].col)
        });
        for i in hit {
            settled.remove(&i);
            queue.push_back(i);
        }
    }

    evict(&locked, &out, &mut settled, &mut queue);
    while let Some(i) = queue.pop_front() {
        let span = out[i].span();
        let mut taken = locked.clone();
        taken.extend(settled.iter().flat_map(|&s| out[s].cells()));
        if let Some((c, r)) = nearest_free(span, (out[i].col, out[i].row), rows, &taken) {
            (out[i].col, out[i].row) = (c, r);
        } else {
            out[i].row += 1;
            while !is_free(&out[i].cells(), &locked) {
                out[i].row += 1;
            }
            let area: HashSet<(i32, i32)> = out[i].cells().into_iter().collect();
            evict(&area, &out, &mut settled, &mut queue);
            locked.extend(area);
        }
        settled.insert(i);
    }
    out
}

/// Closes rows that are entirely empty. Gaps inside a row are the user's choice and stay.
pub fn collapse_empty_rows(tiles: &mut [Tile]) {
    let used: HashSet<i32> = occupied(tiles).into_iter().map(|(_, row)| row).collect();
    for tile in tiles.iter_mut().filter(|t| t.visible) {
        tile.row = used.iter().filter(|&&row| row < tile.row).count() as i32;
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn assert_valid(tiles: &[Tile]) {
        let mut seen = HashSet::new();
        for tile in tiles.iter().filter(|t| t.visible) {
            assert!(tile.col >= 0 && tile.row >= 0 && tile.col + tile.span().0 <= COLUMNS, "{tile:?}");
            for cell in tile.cells() {
                assert!(seen.insert(cell), "overlap at {cell:?}: {tiles:?}");
            }
        }
    }

    #[test]
    fn random_moves_never_overlap() {
        let mut seed = 42u64;
        let mut next = |n: i32| {
            seed = seed.wrapping_mul(6364136223846793005).wrapping_add(1442695040888963407);
            ((seed >> 33) % n as u64) as i32
        };
        let styles = [TileStyle::Small, TileStyle::Medium, TileStyle::Long, TileStyle::Wide, TileStyle::Large];
        let mut tiles = default_tiles();
        assert_valid(&tiles);
        for step in 0..20_000 {
            let id = TileId::ALL[next(11) as usize];
            match next(8) {
                0 => hide(&mut tiles, id),
                1 | 2 => show(&mut tiles, id),
                3 => collapse_empty_rows(&mut tiles),
                _ => tiles = placing(&tiles, id, styles[next(5) as usize], next(7) - 1, next(9) - 1),
            }
            assert_valid(&tiles);
            if step % 100 == 0 {
                assert_eq!(from_json(&to_json(&tiles)), tiles);
            }
        }
    }

    #[test]
    fn neighbours_swap() {
        let mut tiles = default_tiles();
        for t in &mut tiles {
            t.visible = matches!(t.id, TileId::Grok | TileId::Poe);
            t.style = TileStyle::Small;
            t.col = if t.id == TileId::Poe { 1 } else { 0 };
            t.row = 0;
        }
        let moved = placing(&tiles, TileId::Grok, TileStyle::Small, 1, 0);
        let col = |id| moved.iter().find(|t| t.id == id).map(|t| t.col);
        assert_eq!((col(TileId::Grok), col(TileId::Poe)), (Some(1), Some(0)));
    }

    #[test]
    fn broken_layout_is_repaired() {
        assert_eq!(from_json("not json"), default_tiles());
        let overlapping = r#"[{"id":"Claude","visible":true,"style":"Wide","col":0,"row":0},
            {"id":"Gemini","visible":true,"style":"Small","col":9,"row":0},
            {"id":"Claude","visible":true,"style":"Small","col":0,"row":0}]"#;
        let tiles = from_json(overlapping);
        assert_valid(&tiles);
        assert_eq!(tiles.len(), TileId::ALL.len());
        assert_eq!(tiles.iter().filter(|t| t.visible).count(), 2);
    }
}
