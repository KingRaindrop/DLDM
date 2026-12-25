import { candidate, httpLink } from './rules.js';

export const transactionKey = id => 'tx:' + id;

export function isWaiting(tx) {
  return tx.phase === 'uncertain' || tx.phase === 'pausing' || tx.attempts >= 3;
}

// Keep paths and query strings out of the popup, including for signed manual links.
function promptInfo(file, original = file.url) {
  const target = new URL(file.url);
  const warning = target.protocol === 'http:' ? 'http'
    : new URL(original).protocol === 'http:' ? 'redirect' : null;
  return { host: target.host, filename: file.filename, size: file.size, manual: file.manual, warning };
}

// Each transaction has one durable record. Never persist a URL, a path or a MIME type.
// A commit may be retried using the same id, but never by preparing a fresh download.
export class Handoff {
  constructor(api) {
    this.api = api;
    this.active = new Set();
  }

  async save(tx, phase) {
    tx.phase = phase;
    await this.api.store.set({ [transactionKey(tx.id)]: tx });
  }

  async remove(tx) {
    await this.api.store.remove(transactionKey(tx.id));
  }

  async commit(tx) {
    try {
      await this.save(tx, 'committing');
      await this.api.host({ action: 'commit', id: tx.id });
      await this.remove(tx);
    } catch {
      // The reply can be lost after queuing. Never abort or restart the browser here.
      tx.attempts++;
      await this.save(tx, 'committing');
      await this.api.notify(false, 'unconfirmed');
      return;
    }
    await this.api.notify(true, 'accepted');
  }

  async manual(link) {
    const url = httpLink(link);
    if (!url) return this.api.notify(false, 'invalidLink');
    const tx = { id: crypto.randomUUID(), created: Date.now(), attempts: 0 };
    const file = { url: url.href, filename: '', mime: '', size: -1, manual: true };
    const info = promptInfo(file);
    if (info.warning && !(await this.api.ask(tx.id, info))) return;
    this.active.add(tx.id);
    try {
      await this.save(tx, 'preparing');
      await this.api.host({ action: 'prepare', id: tx.id, ...file });
      await this.commit(tx);
    } catch {
      if (tx.phase === 'preparing') {
        await this.release(tx);
        await this.api.notify(false, 'rejected');
      } else {
        await this.api.notify(false, 'checkQueue');
      }
    } finally {
      this.active.delete(tx.id);
    }
  }

  async release(tx) {
    // Only resume a transfer for which our pause operation actually succeeded.
    if (tx.browserId != null && !['pausing', 'aborting'].includes(tx.phase)) {
      const item = await this.api.lookup(tx.browserId);
      if (item?.state === 'in_progress' && item.paused) {
        await this.api.downloads.resume(tx.browserId);
      }
    }
    if (!['pausing', 'paused'].includes(tx.phase)) {
      try {
        await this.api.host({ action: 'abort', id: tx.id });
      } catch {
        // Retry only the idempotent abort. The user may have paused the browser
        // independently after we resumed it.
        tx.attempts++;
        await this.save(tx, 'aborting');
        return this.api.notify(false, 'recoveryFailed');
      }
    }
    await this.remove(tx);
  }

  async afterCancel(tx) {
    // cancel() can resolve before search() sees the terminal state. Only commit
    // on confirmed cancellation. A stale snapshot is never a reason to abort.
    let item = await this.api.lookup(tx.browserId);
    for (const ms of [50, 150, 350]) {
      if (item?.state !== 'in_progress') break;
      await new Promise(resolve => setTimeout(resolve, ms));
      item = await this.api.lookup(tx.browserId);
    }
    if (item?.state === 'complete') return this.release(tx);
    if (item?.state === 'interrupted' && item.error === 'USER_CANCELED') {
      return this.commit(tx);
    }
    return this.uncertain(tx);
  }

  async automatic(item, settings) {
    const file = candidate(item, settings);
    if (!file) return;
    const original = item.url;
    const info = promptInfo(file, original);
    const tx = { id: crypto.randomUUID(), browserId: item.id, created: Date.now(), attempts: 0 };
    const matches = async paused => {
      const current = await this.api.settings();
      if (current.mode !== settings.mode) return false;
      const latest = await this.api.lookup(item.id);
      if (latest?.url !== original) return false;
      const now = candidate(latest, current, paused);
      return now && Object.keys(file).every(key => file[key] === now[key]);
    };
    // Never pause when the host is unavailable or the browser already finished.
    try {
      await this.api.host({ action: 'ping' });
      if (!(await matches(false))) return;
    } catch {
      return this.api.notify(false, 'keptInBrowser');
    }
    this.active.add(tx.id);
    let cancelAccepted = false;
    try {
      await this.save(tx, 'pausing');
      await this.api.downloads.pause(item.id);
      await this.save(tx, 'paused');
      if (!(await matches(true)) ||
          ((settings.mode === 'ask' || info.warning) && !(await this.api.ask(tx.id, info))) ||
          !(await matches(true))) {
        return await this.release(tx);
      }
      await this.save(tx, 'preparing');
      await this.api.host({ action: 'prepare', id: tx.id, ...file });
      await this.save(tx, 'cancelling');
      if (!(await matches(true))) return await this.release(tx);
      await this.api.downloads.cancel(item.id);
      cancelAccepted = true;
      await this.afterCancel(tx);
    } catch {
      if (tx.phase === 'cancelling' || tx.phase === 'uncertain') {
        // cancel() can race completion, permission revocation or browser shutdown.
        if (cancelAccepted) return await this.uncertain(tx);
        const item = await this.api.lookup(tx.browserId).catch(() => null);
        if (!item || item.state === 'interrupted') return await this.uncertain(tx);
      }
      if (tx.phase !== 'committing') {
        await this.release(tx);
        await this.api.notify(false, 'checkBrowser');
      }
    } finally {
      this.active.delete(tx.id);
    }
  }

  async uncertain(tx) {
    await this.save(tx, 'uncertain');
    await this.api.notify(false, 'uncertain');
  }

  async recover(tx, decision = 'auto') {
    if (this.active.has(tx.id)) return;
    this.active.add(tx.id);
    try {
      if (decision === 'forget') {
        // An ambiguous commit may already be running. Forgetting never cancels it.
        if (tx.phase !== 'committing') {
          await this.api.host({ action: 'abort', id: tx.id }).catch(() => {});
        }
        return await this.remove(tx);
      }
      if (decision === 'auto' && isWaiting(tx)) {
        return await this.api.notify(false, 'needsReview');
      }
      if (tx.phase === 'committing' || (tx.phase === 'uncertain' && decision === 'retry')) {
        return await this.commit(tx);
      }
      if (tx.phase === 'cancelling') {
        const item = await this.api.lookup(tx.browserId);
        // A worker restart can land on either side of cancel(). We cannot tell
        // which side, so let the user review unless the browser finished.
        if (item?.state !== 'complete') return await this.uncertain(tx);
      }
      if (tx.phase !== 'pausing') await this.release(tx);
    } catch {
      tx.attempts++;
      await this.save(tx, tx.phase);
      await this.api.notify(false, 'recoveryFailed');
    } finally {
      this.active.delete(tx.id);
    }
  }
}
