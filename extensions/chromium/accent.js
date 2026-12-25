// Keep these stable names and tones aligned with the desktop Accent enum.
export const colors = Object.freeze({
  amber: ['#ffb434', '#ffc15c', '#914a00'],
  tangerine: ['#ff9243', '#ffad76', '#914000'],
  coral: ['#ff876e', '#ffa892', '#9c3928'],
  rose: ['#ff8598', '#ffabb5', '#a52e4a'],
  brick: ['#db8067', '#f8b398', '#893523'],
  latte: ['#d2a072', '#ebc59b', '#7a4c1c'],
  honey: ['#f7d044', '#f6dd75', '#725800'],
  lime: ['#bbd950', '#c9e878', '#4c6300'],
  fern: ['#86ce79', '#a4e799', '#2b6825'],
  jade: ['#4ac98f', '#75e1ad', '#006641'],
  mint: ['#7be1c3', '#9aeed4', '#006856'],
  teal: ['#33c4bf', '#66ddd7', '#006461'],
  cyan: ['#52cdec', '#87e2f9', '#006279'],
  sky: ['#6bbdff', '#99d2ff', '#085991'],
  ocean: ['#7ca4f6', '#a3c2ff', '#2453a4'],
  slate: ['#9fbbca', '#bad4e2', '#3e5967']
});

export function colorKey(id) {
  return 'accent' + id[0].toUpperCase() + id.slice(1);
}

export async function readColor() {
  const saved = await chrome.storage.local.get('uiAccent').catch(() => ({}));
  return saved.uiAccent;
}

export function applyColor(value) {
  const id = typeof value === 'string' && Object.hasOwn(colors, value) ? value : 'amber';
  const root = document.documentElement;
  const [day, night, ink] = colors[id];
  root.dataset.accent = id;
  root.style.setProperty('--day', day);
  root.style.setProperty('--night', night);
  root.style.setProperty('--ink', ink);
  return id;
}
