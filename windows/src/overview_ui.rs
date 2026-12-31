//! Provider logos and brand colors.

use windows_reactor::*;

use crate::overview_stats::{mono_icon_uri, provider_icon_bytes};

pub fn provider_color_ov(provider: &str) -> Color {
    match provider {
        "Claude" => Color::rgb(217, 92, 48),
        "Antigravity" => Color::rgb(128, 120, 222),
        "Gemini" => Color::rgb(56, 138, 222),
        "AI Studio" => Color::rgb(42, 122, 240),
        "ChatGPT" => Color::rgb(28, 158, 117),
        "Perplexity" => Color::rgb(31, 168, 173),
        "Grok" => Color::rgb(140, 148, 168),
        "Poe" => Color::rgb(117, 97, 230),
        "DeepSeek" => Color::rgb(61, 115, 242),
        "Qwen" => Color::rgb(112, 89, 235),
        _ => Color::rgb(130, 135, 145),
    }
}

pub fn provider_logo_view(provider: &str, size: f64) -> View {
    if let Some(uri) = mono_icon_uri(provider) {
        if let Ok(bi) = BitmapIcon::new().show_as_monochrome(true).uri_source(uri) {
            return bi.width(size).height(size).into();
        }
    }
    if let Some(bytes) = provider_icon_bytes(provider) {
        return Image::new()
            .source_data(EncodedImage::from_static(bytes))
            .stretch(Stretch::Uniform)
            .width(size)
            .height(size)
            .into();
    }
    Border::new()
        .width(size)
        .height(size)
        .corner_radius(size / 2.0)
        .background(provider_color_ov(provider))
        .into()
}
