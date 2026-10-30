const status = document.querySelector('#status');
const open = document.querySelector('#open');
const capture = document.querySelector('#capture');
chrome.storage.local.get('capture').then(settings => { capture.checked = settings.capture ?? true; });
capture.addEventListener('change', () => chrome.storage.local.set({ capture: capture.checked }));
async function refresh() {
  try {
    const result = await chrome.runtime.sendMessage({ type: 'ping' });
    status.textContent = result.ok ? 'Connected' : "MDM isn't running";
    open.hidden = result.ok;
    return result.ok;
  } catch {
    status.textContent = "MDM isn't running";
    open.hidden = false;
    return false;
  }
}
open.addEventListener('click', async () => {
  open.disabled = true;
  await chrome.runtime.sendMessage({ type: 'open' });
  for (let attempt = 0; attempt < 6; attempt++) {
    await new Promise(resolve => setTimeout(resolve, 1000));
    if (await refresh()) break;
  }
  open.disabled = false;
});
refresh();
