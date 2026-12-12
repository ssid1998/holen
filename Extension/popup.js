const status = document.querySelector('#status');
const openBtn = document.querySelector('#open');
const pairSection = document.querySelector('#pair-section');
const pairingCodeInput = document.querySelector('#pairing-code');
const pairBtn = document.querySelector('#pair-btn');
const pairError = document.querySelector('#pair-error');
const capture = document.querySelector('#capture');
const sourceApp = document.querySelector('#source-app');

chrome.storage.local.get(['capture', 'sourceAppOverride']).then(settings => {
  capture.checked = settings.capture ?? true;
  sourceApp.value = settings.sourceAppOverride || 'Auto';
});

capture.addEventListener('change', () => chrome.storage.local.set({ capture: capture.checked }));
sourceApp.addEventListener('change', () => chrome.storage.local.set({ sourceAppOverride: sourceApp.value }));

async function refresh() {
  try {
    const result = await chrome.runtime.sendMessage({ type: 'ping' });
    if (result.ok) {
      status.textContent = 'Connected';
      openBtn.hidden = true;
      pairSection.hidden = true;
      return true;
    }
    if (result.code === 'unpaired') {
      status.textContent = 'Pairing required';
      openBtn.hidden = true;
      pairSection.hidden = false;
      return false;
    }
    status.textContent = "Holen isn't running";
    openBtn.hidden = false;
    pairSection.hidden = true;
    return false;
  } catch {
    status.textContent = "Holen isn't running";
    openBtn.hidden = false;
    pairSection.hidden = true;
    return false;
  }
}

pairBtn.addEventListener('click', async () => {
  pairBtn.disabled = true;
  pairError.hidden = true;
  try {
    const result = await chrome.runtime.sendMessage({
      type: 'pair',
      pairingCode: pairingCodeInput.value,
    });
    if (result.ok) {
      pairingCodeInput.value = '';
      await refresh();
    } else {
      pairError.textContent = result.error || 'Pairing failed';
      pairError.hidden = false;
    }
  } catch {
    pairError.textContent = 'Could not reach Holen';
    pairError.hidden = false;
  }
  pairBtn.disabled = false;
});

openBtn.addEventListener('click', async () => {
  openBtn.disabled = true;
  await chrome.runtime.sendMessage({ type: 'open' });
  for (let attempt = 0; attempt < 6; attempt++) {
    await new Promise(resolve => setTimeout(resolve, 1000));
    if (await refresh()) break;
  }
  openBtn.disabled = false;
});

refresh();
