document.querySelectorAll('[data-api]').forEach((button) => {
  button.addEventListener('click', async () => {
    const output = document.querySelector('#result');
    if (!window.gargantua?.call) {
      output.textContent = 'このプレビューには権限APIが接続されていません。';
      return;
    }
    try {
      const value = await window.gargantua.call(button.dataset.api, {});
      output.textContent = JSON.stringify(value, null, 2);
    } catch (error) {
      output.textContent = `許可されていない操作です: ${error}`;
    }
  });
});
