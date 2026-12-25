import { languageFor, readLanguage, t, translatePage } from './i18n.js';

import { applyColor, readColor } from './accent.js';

const id = new URLSearchParams(location.search).get('id');
const answer = accept => {
  chrome.runtime.sendMessage({ type: 'answer', id, accept }).catch(() => {}).finally(() => window.close());
};
const decline = document.querySelector('#browser');
decline.onclick = () => answer(false);
document.addEventListener('keydown', e => {
  if (e.key === 'Escape') answer(false);
});

const [info, selected, color] = await Promise.all([
  chrome.runtime.sendMessage({ type: 'prompt', id }).catch(() => null), readLanguage(), readColor()
]);
if (!info) {
  window.close();
} else {
  const accept = document.querySelector('#accept');
  if (info.warning) {
    const warning = document.querySelector('#warning');
    const redirect = info.warning === 'redirect';
    document.querySelector('h1').dataset.i18n = redirect ? 'redirectTitle' : 'httpTitle';
    warning.dataset.i18n = redirect ? 'redirectWarning' : 'httpWarning';
    warning.hidden = false;
  }
  document.querySelector('#filename').textContent = info.manual ? info.host : info.filename;
  const source = document.querySelector('#source');
  if (info.manual) {
    source.hidden = true;
    decline.dataset.i18n = 'cancel';
    accept.dataset.i18n = 'continue';
  } else {
    source.textContent = info.host + ' · ' + (info.size / 1048576).toFixed(2) + ' MiB';
  }
  applyColor(color);
  let language = languageFor(selected);
  translatePage(language);
  chrome.storage.onChanged.addListener((changes, area) => {
    if (area !== 'local') return;
    if (changes.uiAccent) applyColor(changes.uiAccent.newValue);
    if (!changes.uiLanguage) return;
    language = languageFor(changes.uiLanguage.newValue);
    translatePage(language);
  });
  accept.disabled = false;
  accept.onclick = () => answer(true);
  document.querySelector('main').hidden = false;
  decline.focus();
  const update = () => {
    const seconds = Math.ceil((info.expires - Date.now()) / 1000);
    if (seconds <= 0) return answer(false);
    document.querySelector('#clock').textContent = t(language, info.manual ? 'cancelIn' : 'resumeIn', { seconds });
    setTimeout(update, 500);
  };
  update();
}
