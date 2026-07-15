const sitesElement = document.querySelector('#sites');
const statusElement = document.querySelector('#status');
const dialog = document.querySelector('#site-dialog');
const form = document.querySelector('#site-form');
const dialogTitle = document.querySelector('#dialog-title');
const idInput = document.querySelector('#site-id');
const titleInput = document.querySelector('#site-title');
const urlInput = document.querySelector('#site-url');
const formError = document.querySelector('#form-error');
const saveButton = document.querySelector('#dialog-save');

let items = [];

function bridgeCall(method, argumentsValue = {}) {
  if (!window.gargantua?.call) {
    return Promise.reject(new Error('Gargantua APIに接続できません。'));
  }
  return window.gargantua.call(method, argumentsValue);
}

function itemInitial(title) {
  return Array.from(title.trim())[0]?.toLocaleUpperCase() || '•';
}

function makeControl(label, symbol, className, handler) {
  const button = document.createElement('button');
  button.type = 'button';
  button.className = `control-button ${className}`;
  button.setAttribute('aria-label', label);
  button.textContent = symbol;
  button.addEventListener('click', handler);
  return button;
}

function makeSite(item) {
  const wrapper = document.createElement('div');
  wrapper.className = 'site-item';

  const button = document.createElement('button');
  button.type = 'button';
  button.className = 'site-button';
  button.title = item.url;
  button.addEventListener('click', async () => {
    statusElement.textContent = '';
    try {
      await bridgeCall('launcher.open', { id: item.id });
    } catch (error) {
      statusElement.textContent = String(error);
    }
  });

  const icon = document.createElement('span');
  icon.className = 'site-icon';
  icon.setAttribute('aria-hidden', 'true');
  icon.textContent = itemInitial(item.title);
  const title = document.createElement('span');
  title.className = 'site-title';
  title.textContent = item.title;
  button.append(icon, title);

  const controls = document.createElement('div');
  controls.className = 'site-controls';
  controls.append(
    makeControl(`${item.title}を編集`, '✎', 'edit-button', () => openDialog(item)),
    makeControl(`${item.title}を削除`, '×', 'delete-button', () => deleteItem(item))
  );
  wrapper.append(button, controls);
  return wrapper;
}

function makeAddButton() {
  const button = document.createElement('button');
  button.type = 'button';
  button.className = 'add-button';
  button.addEventListener('click', () => openDialog());

  const icon = document.createElement('span');
  icon.className = 'add-icon';
  icon.setAttribute('aria-hidden', 'true');
  icon.textContent = '+';
  const title = document.createElement('span');
  title.className = 'site-title';
  title.textContent = 'サイトを追加';
  button.append(icon, title);
  return button;
}

function render() {
  sitesElement.replaceChildren(...items.map(makeSite), makeAddButton());
}

async function loadItems() {
  try {
    items = await bridgeCall('launcher.list');
    statusElement.textContent = '';
  } catch (error) {
    items = [];
    statusElement.textContent = String(error);
  }
  render();
}

function openDialog(item = null) {
  dialogTitle.textContent = item ? 'サイトを編集' : 'サイトを追加';
  idInput.value = item?.id || '';
  titleInput.value = item?.title || '';
  urlInput.value = item?.url || '';
  formError.textContent = '';
  saveButton.disabled = false;
  dialog.showModal();
  titleInput.focus();
}

function closeDialog() {
  dialog.close();
  form.reset();
  formError.textContent = '';
}

async function deleteItem(item) {
  if (!window.confirm(`「${item.title}」を削除しますか？`)) return;
  try {
    await bridgeCall('launcher.delete', { id: item.id });
    items = items.filter((candidate) => candidate.id !== item.id);
    render();
  } catch (error) {
    statusElement.textContent = String(error);
  }
}

document.querySelector('#dialog-close').addEventListener('click', closeDialog);
document.querySelector('#dialog-cancel').addEventListener('click', closeDialog);

form.addEventListener('submit', async (event) => {
  event.preventDefault();
  const title = titleInput.value.trim();
  const url = urlInput.value.trim();
  if (!title || !url) {
    formError.textContent = '名前とURLを入力してください。';
    return;
  }
  saveButton.disabled = true;
  formError.textContent = '';
  try {
    const argumentsValue = { title, url };
    if (idInput.value) argumentsValue.id = idInput.value;
    await bridgeCall('launcher.save', argumentsValue);
    closeDialog();
    await loadItems();
  } catch (error) {
    formError.textContent = String(error);
    saveButton.disabled = false;
  }
});

document.querySelector('#search-form').addEventListener('submit', async (event) => {
  event.preventDefault();
  const query = document.querySelector('#search-input').value.trim();
  if (!query) return;
  statusElement.textContent = '';
  try {
    await bridgeCall('launcher.navigate', { query });
  } catch (error) {
    statusElement.textContent = String(error);
  }
});

render();
loadItems();
