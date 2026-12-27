export const defaults = Object.freeze({
  mode: 'manual', allow: [], block: [], types: [], minMiB: 10
});

export const listens = mode => mode === 'ask' || mode === 'auto';

// storage.local has no compare-and-set. Both the options pages and the
// worker's permission rollback must serialize their read/merge/write.
export function withSettingsLock(action) {
  return navigator.locks.request('dldm-settings', action);
}

function parseList(value, normalise) {
  return [...new Set(value.trim().toLowerCase().split(/[\s,，]+/).filter(Boolean).map(normalise))];
}

function domain(value) {
  // Accept bare hostnames only. Boundaries are checked again when matching subdomains.
  if (value.length > 253 || /[^\p{L}\p{N}.-]/u.test(value) ||
      value.split('.').some(label => !label || label.length > 63 || /^-|-$/.test(label))) {
    throw Error('badDomain');
  }
  return new URL('https://' + value).hostname;
}

export function parseSettings(fields) {
  const { mode } = fields;
  if (!['off', 'manual', 'ask', 'auto'].includes(mode)) throw Error('badMode');
  const allow = parseList(fields.allow, domain);
  const block = parseList(fields.block, domain);
  const types = parseList(fields.types, value => {
    const type = value.replace(/^\./, '');
    if (!/^[a-z0-9][a-z0-9._-]{0,30}$/.test(type)) throw Error('badType');
    return type;
  });
  const minMiB = Number(fields.minMiB);
  if (!Number.isSafeInteger(minMiB) || minMiB < 0 || minMiB > 1000000) {
    throw Error('badSize');
  }
  if (mode === 'auto' && !allow.length) throw Error('missingAllow');
  return { mode, allow, block, types, minMiB };
}

export function httpLink(raw) {
  try {
    const url = new URL(raw);
    if (!/^https?:$/.test(url.protocol) || url.username || url.password) return null;
    url.hash = '';
    return url;
  } catch {
    return null;
  }
}

function includesHost(list, host) {
  return list.some(domain => host === domain || host.endsWith('.' + domain));
}

function privateName(host) {
  return !host.includes('.') || host.endsWith('.') || host.includes(':') ||
    /^[\d.]+$/.test(host) || /\.(?:localhost|local|internal|lan|home\.arpa)$/.test(host);
}

// DownloadItem doesn't contain the HTTP method, request body, or credentials.
// Pass only verifiable metadata to the host, which independently probes the URL.
export function candidate(item, settings, paused = false) {
  if (!item || !listens(settings.mode) || item.state !== 'in_progress' ||
      item.paused !== paused || item.incognito || item.byExtensionId ||
      item.danger !== 'safe' || item.error || !item.filename ||
      !Number.isSafeInteger(item.totalBytes) || item.totalBytes <= 0) return null;
  const original = httpLink(item.url);
  const final = httpLink(item.finalUrl);
  if (!original || !final || original.search || final.search ||
      [original, final].some(url => privateName(url.hostname) || includesHost(settings.block, url.hostname))) return null;
  const filename = item.filename.split(/[\\/]/).pop();
  const mime = (item.mime || '').split(';')[0].trim().toLowerCase();
  if (!filename || /[<>:"|?*\x00-\x1f\u202a-\u202e\u2066-\u2069]|[. ]$/.test(filename) ||
      /\.(?:html?|xhtml|crdownload|exe|msi|msix|scr|cmd|bat|vbs|js|ps1|lnk|url|reg|com|hta)$/i.test(filename) ||
      /^(text\/html|application\/xhtml\+xml|application\/x-msdownload)$/.test(mime)) return null;
  if (settings.mode === 'auto') {
    if (![original, final].every(url => includesHost(settings.allow, url.hostname)) ||
        item.totalBytes < settings.minMiB * 1048576 ||
        (settings.types.length && !settings.types.some(type => filename.toLowerCase().endsWith('.' + type)))) {
      return null;
    }
  }
  return { url: final.href, filename, size: item.totalBytes, mime, manual: false };
}
