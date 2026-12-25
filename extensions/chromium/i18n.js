import en from './locales/en.js';
import zh from './locales/zh.js';

// Register a catalog here to include it in browser detection and the language picker.
export const catalogs = Object.freeze({ zh, en });

export function preference(value) {
  return typeof value === 'string' && Object.hasOwn(catalogs, value) ? value : 'auto';
}

export function languageFor(value, browserLanguage = globalThis.chrome?.i18n?.getUILanguage?.() ?? 'en') {
  if (preference(value) !== 'auto') return value;
  const code = browserLanguage.toLowerCase().split(/[-_]/)[0];
  return Object.hasOwn(catalogs, code) ? code : 'en';
}

export async function readLanguage() {
  const saved = await chrome.storage.local.get('uiLanguage').catch(() => ({}));
  return preference(saved.uiLanguage);
}

export function t(language, key, args = {}) {
  const catalog = catalogs[language] ?? en;
  const text = Object.hasOwn(catalog, key) ? catalog[key] : en[key];
  return text.replace(/\{(\w+)\}/g, (_, name) => args[name]);
}

export function translatePage(language) {
  document.documentElement.lang = language;
  for (const element of document.querySelectorAll('[data-i18n]')) {
    element.textContent = t(language, element.dataset.i18n);
  }
}

// Older versions persisted the Chinese text. Keep it readable after a language change.
export function noticeKey(notice) {
  if (Object.hasOwn(en, notice.key)) return notice.key;
  return Object.keys(zh).find(key => zh[key] === notice.text) ?? 'testHelp';
}
