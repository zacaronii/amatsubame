// Relays messages to the native side (Swift: dictionaries, lookup, audio, Anki) and keeps the
// last few popup documents for the popup frame to fetch. The page can't reach runtime
// messaging, so it can't put its own HTML into the extension's popup frame.
// Safari unloads this page between messages (it isn't persistent), so the documents are kept
// in session storage too (memory only, gone when Safari quits): the popup's Back still finds
// the one before after an unload.
const store = browser.storage.session ?? browser.storage.local;
const storeKey = 'popupDocuments';
let documents = null;

function loadDocuments() {
  documents ??= store.get(storeKey)
    .then((stored) => new Map(Array.isArray(stored?.[storeKey]) ? stored[storeKey] : []), () => new Map());
  return documents;
}

async function keep(id, html) {
  const kept = await loadDocuments();
  kept.set(id, html);
  while (kept.size > 8) kept.delete(kept.keys().next().value);
  await store.set({[storeKey]: [...kept]}).catch(() => {});
}

const native = (message) => browser.runtime.sendNativeMessage('com.amatsubame.hiku', message)
  .catch((error) => ({error: String(error)}));

browser.runtime.onMessage.addListener((message) => {
  switch (message?.action) {
    case 'popupDocument':
      return loadDocuments().then((kept) => ({html: kept.get(message.id) ?? null}));
    case 'lookup':
    case 'query':
      // The HTML stays here; the page only gets the id to open the popup frame with.
      return native(message).then(async (response) => {
        if (!response || response.error) return {error: response?.error ?? 'No answer from the app'};
        if (response.html) await keep(response.id, response.html);
        const {html, ...rest} = response;
        return rest;
      });
    case 'audio':
    case 'mine':
    case 'undo':
    case 'send':
    case 'status':
    case 'saveAnki':
    case 'marks':
    case 'wordStatus':
    case 'pointer':
      return native(message);
  }
});
