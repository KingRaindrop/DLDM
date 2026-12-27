import { candidate, httpLink } from './rules.js';

const candidateFields = ['danger', 'filename', 'totalBytes', 'mime', 'url', 'finalUrl', 'error'];
export const transactionKey = id => 'tx:' + id;

export function isWaiting(tx) {
  return ['uncertain', 'pausing', 'missing', 'browser'].includes(tx.phase) || tx.attempts >= 3;
}

export function recoveryAction(tx) {
  if (['uncertain', 'committing'].includes(tx.phase)) return 'resend';
  if (['paused', 'preparing', 'cancelling', 'aborting'].includes(tx.phase)) return 'recover';
  return null;
}

export function needsDownloads(tx) {
  return tx.browserId != null && ['paused', 'preparing', 'cancelling'].includes(tx.phase);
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
    this.promptId = null;
    // Watch from onCreated, before any asynchronous settings or browser read.
    // Only the worker which requested a pause can own it.
    this.pauses = new Map();
  }

  onDownloadChanged(delta) {
    const pause = this.pauses.get(delta.id);
    if (!pause) return;
    // Chromium succeeds even if pause() is called on an already paused item.
    // A transition before our request belongs to someone else.
    if ((delta.paused && (!pause.requested || delta.paused.current === false)) ||
        ['complete', 'interrupted'].includes(delta.state?.current)) pause.ended = true;
    // Chrome can report the initial filename alongside our own pause, even
    // after search() already returned it. Only a different value invalidates
    // takeover. Keep ownership so we can still release our own pause.
    if (pause.snapshot && candidateFields.some(key =>
      delta[key] && delta[key].current !== pause.snapshot[key])) pause.changed = true;
  }

  ownsPause(tx) {
    const pause = this.pauses.get(tx.browserId);
    return pause?.id === tx.id && pause.requested && !pause.ended;
  }

  promptBusy() {
    return this.promptId !== null || Boolean(this.api.promptBusy?.());
  }

  async save(tx, phase) {
    tx.phase = phase;
    tx.revision = (tx.revision ?? 0) + 1;
    await this.api.store.set({ [transactionKey(tx.id)]: tx });
  }

  async remove(tx) {
    await this.api.store.remove(transactionKey(tx.id));
  }

  async commit(tx) {
    try {
      await this.save(tx, 'committing');
      if (await this.api.host({ action: 'commit', id: tx.id }) === 'missing') {
        await this.save(tx, 'missing');
        return this.api.notify(false, 'missingTransaction');
      }
      await this.remove(tx);
    } catch {
      if (tx.phase === 'missing') return this.api.notify(false, 'missingTransaction');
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
        if (await this.release(tx)) await this.api.notify(false, 'rejected');
      } else {
        await this.api.notify(false, 'checkQueue');
      }
    } finally {
      this.active.delete(tx.id);
    }
  }

  async resumeBrowser(tx) {
    // Retry a transient failure while we can still observe the same pause.
    // An alarm or a restarted worker must never undo a later user pause.
    for (let attempt = 0; attempt < 2; ++attempt) {
      try {
        const item = await this.api.lookup(tx.browserId);
        if (item?.state !== 'in_progress' || !item.paused) return true;
        if (!this.ownsPause(tx)) {
          // If we observed the resume, the browser already took over. A
          // subsequent pause belongs to the user and needs no reminder.
          return this.pauses.get(tx.browserId)?.ended === true;
        }
        await this.api.downloads.resume(tx.browserId);
        return true;
      } catch {
        if (attempt || !this.api.downloads ||
            (this.api.hasDownloads && !await this.api.hasDownloads().catch(() => false))) break;
      }
    }
    return false;
  }

  async release(tx) {
    if (this.promptId === tx.id) this.promptId = null;
    if (needsDownloads(tx) && !await this.resumeBrowser(tx)) tx.resumeInBrowser = true;
    // A revoked browser permission must not leave the native reservation alive.
    let abortFailed = false;
    if (!['pausing', 'paused', 'browser'].includes(tx.phase)) {
      try {
        await this.api.host({ action: 'abort', id: tx.id });
      } catch {
        abortFailed = true;
      }
    }
    // Only the native abort may still run on a timer. Keep a durable browser
    // reminder until the user has handled it, even if the abort is retried.
    if (abortFailed) {
      tx.attempts++;
      await this.save(tx, 'aborting');
    } else if (tx.resumeInBrowser) {
      await this.save(tx, 'browser');
    } else {
      await this.remove(tx);
    }
    if (tx.resumeInBrowser || abortFailed) {
      await this.api.notify(false, tx.resumeInBrowser ? 'resumeInBrowser' : 'recoveryFailed');
      return false;
    }
    return true;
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

  async automatic(item, settings, generation = this.api.generation?.()) {
    const pause = this.pauses.get(item.id) ?? {};
    if (pause.id || pause.ended) return;
    const file = candidate(item, settings);
    if (!file) return;
    const original = item.url;
    const info = promptInfo(file, original);
    const tx = { id: crypto.randomUUID(), browserId: item.id, created: Date.now(), attempts: 0 };
    const needsPrompt = settings.mode === 'ask' || Boolean(info.warning);
    // Reserve synchronously before ping. Two onCreated events may arrive in
    // the same turn, before either one opens a window or pauses its download.
    if (needsPrompt) {
      if (this.promptBusy()) return;
      this.promptId = tx.id;
    }
    pause.id = tx.id;
    pause.snapshot = { ...item };
    this.pauses.set(item.id, pause);
    const valid = paused => !pause.ended && !pause.changed && generation === this.api.generation?.() &&
      (!paused || this.ownsPause(tx));
    const matches = async paused => {
      const latest = await this.api.lookup(item.id);
      if (latest?.url !== original) return false;
      // The user may have changed settings while Chromium was looking up
      // the item. Read the rules last and also catch a change back to auto.
      const current = await this.api.settings();
      if (!valid(paused) || current.mode !== settings.mode) return false;
      const now = candidate(latest, current, paused);
      return now && Object.keys(file).every(key => file[key] === now[key]);
    };
    let cancelRequested = false;
    let cancelAccepted = false;
    try {
      // Never pause when the host is unavailable or the browser already finished.
      try {
        await this.api.host({ action: 'ping' });
        if (!(await matches(false))) return;
        if (needsPrompt && this.api.promptBusy?.()) return;
      } catch {
        return this.api.notify(false, 'keptInBrowser');
      }
      this.active.add(tx.id);
      await this.save(tx, 'pausing');
      if (!valid(false)) return await this.remove(tx);
      pause.requested = true;
      await this.api.downloads.pause(item.id);
      await this.save(tx, 'paused');
      if (needsPrompt) {
        if (!(await matches(true))) return await this.release(tx);
        let accepted;
        try {
          accepted = await this.api.ask(tx.id, info);
        } finally {
          this.promptId = null;
        }
        if (!accepted) return await this.release(tx);
      }
      // Check both the browser and the rules after the durable write. No
      // storage or browser request can run between the final check and send.
      await this.save(tx, 'preparing');
      if (!(await matches(true).catch(() => false)) || !valid(true)) {
        tx.phase = 'paused'; // No native request was sent.
        return await this.release(tx);
      }
      await this.api.host({ action: 'prepare', id: tx.id, ...file });
      await this.save(tx, 'cancelling');
      if (!(await matches(true)) || !valid(true)) return await this.release(tx);
      const downloads = this.api.downloads;
      if (!downloads?.cancel) return await this.release(tx);
      cancelRequested = true;
      await downloads.cancel(item.id);
      cancelAccepted = true;
      await this.afterCancel(tx);
    } catch {
      if (cancelRequested && (tx.phase === 'cancelling' || tx.phase === 'uncertain')) {
        // cancel() can race completion, permission revocation or browser shutdown.
        if (cancelAccepted) return await this.uncertain(tx);
        const item = await this.api.lookup(tx.browserId).catch(() => null);
        if (!item || item.state === 'interrupted') return await this.uncertain(tx);
      }
      if (!['committing', 'missing'].includes(tx.phase)) {
        if (await this.release(tx)) await this.api.notify(false, 'checkBrowser');
      }
    } finally {
      if (this.promptId === tx.id) this.promptId = null;
      if (this.pauses.get(item.id)?.id === tx.id) this.pauses.delete(item.id);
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
        if (!['committing', 'missing', 'browser'].includes(tx.phase)) {
          await this.api.host({ action: 'abort', id: tx.id }).catch(() => {});
        }
        return await this.remove(tx);
      }
      if (decision !== 'auto' && decision !== recoveryAction(tx)) return;
      if (tx.phase === 'browser') return await this.api.notify(false, 'resumeInBrowser');
      if (tx.phase === 'missing') return await this.api.notify(false, 'missingTransaction');
      if (decision === 'auto' && isWaiting(tx)) {
        return await this.api.notify(false, 'needsReview');
      }
      if (tx.phase === 'committing' || (tx.phase === 'uncertain' && decision === 'resend')) {
        return await this.commit(tx);
      }
      if (tx.phase === 'cancelling') {
        const item = await this.api.lookup(tx.browserId);
        // A worker restart can land on either side of cancel(). We cannot tell
        // which side, so let the user review unless the browser finished.
        if (item?.state !== 'complete') return await this.uncertain(tx);
      }
      // A persisted record, including one from an older extension, cannot
      // establish that the same pause survived a service-worker restart.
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
