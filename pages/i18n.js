// English is the static fallback. Each newline corresponds to a <br> in the page.
const translations = {
  ja: {
    description: "Gargantua は、履歴やブックマークを端末に保存するローカルファーストのブラウザ。プロフィールで閲覧環境を分け、必要なデータだけをほかの端末と同期できます。",
    title: "Gargantua Browser — ローカルファーストのブラウザ",
    nav: "メイン",
    scroll: "特長を見る",
    featuresTitle: "Gargantua の特長",
    features: "特長",
    platforms: "対応OS",
    docs: "ドキュメント",
    lead: "履歴もブックマークも、あなたの手元に。\nアカウント不要のローカルファーストブラウザ。",
    getStarted: "使い始める",
    systems: "macOS、Windows、Linux、iOS、iPadOS、Android の対応状況",
    preview: "macOS 版の表示イメージ。プロフィールを仕事用に設定して、WebKit のタブでこのサイトを開いた様子",
    work: "仕事用",
    profilesTitle: "仕事とプライベートを分ける",
    profiles: "プロフィールごとにタブや履歴を管理。仕事のリンクは仕事用のプロフィールで開くように、URL ごとにルールを設定できます。",
    engineTitle: "タブごとにエンジンを選ぶ",
    engine: "Mac では、同じページを WebKit と Chromium で見比べられます。ログイン情報はエンジンごとに分かれます。",
    syncTitle: "必要なものだけを同期する",
    sync: "履歴やブックマークは端末内に保存。ほかの端末でも使いたいときは、同期する項目と保存先を自分で選べます。",
    platformsTitle: "使い始める",
    build: "現在はソースコードからビルドして試せます。\nお使いの OS の手順を GitHub でご覧ください。",
    macVersion: "14 以降",
    iosVersion: "17 以降",
    androidVersion: "8.0 以降",
    bonusTitle: "ブラックホールを観測する",
    bonus: "手前を横切る光も、ブラックホールの上下に回り込む光も、同じ降着円盤から届いています。",
    expand: "全画面で見る",
    viewer: "ブラックホールの観測",
    close: "拡大表示を閉じる",
    angle: "円盤を見下ろす角度",
    top: "ページの先頭へ",
    language: "表示言語",
  },
};

function pageLanguage(locale, preference) {
  if (preference === "en" || Object.hasOwn(translations, preference)) return preference;
  const language = (locale || "").trim().toLowerCase().split(/[-_]/)[0];
  return Object.hasOwn(translations, language) ? language : "en";
}

function setupLanguage(onChange) {
  const picker = document.getElementById("language");
  const storageKey = "gargantua.pages.language";
  let preference;
  try {
    preference = localStorage.getItem(storageKey);
  } catch {
    // Browsers can block storage, including when opening the local HTML file.
  }

  // Keep references to the text nodes. The lens later moves these nodes into
  // wrappers, and links and buttons must retain their SVGs and listeners.
  const bindings = [];
  for (const el of document.querySelectorAll("[data-i18n]")) {
    const nodes = [...el.childNodes].filter(node => node.nodeType === Node.TEXT_NODE && node.data.trim());
    bindings.push({ key: el.dataset.i18n, nodes, english: nodes.map(node => node.data) });
  }
  for (const attr of ["aria-label", "content"]) {
    const marker = "data-i18n-" + attr;
    for (const el of document.querySelectorAll("[" + marker + "]")) {
      bindings.push({ key: el.getAttribute(marker), nodes: [el.getAttributeNode(attr)], english: [el.getAttribute(attr)] });
    }
  }

  function applyLanguage() {
    const language = pageLanguage(navigator.language || navigator.languages?.[0], preference);
    picker.value = language;
    if (document.documentElement.lang === language) return;
    const messages = translations[language];
    for (const { key, nodes, english } of bindings) {
      const lines = messages?.[key]?.split("\n");
      nodes.forEach((node, i) => { node.nodeValue = lines?.[i] ?? english[i]; });
    }
    document.documentElement.lang = language;
    onChange();
  }

  picker.parentElement.hidden = false;
  applyLanguage();
  window.addEventListener("languagechange", applyLanguage);
  picker.addEventListener("change", () => {
    const top = picker.getBoundingClientRect().top;
    preference = picker.value;
    try {
      localStorage.setItem(storageKey, preference);
    } catch {
      // The current page still responds to the selection.
    }
    applyLanguage();
    // Reflow can change the total height of the translated sections.
    window.scrollBy({ top: picker.getBoundingClientRect().top - top, behavior: "instant" });
  });
}

if (typeof exports !== "undefined") {
  exports.pageLanguage = pageLanguage;
  exports.translations = translations;
}
