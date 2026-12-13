// Tap Japanese text in a page: the shared tap bridge (TextTapBridge.js) finds the tapped
// block and character, the native side looks it up, and the result shows in a popup frame
// (an extension page, so the site's styles and scripts can't touch it).
(() => {
  // Only the user's own taps and pointer count: a page can make up events (isTrusted false),
  // which would look words up and fill the lookup history. The tap bridge's hover follows this.
  window.lookupBridgeTrustedEventsOnly = true;
  let enabled = true;
  // Japanese text only (on by default): a tap on English, digits or punctuation looks nothing up.
  let japaneseOnly = true;
  browser.storage.local.get(['enabled', 'japaneseOnly']).then((stored) => {
    enabled = stored.enabled !== false;
    japaneseOnly = stored.japaneseOnly !== false;
    updatePointer();
  });
  browser.storage.onChanged.addListener((changes) => {
    if (changes.enabled) {
      enabled = changes.enabled.newValue !== false;
      if (!enabled) hide();
      updatePointer();
    }
    if (changes.japaneseOnly) japaneseOnly = changes.japaneseOnly.newValue !== false;
  });

  // Settings ▸ Popup ▸ Pointer in the apps (shared). Look Up on Hover (Shift by default, as in
  // Yomitan): the tap bridge scans under the pointer while the key is held. Close When the
  // Pointer Leaves: see `pointerLeft`. Asked again when the tab comes back, so a changed
  // setting applies without reloading the page.
  let hoverMode = 'off';
  let closesOnPointerExit = false;
  function updatePointer() {
    const apply = () => window.lookupBridge?.setHover(enabled ? hoverMode : 'off');
    if (!enabled) return apply();
    browser.runtime.sendMessage({action: 'pointer'}).then((response) => {
      hoverMode = typeof response?.hover === 'string' ? response.hover : 'off';
      closesOnPointerExit = response?.closeOnPointerExit === true;
      apply();
    }, apply);
  }
  document.addEventListener('visibilitychange', () => { if (!document.hidden) updatePointer(); });

  // Close When the Pointer Leaves, as in the apps: once the pointer has been in the popup,
  // leaving it closes it after a moment's grace (a slip over the edge comes back in time).
  // Moving from the word to the popup never closes it: it hasn't been in yet. The popup is a
  // frame, so the page sees the pointer enter and leave the frame's element, and any pointer
  // movement on the page itself while "inside" means it left (a missed leave).
  let pointerInside = false;
  let leaving = null;
  function pointerEntered() {
    clearTimeout(leaving);
    leaving = null;
    pointerInside = true;
  }
  function pointerLeft() {
    if (!pointerInside || !closesOnPointerExit || leaving) return;
    leaving = setTimeout(() => {
      leaving = null;
      if (!pointerInside) return;
      request++;
      hide();
    }, 250);
  }
  document.addEventListener('mousemove', (event) => {
    if (!pointerInside || !host) return;
    const box = host.getBoundingClientRect();
    const over = event.clientX >= box.left && event.clientX <= box.right && event.clientY >= box.top && event.clientY <= box.bottom;
    if (!over) pointerLeft();
  }, true);

  /// Typing in a field: Shift types capitals, so pointing doesn't look anything up meanwhile.
  /// Only fields that take text: a focused checkbox, button or radio doesn't count.
  const textInputs = /^(text|search|email|url|tel|password|number|date|datetime-local|month|week|time)$/;
  function typing() {
    const field = document.activeElement;
    if (!field) return false;
    if (field.isContentEditable || field.tagName === 'TEXTAREA') return true;
    return field.tagName === 'INPUT' && textInputs.test((field.type || 'text').toLowerCase());
  }

  // Kana (half-width too), kanji, 々〆ヶ, ー and full-width letters and digits.
  const japanese = /[\p{Script=Hiragana}\p{Script=Katakana}\p{Script=Han}\u3005\u3006\u30FC\uFF70\uFF10-\uFF19\uFF21-\uFF3A\uFF41-\uFF5A]/u;

  /// Whether the character at a UTF-16 offset is Japanese (offsets can land on a surrogate pair's second half).
  function isJapaneseAt(text, offset) {
    const unit = text.charCodeAt(offset);
    const start = unit >= 0xDC00 && unit <= 0xDFFF && offset > 0 ? offset - 1 : offset;
    const point = text.codePointAt(start);
    return point !== undefined && japanese.test(String.fromCodePoint(point));
  }

  // Taps come from pointer events: iOS Safari doesn't send page-wide clicks for taps on
  // plain text. A tap is a short press that barely moves (not a scroll, drag or long press).
  const controls = 'a, button, input, textarea, select, label, summary, [contenteditable], [role="button"]';
  let down = null;
  // Set when a tap only closed the popup, so the click it makes doesn't also follow a link.
  let swallowsClick = false;
  document.addEventListener('pointerdown', (event) => {
    if (!event.isTrusted) return;
    down = event.isPrimary ? {x: event.clientX, y: event.clientY, time: event.timeStamp} : null;
    swallowsClick = false;
  }, true);
  document.addEventListener('click', (event) => {
    if (!swallowsClick) return;
    // Every click until the tap's own (a site may click the link itself as the tap ends).
    if (event.isTrusted) swallowsClick = false;
    event.preventDefault();
    event.stopImmediatePropagation();
  }, true);
  document.addEventListener('pointerup', (event) => {
    if (!event.isTrusted) return;
    const start = down;
    down = null;
    if (!enabled || !start || !event.isPrimary) return;
    if (Math.hypot(event.clientX - start.x, event.clientY - start.y) > 10 || event.timeStamp - start.time > 500) return;
    if (event.target.closest?.(controls)) {
      // With a popup open, a link or button only closes it, instead of being followed.
      if (popupOpen()) {
        request++;
        swallowsClick = true;
        hide();
      }
      return;
    }
    // Another word replaces an open popup with its own (as in the apps); a tap that finds
    // nothing closes it (a miss, or no result).
    window.lookupBridge?.tapAt(event.clientX, event.clientY);
  }, true);
  document.addEventListener('pointercancel', (event) => { if (event.isTrusted) down = null; }, true);

  let host = null;
  let frame = null;
  let toast = null;
  let request = 0;

  window.lookupBridgePost = (message) => {
    if (message.kind === 'miss') return hide();
    if (message.kind !== 'tap') return;
    if (message.hover && typing()) return;
    // Pointing at English or a word with no entry leaves the popup that's open; only a tap closes it.
    if (japaneseOnly && !isJapaneseAt(message.text, message.offset)) return message.hover ? undefined : hide();
    const current = ++request;
    // The first lookup prepares the dictionaries, which can take a while.
    const slow = setTimeout(() => current === request && say('Looking up… (the first time prepares the dictionaries)'), 700);
    browser.runtime.sendMessage({
      action: 'lookup', text: message.text, offset: message.offset, title: document.title, url: location.href,
    }).then((response) => {
      clearTimeout(slow);
      if (current !== request) return;
      say(null);
      if (!response || response.error) {
        hide();
        say('Hiku: ' + (response?.error ?? 'no answer from the extension'), 4000);
        return;
      }
      if (!response.found) return message.hover ? undefined : hide();
      window.lookupBridge?.highlight(message.offset, response.matchLength);
      // Pages don't have the apps' highlight style; colour the marks directly.
      for (const mark of document.querySelectorAll('span.lookup-highlight')) {
        mark.style.setProperty('background-color', 'rgba(255, 204, 0, 0.45)', 'important');
        mark.style.setProperty('border-radius', '3px', 'important');
      }
      show(response.id, message.rect, response.stats);
    }, (error) => {
      clearTimeout(slow);
      say('Hiku: ' + error, 4000);
    });
  };

  /// Shown and at least partly on screen (one scrolled out of sight doesn't swallow a tap).
  function popupOpen() {
    if (!host || host.style.getPropertyValue('display') === 'none') return false;
    const box = host.getBoundingClientRect();
    return box.bottom > 0 && box.top < window.innerHeight && box.right > 0 && box.left < window.innerWidth;
  }

  function hide() {
    clearTimeout(leaving);
    leaving = null;
    pointerInside = false;
    window.lookupBridge?.clearHighlight();
    if (host) host.style.setProperty('display', 'none', 'important');
  }

  function important(rules) {
    return rules.map((rule) => rule + ' !important').join(';');
  }

  /// A small message at the bottom of the screen (nil hides it).
  function say(text, duration) {
    if (!toast) {
      toast = document.createElement('div');
      document.documentElement.append(toast);
    }
    if (!text) return toast.style.setProperty('display', 'none', 'important');
    toast.textContent = text;
    toast.setAttribute('style', important([
      'position:fixed', 'left:50%', 'bottom:24px', 'transform:translateX(-50%)', 'max-width:90vw',
      'padding:8px 14px', 'border-radius:10px', 'background:rgba(0,0,0,.8)', 'color:#fff',
      'font:14px -apple-system,sans-serif', 'z-index:2147483647', 'display:block',
    ]));
    if (duration) setTimeout(() => toast.textContent === text && say(null), duration);
  }

  /// What's behind the popup, blurred like the apps' lightest material (always full strength;
  /// Background Opacity is the tint the popup's page draws over it).
  function backdrop() {
    const dark = window.matchMedia('(prefers-color-scheme: dark)').matches;
    return `blur(18px) saturate(1.5) brightness(${dark ? 0.72 : 1.08})`;
  }

  /// The popup at `rect`'s word.
  function show(id, rect, stats) {
    if (!host) {
      host = document.createElement('div');
      const shadow = host.attachShadow({mode: 'closed'});
      frame = document.createElement('iframe');
      // No background of its own: the popup's page draws it at Settings ▸ Popup ▸ Background
      // Opacity, so the page behind shows through. The frame's color-scheme matches the
      // popup's (light dark), or Safari would paint the frame opaque.
      frame.setAttribute('style', 'border:0;width:100%;height:100%;border-radius:12px;background:transparent;color-scheme:light dark;');
      shadow.append(frame);
      document.documentElement.append(host);
      host.addEventListener('mouseenter', pointerEntered);
      host.addEventListener('mouseleave', pointerLeft);
    }
    // A new word's popup: the pointer is on the word, not in it yet.
    clearTimeout(leaving);
    leaving = null;
    pointerInside = false;
    const width = Math.min(420, window.innerWidth - 16);
    const height = Math.min(Math.round(window.innerHeight * 0.45), 420);
    const left = Math.max(8, Math.min(rect.x + window.scrollX - width / 2, window.scrollX + window.innerWidth - width - 8));
    const below = rect.y + rect.height + 8;
    const top = (below + height < window.innerHeight ? below : Math.max(8, rect.y - height - 8)) + window.scrollY;
    host.setAttribute('style', important([
      'position:absolute', `left:${left}px`, `top:${top}px`, `width:${width}px`, `height:${height}px`,
      'z-index:2147483647', 'display:block', 'box-shadow:0 6px 24px rgba(0,0,0,.35)', 'border-radius:12px',
      `-webkit-backdrop-filter:${backdrop()}`, `backdrop-filter:${backdrop()}`,
    ]));
    const query = stats ? '?' + new URLSearchParams(Object.entries(stats)).toString() : '';
    frame.src = browser.runtime.getURL('popup-frame.html') + query + '#' + id;
  }
})();
