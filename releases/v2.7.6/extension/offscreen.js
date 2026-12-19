// Loads the Gemini /usage page in an invisible iframe; content_gemini.js (all_frames)
// scrapes it and reports back through the service worker.
const src = new URLSearchParams(location.search).get("src");
if (src && /^https:\/\/gemini\.google\.com\//.test(src)) {
  const f = document.createElement("iframe");
  f.src = src;
  document.body.appendChild(f);
}
