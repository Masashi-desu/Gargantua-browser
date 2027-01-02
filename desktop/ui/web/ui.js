// Bundled UI glue. Construct elements, bind trusted events and measure CSS
// rectangles. The role, operations and current objects come from Rust.
(() => {
  'use strict';
  const invoke = window.__TAURI__.core.invoke;
  const root = document.getElementById('app');
  const html = document.documentElement;
  const parts = new Map();
  // Each internal role reuses one WebView. Keep only local interaction state
  // for live tab IDs, never DOM nodes, host actions or previous permissions.
  const tabViews = new Map();
  let view;
  let composing = false;
  const icons = {
    newTab: 'M5 12h14M12 5v14',
    edit: 'M4 16L17 3l4 4L8 20l-5 1zM14 6l4 4',
    toggleTabs: 'M5 4h14q2 0 2 2v12q0 2-2 2H5q-2 0-2-2V6q0-2 2-2ZM9 4v16',
    close: 'M6 6l12 12M18 6L6 18',
    back: 'M20 12H4m7-7-7 7 7 7',
    forward: 'M4 12h16m-7-7 7 7-7 7',
    parent: 'M12 20V4m-7 7 7-7 7 7',
    reload: 'M20 11a8 8 0 1 0-1 5M20 4v7h-7',
    stop: 'M5 5h14v14H5z',
    agent: 'M12 2q0 10 10 10-10 0-10 10 0-10-10-10Q12 12 12 2ZM19 1v6m-3-3h6',
    directory: 'M3 7V5a1 1 0 0 1 1-1h6l2 3h8a1 1 0 0 1 1 1v10a2 2 0 0 1-2 2H5a2 2 0 0 1-2-2zM3 9h18',
    profile: 'M16 8a4 4 0 1 1-8 0 4 4 0 1 1 8 0M4 21a8 7 0 0 1 16 0',
    privateBrowsing: 'M7 10V7a5 5 0 0 1 10 0v3M6 10h12a2 2 0 0 1 2 2v7a2 2 0 0 1-2 2H6a2 2 0 0 1-2-2v-7a2 2 0 0 1 2-2ZM12 14v3',
    settings: 'M4 6h8m5 0h3M4 12h2m5 0h9M4 18h8m5 0h3M12 4h5v4h-5zM6 10h5v4H6zM12 16h5v4h-5z',
    browser: 'M22 12a10 10 0 1 1-20 0 10 10 0 0 1 20 0ZM2 12h20M12 2q-8 10 0 20 8-10 0-20Z',
    send: 'M21 3 3 10l8 3 3 8zM11 13 21 3',
    file: 'M5 2h9l5 5v15H5zM14 2v6h5M8 12h8M8 16h6',
    system: 'M3 4h18v13H3zM8 21h8M12 17v4',
    light: 'M16 12a4 4 0 1 1-8 0 4 4 0 0 1 8 0ZM12 2v2M12 20v2M2 12h2M20 12h2M5 5l1.5 1.5M17.5 17.5 19 19M5 19l1.5-1.5M17.5 6.5 19 5',
    dark: 'M20.8 14A9 9 0 0 1 10 3.2 9 9 0 1 0 20.8 14Z',
    palette: 'M12 2a10 10 0 1 0 0 20c5 0-3-7 4-7 10 0 6-13-4-13zM7 10h.2m4-4h.2M16 8h.2M6 14h.2',
    designs: 'M3 4h18v16H3zM3 9h18M9 9v11',
    import: 'M12 2v13m-5-5 5 5 5-5M4 15v5h16v-5',
    export: 'M12 15V2m-5 5 5-5 5 5M4 15v5h16v-5',
    conversation: 'M4 4h16v13h-9l-6 4v-4H4zM8 9h8m-8 4h5',
    recovery: 'M4 4v6h6M4 10a8 8 0 1 1 0 5M12 7v5l4 2',
    open: 'm9 5 7 7-7 7',
    launcher: 'M3 3h7v7H3zM14 3h7v7h-7zM3 14h7v7H3zM14 14h7v7h-7z',
    permissions: 'M12 2 4 5v6q0 7 8 11 8-4 8-11V5zM8 12l3 3 5-6',
    extensions: 'M4 4h6a2.5 2.5 0 1 1 5 0h5v6a2.5 2.5 0 1 1 0 5v5h-6a2.5 2.5 0 1 0-5 0H4v-6a2.5 2.5 0 1 0 0-5Z',
    routing: 'M3 12h4q3 0 5-4t5-3h4m-4-3 4 3-4 3M7 12q3 0 5 4t5 3h4m-4-3 4 3-4 3',
    bookmarks: 'M5 21V5q0-2 2-2h10q2 0 2 2v16l-7-5z',
    favorites: 'm12 2 3 6.5 7 1-5 5 1.2 7-6.2-3.3-6.2 3.3 1.2-7-5-5 7-1Z',
    database: 'M4 6a8 3 0 1 0 16 0 8 3 0 1 0-16 0v12a8 3 0 0 0 16 0V6M4 12a8 3 0 0 0 16 0',
    sync: 'M7 18a5 5 0 0 1-1-10 7 7 0 0 1 13 2 4 4 0 0 1-1 8ZM12 19v-8m-3 3 3-3 3 3',
    workspace: 'M3 7h18v13H3zM8 7V4h8v3M3 12q9 4 18 0M12 13v3',
    automation: 'M3 4h18v16H3zM7 9l3 3-3 3m6 0h4',
  };
  let state;
  let layoutKey;
  let renderId = 0;
  let dragging;
  let suppressClick = false;
  let measurement;
  let lastBounds;
  let revealedTab;

  function element(tag, className, text) {
    const node = document.createElement(tag);
    if (className) node.className = className;
    if (text != null) node.textContent = String(text);
    return node;
  }

  // Stable styling hooks independent of the controls' internal DOM.
  function part(name, node) {
    node.dataset.part = name;
    return node;
  }

  function icon(name) {
    const svg = document.createElementNS('http://www.w3.org/2000/svg', 'svg');
    const path = document.createElementNS(svg.namespaceURI, 'path');
    for (const [key, value] of Object.entries({viewBox:'0 0 24 24', fill:'none', stroke:'currentColor',
      'stroke-linejoin':'round', 'stroke-linecap':'round', 'stroke-width':'1.8', 'aria-hidden':'true'})) {
      svg.setAttribute(key, value);
    }
    path.setAttribute('d', icons[name] || icons.browser);
    svg.append(path);
    return svg;
  }

  function avatar(name, appearance, kind = 'avatar') {
    const initial = Array.from(name?.trim() || '?')[0].toUpperCase();
    const badge = part('avatar',element('span','',initial));
    badge.setAttribute('aria-hidden','true');
    const color = appearance?.colorHex;
    if (/^#[0-9a-f]{6}(?:[0-9a-f]{2})?$/i.test(color)) {
      badge.style.backgroundColor = color;
      const [r,g,b] = [1,3,5].map(i => parseInt(color.slice(i,i+2),16));
      if (r*299 + g*587 + b*114 > 150000) badge.style.color = '#151416';
    }
    if (appearance?.imageData) drawRaster(badge,appearance.imageData,kind);
    return badge;
  }

  function profileLabel(tag, name, appearance) {
    const label = element(tag,'profileName',name);
    label.prepend(avatar(name,appearance));
    return label;
  }

  function button(title, name, action, style = 'icon') {
    const node = element('button', style);
    node.type = 'button';
    node.title = title;
    node.setAttribute('aria-label', title);
    if (name) node.append(icon(name));
    if (style !== 'icon') node.append(part('label', element('span', 'truncate', title)));
    node.addEventListener('click', event => {
      if (event.isTrusted && !suppressClick) action(event);
    });
    return node;
  }

  function send(kind, values = {}) {
    if (state.sample) return;
    const action = {kind, epoch:state.epoch, ...values};
    return invoke(state.role + '_action', {action}).catch(refresh);
  }

  function group(children) {
    const row = element('div', 'actions');
    row.append(...children);
    return row;
  }

  function empty(name, text, hint) {
    const node = element('div', 'empty');
    node.append(icon(name), element('h2', '', text));
    if (hint) node.append(element('p', '', hint));
    return node;
  }

  function build({tag, class:classes, slot, children}) {
    const node = element(tag, classes);
    if (slot) {
      node.dataset.ui = slot;
      parts.set(slot, node);
    }
    node.append(...children.map(build));
    return node;
  }

  function fill(name, ...nodes) {
    parts.get(name)?.replaceChildren(...nodes);
  }

  // Geometry determines where to draw the drop indicator. The operation
  // still refers only to stable tab IDs and the host's current window order.
  function tabAxis(list) {
    const style = getComputedStyle(list);
    let vertical = style.flexDirection.startsWith('column');
    let reversed = style.flexDirection.endsWith('reverse') !== (!vertical && style.direction === 'rtl');
    const [a,b] = list.children;
    if (b) {
      const dx = b.offsetLeft - a.offsetLeft;
      const dy = b.offsetTop - a.offsetTop;
      if (dx || dy) {
        vertical = Math.abs(dy) > Math.abs(dx);
        reversed = (vertical ? dy : dx) < 0;
      }
    }
    const orientation = vertical ? 'vertical' : 'horizontal';
    list.setAttribute('aria-orientation', orientation);
    html.dataset.tabOrientation = orientation;
    return {vertical,reversed};
  }

  function tabKeys(node, tab, list) {
    node.addEventListener('keydown', event => {
      if (!event.isTrusted || event.metaKey || event.ctrlKey || event.isComposing) return;
      const {vertical,reversed} = tabAxis(list);
      const arrows = vertical ? ['ArrowUp','ArrowDown'] : ['ArrowLeft','ArrowRight'];
      const forward = event.key === arrows[1];
      if (event.altKey) {
        if (state.sample || !arrows.includes(event.key)) return;
        event.preventDefault();
        const ids = state.data.tabs.map(t => t.id);
        const at = ids.indexOf(tab.id);
        const next = forward !== reversed;
        if (at >= 0 && (next ? at < ids.length - 1 : at > 0)) {
          send('reorder',{id:tab.id,before:ids[at + (next ? 2 : -1)] || '',order:ids});
        }
        return;
      }
      if (event.shiftKey) return;
      const tabs = Array.from(list.querySelectorAll('[role=tab]'));
      const at = tabs.indexOf(node);
      let to;
      if (arrows.includes(event.key)) to = (at + (forward !== reversed ? 1 : -1) + tabs.length) % tabs.length;
      else if (event.key === 'Home' || event.key === 'End') to = (event.key === 'Home') !== reversed ? 0 : tabs.length - 1;
      else return;
      event.preventDefault();
      tabs[to].focus();
    });
  }

  function dragTab(node, tab, list) {
    node.addEventListener('pointerdown', event => {
      if (!event.isTrusted || event.button !== 0) return;
      suppressClick = false;
      dragging = {x:event.clientX, y:event.clientY, order:state.data.tabs.map(t => t.id), id:tab.id, start:state.epoch};
      node.setPointerCapture(event.pointerId);
    });
    node.addEventListener('pointermove', event => {
      if (!dragging || dragging.id !== tab.id || !node.hasPointerCapture(event.pointerId)) return;
      if (!suppressClick && Math.hypot(event.clientX - dragging.x, event.clientY - dragging.y) < 6) return;
      suppressClick = true;
      node.parentElement.dataset.dragging = '';
      const {vertical,reversed} = tabAxis(list);
      const point = vertical ? event.clientY : event.clientX;
      let nearest = Infinity;
      dragging.drop = null;
      for (const row of list.children) {
        delete row.dataset.drop;
        if (!dragging.order.includes(row.dataset.id) || row.dataset.id === tab.id) continue;
        const r = row.getBoundingClientRect();
        const distance = point - (vertical ? r.y + r.height / 2 : r.x + r.width / 2);
        if (Math.abs(distance) < nearest) {
          nearest = Math.abs(distance);
          dragging.drop = {row, after:(distance > 0) !== reversed, edge:distance > 0 ? 'after' : 'before'};
        }
      }
      const drop = dragging.drop;
      if (drop) drop.row.dataset.drop = drop.edge;
    });
    node.addEventListener('lostpointercapture', () => finish(false));
    node.addEventListener('pointerup', () => finish(true));
    function finish(commit) {
      if (!dragging || dragging.id !== tab.id) return;
      const {drop, order, start} = dragging;
      dragging = null;
      delete node.parentElement.dataset.dragging;
      if (drop) {
        delete drop.row.dataset.drop;
        if (commit && start === state.epoch) {
          const peers = order.filter(id => id !== tab.id);
          const before = peers[peers.indexOf(drop.row.dataset.id) + Number(drop.after)] || '';
          send('reorder', {id:tab.id, before, order});
        }
      }
      setTimeout(() => { suppressClick = false; }, 0);
    }
  }

  let openTarget;
  function tabActions(data) {
    // Older layouts with individual command slots keep their direct actions.
    const segmented = parts.has('openTab');
    const targets = [['newTab','ブラウザ'],['agent','エージェント'],['directory','ディレクトリ'],['settings','設定']]
      .filter(([key]) => parts.has(key) && (key !== 'agent' || data.canAgent));
    if (parts.has('agent')) parts.get('agent').hidden = !data.canAgent;
    const choices = new Map();
    function choose(key) {
      openTarget = key;
      for (const [id,control] of choices) control.setAttribute('aria-pressed',String(id === key));
      const label = targets.find(([id]) => id === key)[1];
      const open = parts.get('openTab').firstChild;
      open.title = label + 'を開く';
      open.setAttribute('aria-description',open.title);
    }
    for (const [key,title] of targets) {
      const label = segmented ? title : ({newTab:'新しいタブ',directory:'フォルダを開く'}[key] || title);
      const control = button(label,segmented && key === 'newTab' ? 'browser' : key,
        () => segmented ? choose(key) : send(key));
      if (!segmented && key === 'newTab') control.append(part('label',element('span','truncate',label)));
      if (key === 'settings' && data.pending) {
        control.dataset.pending = '';
        control.title = '設定（適用待ちのデザインがあります）';
        control.setAttribute('aria-label',control.title);
      }
      fill(key,control);
      choices.set(key,control);
    }
    if (!segmented) return;
    fill('openTab',button('開く','newTab',() => send(openTarget),'open'));
    const group = parts.get(targets[0][0]).parentElement;
    if ([...group.children].every(child => ['newTab','agent','directory','settings'].includes(child.dataset.ui))) {
      group.setAttribute('role','group');
      group.setAttribute('aria-label','開く対象');
    }
    choose(choices.has(openTarget) ? openTarget : targets[0][0]);
  }

  function shell(data, previous) {
    const list = parts.get('tabCollection');
    list.id = 'tabs';
    list.setAttribute('role', 'tablist');
    list.setAttribute('aria-label', 'タブ');
    html.dataset.tabsHidden = String(!!data.tabsHidden);
    if (parts.has('toggleTabs')) {
      const slot = parts.get('toggleTabs');
      if (!slot.firstChild) fill('toggleTabs',button('タブ一覧','toggleTabs',() => send('toggleTabs')));
      const toggle = slot.firstChild;
      toggle.title = data.tabsHidden ? 'タブ一覧を表示' : 'タブ一覧を隠す';
      toggle.setAttribute('aria-label',toggle.title);
      toggle.setAttribute('aria-expanded',String(!data.tabsHidden));
      toggle.setAttribute('aria-controls',list.id);
    }
    if (!previous || data.canAgent !== previous.canAgent || data.pending !== previous.pending) tabActions(data);
    const rebuild = !previous || data.selected !== previous.selected || data.tabs.length !== previous.tabs.length ||
      data.tabs.some(({id,title,kind},i) => {
        const old = previous.tabs[i];
        return old.id !== id || old.title !== title || old.kind !== kind;
      });
    if (rebuild) {
      if (dragging) { dragging = null; suppressClick = false; }
      const focused = list.contains(document.activeElement) ? document.activeElement : null;
      const focusId = focused?.parentElement.dataset.id;
      const tabs = data.tabs.map(tab => {
        const item = part('item', element('div', 'tab'));
        item.dataset.selected = String(tab.id === data.selected);
        item.dataset.id = tab.id;
        const select = button(tab.title || '新しいタブ', tab.kind, () => send('select', {id:tab.id}), 'select');
        select.setAttribute('role', 'tab');
        select.setAttribute('aria-selected', item.dataset.selected);
        select.tabIndex = tab.id === data.selected ? 0 : -1;
        select.querySelector('[data-part=label]').dataset.part = 'title';
        const close = part('close',button('タブを閉じる','close',() => send('close',{id:tab.id})));
        close.setAttribute('aria-label',(tab.title || '新しいタブ')+' のタブを閉じる');
        item.append(part('select', select),close);
        tabKeys(select, tab, list);
        if (!state.sample) dragTab(select, tab, list);
        return item;
      });
      list.replaceChildren(...tabs);
      if (focusId) {
        const same = tabs.find(row => row.dataset.id === focusId);
        const target = same?.querySelector(focused.dataset.part === 'close' ? '[data-part=close]' : '[role=tab]');
        (target || list.querySelector('[aria-selected=true]'))?.focus({preventScroll:true});
      }
      if (data.selected !== previous?.selected) revealedTab = null;
    }
    // An icon can arrive while dragging or using the keyboard. Leave the
    // controls in place and discard a decode if its old fallback was removed.
    data.tabs.forEach((tab,i) => {
      if (tab.kind !== 'browser' || (rebuild ? !tab.favicon : tab.favicon === previous.tabs[i].favicon)) return;
      const select = list.children[i].querySelector('[role=tab]');
      const fallback = icon('browser');
      select.firstElementChild.replaceWith(fallback);
      if (tab.favicon) drawRaster(fallback,tab.favicon,'favicon');
    });
    for (const [key, label] of [['back','戻る'],['forward','進む'],['reload',data.loading ? '停止' : '再読み込み']]) {
      const control = button(label, key === 'reload' && data.loading ? 'stop' : key, () => send(key));
      if (key === 'back') control.disabled = !data.canBack;
      if (key === 'forward') control.disabled = !data.canForward;
      fill(key, control);
    }
    if (!previous || data.private !== previous.private || data.profileName !== previous.profileName ||
        data.profileAvatar?.colorHex !== previous.profileAvatar?.colorHex ||
        data.profileAvatar?.imageData !== previous.profileAvatar?.imageData) {
      const name = data.private ? 'プライベート' : data.profileName || 'プロフィール';
      const profile = button(name, '', () => send('profile'), 'profile');
      profile.prepend(data.private ? icon('profile') : avatar(data.profileName,data.profileAvatar));
      fill('profile',profile);
    }
    if (parts.has('engine')) {
      const choose = element('select');
      choose.setAttribute('aria-label', '閲覧エンジン');
      for (const {id,title} of data.engines || []) {
        const option = element('option', '', title);
        option.value = id;
        option.selected = id === data.engine;
        choose.append(option);
      }
      choose.addEventListener('change', e => {
        if (e.isTrusted) send('engine', {id:choose.value});
        choose.value = data.engine;
      });
      parts.get('engine').hidden = !data.switching && (choose.length < 2 || data.mode !== 'browser');
      fill('engine', data.switching ? button('切替を中止', 'stop',
        () => send('cancelSwitch', {id:data.switching}), 'secondary') : choose);
    }
    fill('status', data.status || '');
    if (parts.has('status')) {
      const status = parts.get('status');
      status.hidden = !data.status;
      status.setAttribute('role', 'status');
      status.title = data.status || '';
    }
    if (!state.sample && data.home) {
      const start = element('div','start');
      start.append(icon('browser'), element('h1','',data.private ? 'プライベートブラウズ' : 'Gargantua'));
      const search = button('検索語、URL、ローカルパスを入力', 'address', () => send('address'), 'query');
      start.append(search);
      fill('content',start);
    } else if (!state.sample) fill('content');
    if (state.sample) {
      fill('address', 'https://example.org/');
      fill('content', empty('browser', 'Webページの表示領域'));
    }
    queueMeasurement();
  }

  // Only a trusted click on the built-in frame can issue a window command.
  // A theme cannot create command buttons or change the caption's hit areas.
  let caption;
  function windowAction(kind) {
    if (!state.sample) invoke('window_action', {kind, epoch:state.epoch}).catch(refresh);
  }

  function frame(separate) {
    const {left, right, height} = state.windowControls;
    const review = state.role === 'review';
    const gap = review ? 0 : 36;
    html.dataset.titlebar = separate ? 'separate' : 'unified';
    // The toggle sits next to the caption buttons, before the draggable space.
    html.style.setProperty('--window-controls-left', (separate ? 0 : left) + 'px');
    html.style.setProperty('--window-left', (!separate && left ? left + gap : 0) + 'px');
    html.style.setProperty('--window-right', (!separate && right ? right + gap : 0) + 'px');
    html.style.setProperty('--window-title-height', (separate ? height : 0) + 'px');
    if (state.features.nativeCaption) return;
    if (!caption) {
      const host = element('div');
      host.style.cssText = 'all:initial!important;position:fixed!important;inset:0 0 auto!important;' +
        'pointer-events:none!important;z-index:2147483647!important';
      host.inert = state.sample;
      caption = host.attachShadow({mode:'closed'});
      caption.append(document.getElementById('caption').content.cloneNode(true));
      document.body.append(host);
      for (const control of caption.querySelectorAll('button')) {
        control.title = control.getAttribute('aria-label');
        if (!state.sample) control.addEventListener('click', event => {
          if (event.isTrusted) windowAction(control.dataset.command);
        });
      }
    }
    caption.host.style.setProperty('height',height + 'px','important');
    caption.querySelector('header').classList.toggle('separate',separate);
    caption.querySelector('i').hidden = !left;
    const buttons = caption.querySelector('nav');
    buttons.hidden = !right;
    buttons.style.width = right + 'px';
    const title = caption.querySelector('strong');
    title.hidden = !separate;
    if (separate) {
      const {tabs,selected,private:isPrivate,profileName} = state.data;
      title.textContent = isPrivate ? 'プライベート — Gargantua' :
        ['Gargantua',profileName,tabs?.find(tab => tab.id === selected)?.title].filter(Boolean).join(' · ');
    }
  }

  let lastPress;
  document.addEventListener('mousedown', event => {
    if (!event.isTrusted || event.button !== 0 || !state || state.sample ||
        !['shell','review'].includes(state.role) || event.clientY >= state.windowControls.height ||
        event.target.closest('button,select,input,textarea,[data-ui]') || event.target === caption?.host) return;
    event.preventDefault();
    // An X11 move grab consumes mouseup, so WebKitGTK may restart its
    // click count at one even for the second press at the same point.
    const repeat = state.features.trackMoveClicks && lastPress && event.timeStamp - lastPress.time < 400 &&
      Math.hypot(event.screenX - lastPress.x, event.screenY - lastPress.y) < 5;
    const zoom = event.detail === 2 || repeat;
    lastPress = zoom ? null : {time:event.timeStamp, x:event.screenX, y:event.screenY};
    windowAction(zoom ? 'zoom' : 'drag');
  });

  function box(name) {
    const node = parts.get(name);
    const rect = node.getBoundingClientRect();
    let hidden = false;
    for (let item = node; item; item = item.parentElement) {
      const style = getComputedStyle(item);
      if (style.visibility !== 'visible' || Number(style.opacity) < .3) hidden = true;
    }
    return {x:rect.left, y:rect.top, width:hidden ? 0 : rect.width, height:rect.height};
  }

  function fitFrame() {
    const mode = getComputedStyle(html).getPropertyValue('--window-titlebar').trim();
    // Old complete themes have no frame setting. A CSS-only override can
    // also move controls into the space reserved by the current template.
    let separate = mode !== 'auto' && mode !== 'unified';
    frame(separate);
    if (mode === 'auto') {
      const {left, right, height} = state.windowControls;
      for (const [name, node] of parts) {
        if (name === 'status') continue;
        const r = node.getBoundingClientRect();
        if (r.width && r.height && r.top < height - .5 &&
            (r.left < left - .5 || r.right > innerWidth - right + .5)) {
          separate = true;
          frame(true);
          break;
        }
      }
    }
    return separate;
  }

  // Resolve custom properties through the browser's CSS cascade. A named
  // color, #abc, hsl() or var() must not turn into black in a color input.
  function rgb(value) {
    const match = value.match(/^rgb\((\d+), (\d+), (\d+)\)$/);
    if (match) return match.slice(1).map(Number);
    const pixel = document.createElement('canvas');
    pixel.width = pixel.height = 1;
    const context = pixel.getContext('2d');
    if (!context) return null;
    context.fillStyle = 'transparent';
    context.fillStyle = value;
    context.fillRect(0, 0, 1, 1);
    const [r,g,b,a] = context.getImageData(0, 0, 1, 1).data;
    return a === 255 ? [r,g,b] : null;
  }

  function paletteColors() {
    const probe = element('span');
    probe.hidden = true;
    probe.style.cssText = 'color:var(--text)!important;background-color:var(--surface)!important;' +
      'border-top-color:var(--accent)!important';
    document.body.append(probe);
    const colors = getComputedStyle(probe);
    const result = {accent:rgb(colors.borderTopColor), surface:rgb(colors.backgroundColor), text:rgb(colors.color)};
    probe.remove();
    return result;
  }

  function queueMeasurement() {
    if (state?.role !== 'shell' || measurement) return;
    // WKWebView pauses animation frames when its window is on another Space.
    // A microtask coalesces the DOM update even before the first visible frame.
    measurement = true;
    queueMicrotask(() => {
      measurement = null;
      if (state?.role !== 'shell' || innerWidth < 200 || innerHeight < 150) return;
      const list = parts.get('tabCollection');
      const {vertical} = tabAxis(list);
      const separate = fitFrame();
      // The final scrollport depends on the title insets, status, new-tab
      // button and orientation. Keep manual scrolling until it changes.
      const reveal = [state.data.selected,vertical,list.clientWidth,list.clientHeight].join('/');
      if (revealedTab !== reveal) {
        revealedTab = reveal;
        list.querySelector('[data-selected="true"]')?.scrollIntoView({block:'nearest', inline:'nearest'});
      }
      const shellRegions = [...parts.keys()].filter(key =>
        !['address','content','settings','tabCollection','toggleTabs'].includes(key));
      const geometry = {viewport:{x:0, y:0, width:innerWidth, height:innerHeight}, separate,
        tabsHidden:!!state.data.tabsHidden, tabToggle:parts.has('toggleTabs') ? box('toggleTabs') : null,
        addressColor:rgb(getComputedStyle(parts.get('address')).backgroundColor),
        launcher:state.features.launcherColors
          ? {dark:html.dataset.theme === 'dark', ...paletteColors()} : null,
        controls:shellRegions.map(box).filter(r => r.width > 0 && r.height > 0),
        address:box('address'), content:box('content'), settings:box('settings'), tabs:box('tabCollection')};
      const args = {epoch:state.epoch, geometry};
      const key = JSON.stringify(args);
      if (key === lastBounds) return;
      lastBounds = key;
      invoke('measure', args).catch(error => {
        lastBounds = null;
        if (error === 'resize') setTimeout(queueMeasurement, 90);
      });
    });
  }

  function agentModel(data, previous) {
    if (!parts.has('model')) parts.get('composer').before(build({tag:'div',slot:'model',children:[]}));
    const slot = parts.get('model');
    slot.hidden = !data.models?.length;
    if (slot.hidden) return slot.replaceChildren();
    if (previous?.session === data.session && data.model === previous.model &&
        previous.canChooseModel === data.canChooseModel && JSON.stringify(previous.models) === JSON.stringify(data.models)) return;
    const picker = part('modelPicker',element('select'));
    picker.setAttribute('aria-label','会話のモデル');
    picker.disabled = !data.canChooseModel;
    const search = part('modelFilter',element('input'));
    search.type = 'search';
    search.placeholder = 'モデル名、提供元、ID';
    search.setAttribute('aria-label','モデルを絞り込む');
    search.hidden = data.models.length < 8 && !data.models.some(item => item.provider);
    search.disabled = picker.disabled;
    function options() {
      const terms = search.value.toLowerCase().split(/\s+/).filter(Boolean);
      const providers = new Map();
      picker.replaceChildren();
      for (const item of data.models) {
        const text = [item.id,item.title,item.provider].join(' ').toLowerCase().replace(/\d+(?:\.\d+)?b\b/g,' $&');
        if (item.id && !terms.every(t => /^\d.*b$/.test(t) ? text.includes(' '+t) : text.includes(t))) continue;
        if (item.provider && !providers.has(item.provider)) {
          const group = element('optgroup');
          group.label = item.provider;
          picker.append(group);
          providers.set(item.provider,group);
        }
        const label = item.provider ? item.provider+' · '+item.title : item.title;
        (providers.get(item.provider) || picker).append(new Option(label,item.id));
      }
      picker.value = data.model;
      if (picker.selectedIndex < 0) picker.selectedIndex = 0;
    }
    search.addEventListener('input',options);
    picker.addEventListener('change', event => {
      const id = picker.value;
      picker.value = data.model;
      if (event.isTrusted) send('chooseModel',{id});
    });
    options();
    fill('model',search,picker);
  }

  function agentProvider(data) {
    const picker = part('providerPicker',element('select'));
    picker.setAttribute('aria-label','ハーネス');
    picker.disabled = !data.canChooseProvider;
    for (const provider of data.providers || []) picker.append(new Option(provider.title,provider.id));
    picker.value = data.provider;
    picker.hidden = !picker.options.length;
    picker.addEventListener('change',event => {
      const id = picker.value;
      picker.value = data.provider;
      if (event.isTrusted) send('chooseProvider',{id});
    });
    return picker;
  }

  function agent(data, previous) {
    agentModel(data,previous);
    const session = data.session || '';
    const conversations = (data.items || []).map(item => {
      const project = item.kind === 'project';
      const row = part(project ? 'project' : 'conversation',button(item.title || '新しい会話',
        project ? 'newTab' : 'conversation', () => send('conversation', {id:item.id}), 'conversationItem'));
      if (project) row.setAttribute('aria-label',item.title+' で新しい会話を開始');
      row.setAttribute('aria-current', String(item.id === session));
      return row;
    });
    if (data.canLoadMore) conversations.push(part('moreConversations',
      button('さらに読み込む',null,() => send('loadMore'),'secondary')));
    fill('conversations', button('新しい会話','newTab',() => send('newConversation'),'primary'),
      element('h3', '', '会話'), ...conversations);
    const tools = [button('更新', 'reload', () => send('refreshAgent')), button('エージェント設定','settings',() => send('manageAgent'))];
    const review = data.canReviewApproval && part('reviewApproval',
      button('承認内容を確認',null,() => send('reviewApproval'),'primary'));
    if (review && parts.has('agentTools')) tools.unshift(review);
    const picker = agentProvider(data);
    const heading = [element('h2', 'truncate', data.title || 'エージェント'),group(tools)];
    if (parts.has('provider')) fill('provider',picker);
    else if (parts.has('agentTools')) heading.unshift(picker);
    else {
      parts.get('composer').before(build({tag:'div',slot:'provider',children:[]}));
      fill('provider',picker);
    }
    fill('agentTools', ...heading);
    const thread = parts.get('thread');
    thread.setAttribute('role', 'log');
    const sameSession = previous?.session === session;
    const restoreScroll = !previous && view.session === session && view.threadScroll != null;
    view.session = session;
    const stick = !sameSession || thread.scrollHeight - thread.scrollTop - thread.clientHeight < 52;
    const added = (data.messages?.length || 0) - (previous?.messages?.length || 0);
    const prepended = sameSession && added > 0 && previous.messages?.length &&
      JSON.stringify(previous.messages) === JSON.stringify(data.messages.slice(added));
    if (!sameSession || previous.canLoadEarlier !== data.canLoadEarlier || previous.canSend !== data.canSend ||
        previous.canReviewApproval !== data.canReviewApproval || JSON.stringify(previous.messages) !== JSON.stringify(data.messages)) {
      const offset = thread.scrollHeight - thread.scrollTop;
      const actions = [];
      if (review && !parts.has('agentTools')) actions.push(review);
      if (data.canLoadEarlier) actions.push(part('earlierMessages',
        button('以前のメッセージを読み込む',null,() => send('loadEarlier'),'secondary')));
      const messages = (data.messages || []).map(message => {
        const node = part('message', element('article', 'message'));
        const user = message.role === 'user';
        node.dataset.author = user ? 'user' : 'assistant';
        node.append(part('author', element('h3', '', user ? 'あなた' : 'エージェント')), part('text', element('p', '', message.text)));
        return node;
      });
      fill('thread', ...actions, ...(messages.length ? messages : [empty('agent', 'どんなことを手伝いましょうか',
        data.canSend ? 'メッセージを入力して会話を始めましょう。' : 'エージェントの設定やプロジェクトを確認してください。')]));
      if (restoreScroll) thread.scrollTop = view.threadScroll;
      else if (prepended) thread.scrollTop = thread.scrollHeight - offset;
      else if (stick) thread.scrollTop = thread.scrollHeight;
    }
    fill('activity', element('p', '', data.status || ''));
    let form = parts.get('composer').querySelector('form');
    if (!form) {
      form = element('form');
      const input = part('input', element('textarea'));
      input.setAttribute('aria-label', 'メッセージ');
      input.placeholder = 'メッセージを入力';
      input.maxLength = 65536;
      input.addEventListener('input', () => {
        view.submittedFrom = undefined;
        view.drafts.set(state.data.session || '', input.value);
      });
      input.addEventListener('keydown', event => {
        if (event.isTrusted && !event.isComposing && event.key === 'Enter' && (event.ctrlKey || event.metaKey)) {
          event.preventDefault();
          if (state.data.canSend) sendMessage();
        }
      });
      form.append(input);
      fill('composer', form);
    }
    const field = form.firstElementChild;
    if (!previous || previous.session !== session) field.value = view.drafts.get(session) || '';
    function sendMessage() {
      const input = parts.get('composer').querySelector('textarea');
      if (!input.value.trim() || !state.data.canSend) return;
      view.submittedFrom = state.data.session;
      send('send', {value:input.value});
    }
    // Only a host-confirmed message clears a draft. A denied confirmation,
    // an IPC failure or a provider error leaves the user's input in place.
    const latest = (data.messages || []).filter(item => item.role === 'user').at(-1);
    if (latest && previous && view.submittedFrom === previous.session && added > 0 && !prepended) {
      // The first accepted message gives a new conversation its permanent ID.
      const origin = previous.session;
      const sent = view.drafts.get(origin);
      if ((origin === session || origin === data.draftSession) && sent && latest.text.trim() === sent.trim()) {
        view.submittedFrom = undefined;
        view.drafts.delete(origin);
        if (origin === session && field.value === sent) field.value = '';
      }
    }
    // History may contain identical text even when the user did not submit it.
    if (!sameSession) view.submittedFrom = undefined;
    form.querySelector('button')?.remove();
    const submit = data.canStop ? button('停止','stop',() => send('stop'),'secondary') : button('送信','send',sendMessage,'primary');
    submit.disabled = !data.canStop && !data.canSend;
    form.append(part(data.canStop ? 'stop' : 'send', submit));
  }

  // Decode only raster bytes. A local document never becomes an iframe,
  // image URL, HTML fragment, or a navigation of the trusted webview.
  async function drawRaster(node, data, kind = 'preview') {
    try {
      if (kind !== 'preview' && (!data.startsWith('iVBORw0KGgo') ||
          data.length > (kind === 'favicon' ? 44000 : 2000000))) return;
      const binary = atob(data);
      const bytes = new Uint8Array(binary.length);
      for (let i = 0; i < bytes.length; ++i) bytes[i] = binary.charCodeAt(i);
      if (!/^(?:\x89PNG|\xff\xd8\xff|GIF8|BM|RIFF....WEBP|....ftypavi[fs])/s.test(binary)) return;
      if (kind === 'favicon') {
        const header = new DataView(bytes.buffer);
        if (header.getUint32(16) > 128 || header.getUint32(20) > 128) return;
      }
      const image = await createImageBitmap(new Blob([bytes]));
      try {
        if (!node.isConnected || !image.width || !image.height) return;
        const limit = kind === 'preview' ? 4096 : kind === 'avatarSource' || kind === 'avatarPreview' ? 384 : 64;
        const scale = Math.min(1, limit / Math.max(image.width,image.height));
        if (kind === 'avatarSource') {
          // The mask stays fixed while the source moves beneath it.
          const ratio = Math.min(image.width,image.height) / Math.max(image.width,image.height);
          node.style.setProperty('--avatar-diameter', (ratio * 100) + '%');
        }
        const canvas = part(kind === 'favicon' ? 'favicon' : 'image',element('canvas'));
        if (kind === 'favicon') canvas.setAttribute('aria-hidden','true');
        if (kind === 'preview') {
          canvas.setAttribute('role','img');
          canvas.setAttribute('aria-label','画像のプレビュー');
        }
        canvas.width = Math.max(1,Math.round(image.width * scale));
        canvas.height = Math.max(1,Math.round(image.height * scale));
        canvas.getContext('2d').drawImage(image,0,0,canvas.width,canvas.height);
        if (kind === 'favicon') node.replaceWith(canvas);
        else node.replaceChildren(canvas);
      } finally { image.close(); }
    } catch { /* Keep the host's plain text fallback for malformed images. */ }
  }

  function directory(data) {
    const parent = button('親フォルダ', 'parent', () => send('parent'));
    parent.disabled = !data.canParent;
    fill('parent', parent);
    function context(node, kind, id) {
      node.addEventListener('contextmenu', event => {
        event.preventDefault();
        if (event.isTrusted) send(kind, {id});
      });
      return node;
    }
    const crumbs = [];
    for (const item of data.crumbs || []) {
      if (crumbs.length) crumbs.push(element('span','','›'));
      crumbs.push(context(button(item.name, '', () => send('crumb', {id:item.id}), 'crumb'), 'crumbMenu', item.id));
    }
    fill('breadcrumbs', ...crumbs);
    const title = element('h1', 'truncate', data.title || 'フォルダ');
    fill('location',title);
    const list = parts.get('entries');
    const summary = parts.get('summary');
    if (data.preview != null && !parts.has('filePreview')) {
      list.after(build({tag:'article',slot:'filePreview',children:[]}));
    }
    const preview = parts.get('filePreview');
    list.hidden = data.preview != null;
    if (preview) {
      preview.hidden = !list.hidden;
      const content = part('preview',element('div'));
      content.append(element('pre','',data.preview || ''));
      const file = data.crumbs?.at(-1);
      if (file?.file) context(content,'crumbMenu',file.id);
      fill('filePreview',content);
      if (data.hasDetail && data.detailTitle) preview.prepend(button(data.detailTitle, 'file', () => send('detail'), 'secondary'));
      if (data.raster) drawRaster(content,data.raster);
    }
    const entries = (data.items || []).map(item => {
      const open = () => send('entry',{id:item.id});
      const row = button(item.name, item.folder ? 'directory' : 'file', event => {
        if (!data.openOnDoubleClick || event.detail === 0 || event.detail === 2) return open();
        for (const selected of list.querySelectorAll('[aria-selected]')) selected.removeAttribute('aria-selected');
        event.currentTarget.setAttribute('aria-selected','true');
      }, 'entry');
      row.dataset.folder = String(!!item.folder);
      row.dataset.part = 'entry';
      row.append(part('detail', element('small', '', item.detail || '')));
      return context(row, 'entryMenu', item.id);
    });
    const filter = part('input', element('input'));
    filter.type = 'search';
    filter.placeholder = '項目を絞り込む';
    filter.setAttribute('aria-label', filter.placeholder);
    function display() {
      const query = filter.value.trim().toLocaleLowerCase();
      const visible = entries.filter(row => row.title.toLocaleLowerCase().includes(query));
      list.replaceChildren(...(visible.length ? visible : [empty('directory',query ? '一致する項目はありません' : '項目がありません')]));
      summary?.replaceChildren(data.error || (query ? visible.length + '項目' : data.summary ?? entries.length + '項目'));
    }
    // Different tabs can have the same folder revision. Save only local,
    // transient interaction state, scoped to the tab and the current listing.
    if (!view.listing || view.listing.revision !== data.revision) {
      view.listing = {revision:data.revision, text:'', scroll:0};
    }
    const current = view.listing;
    filter.value = current.text;
    filter.addEventListener('input', () => { current.text = filter.value; display(); });
    list.onscroll = () => { current.scroll = list.scrollTop; };
    filter.hidden = list.hidden;
    fill('filter',filter);
    display();
    list.scrollTop = current.scroll;
  }

  const systemDark = matchMedia('(prefers-color-scheme: dark)');
  const appearances = {system:'システム', dark:'ナイトモード', light:'ライトモード'};

  // Each preset uses the same six values as the preview action: accent,
  // surface and text for light, then dark. Keep the former theme's primary
  // and secondary colors as accents against readable, tinted neutrals.
  const paletteThemes = [
    ['gargantua','ガルガンチュア','#8b441b #faf9f7 #33302f #efbf94 #07080b #dcdbdd'],
    ['graphite','グラファイト','#505154 #f8f8f9 #303134 #a8c5f4 #101114 #dedfe2'],
    ['blue','ブルー','#2d568e #f5f8fc #233044 #afcbfa #0c1320 #dce5f4'],
    ['slate','スレート','#465570 #f6f7fa #2c3444 #b7c6e3 #111620 #dfe4ed'],
    ['steel','スチール','#435759 #f5f8f8 #293536 #c0d3d5 #101718 #dce5e6'],
    ['teal','ティール','#00665c #f2f9f8 #203633 #78d5ce #091a19 #d7eae7'],
    ['forest','フォレスト','#225a1c #f5f9f3 #253720 #a7da96 #0e190d #dcead7'],
    ['sage','セージ','#475643 #f7f8f4 #30372c #c4d0bb #141912 #e0e7dc'],
    ['gold','ゴールド','#655600 #fbf9f0 #39341d #e8d36b #1b180b #ede7d1'],
    ['orange','オレンジ','#894300 #fff7f0 #402d21 #ffb482 #20140d #f2e2d6'],
    ['sand','サンド','#684b3d #faf7f4 #392f2b #dfc0af #1b1512 #ebe1dc'],
    ['berry','ベリー','#87344c #fdf5f7 #402732 #f5a9bc #1f1016 #f2dce3'],
    ['rose','ローズ','#684f53 #fbf6f7 #392e30 #ddbfc5 #1b1316 #ebdfe2'],
    ['plum','プラム','#713873 #fbf5fb #3b293c #eaa6e8 #1c101d #eddcef'],
    ['violet','バイオレット','#584188 #f8f6fc #322a42 #c8aefa #161022 #e6dff4'],
  ];

  function syncAppearance() {
    const preference = state.appearance || 'system';
    const theme = preference === 'system' ? (systemDark.matches ? 'dark' : 'light') : preference;
    html.dataset.theme = theme;
    html.dataset.appearance = preference;
    if (state.role === 'settings') {
      const gallery = state.sample && state.data.components;
      if (gallery) {
        for (const host of root.querySelectorAll('[data-component-surface]')) {
          const surface = host.shadowRoot.querySelector('html');
          surface.dataset.theme = theme;
          surface.dataset.appearance = preference;
        }
      }
      for (const choice of root.querySelectorAll('button[data-appearance]')) {
        // Initialize the example once. The toolbar changes the preview, not its controls.
        if (gallery && choice.hasAttribute('aria-pressed')) continue;
        choice.setAttribute('aria-pressed', String(choice.dataset.appearance === preference));
      }
    }
  }

  // Read both cascades synchronously in Settings, including hand-written CSS.
  // Only the current selection is painted, and no second document is needed.
  function paletteEditor(data, heading, control) {
    const panel = parts.get('palette');
    if (!panel || panel.childElementCount) return;
    const header = element('div','themeSelection');
    const title = heading('palette','テーマ');
    title.id = 'themeTitle';
    const picker = part('themePicker',element('select'));
    picker.setAttribute('aria-labelledby',title.id);
    for (const [id,name] of paletteThemes) picker.append(new Option(name,id));
    picker.append(new Option('カスタム','custom'));
    header.append(title,picker);

    const modeTitle = element('h3','','表示モード');
    modeTitle.id = 'appearanceTitle';
    const choices = group(Object.entries(appearances).map(([name,title]) => {
      const choice = button(title, name, () => send('appearance',{id:name}), 'secondary');
      choice.dataset.appearance = name;
      return choice;
    }));
    choices.classList.add('appearances');
    choices.setAttribute('role', 'group');
    choices.setAttribute('aria-labelledby',modeTitle.id);

    const sets = element('div','colorSets');
    const inputs = [];
    for (const theme of ['light','dark']) {
      html.dataset.theme = theme;
      const colors = paletteColors();
      const set = element('fieldset');
      set.dataset.palette = theme;
      const legend = element('legend');
      legend.append(icon(theme), appearances[theme]);
      const swatches = element('div','swatches');
      for (const [name,title] of [['accent','アクセント'],['surface','背景'],['text','文字']]) {
        const label = part(name, element('label','swatch'));
        const input = element('input');
        input.type = 'color';
        input.setAttribute('aria-label', appearances[theme] + 'の' + title);
        if (colors[name]) input.value = '#' + colors[name].map(v => v.toString(16).padStart(2,'0')).join('');
        label.append(input, title);
        inputs.push(input);
        swatches.append(label);
      }
      set.append(legend,swatches);
      sets.append(set);
    }

    // A draft belongs to one tab and design revision. After apply/import,
    // identify the preset from the actual CSS, without a second saved preference.
    const read = () => inputs.map(input => input.value).join(' ');
    const match = value => paletteThemes.find(([,,colors]) => colors === value)?.[0] || 'custom';
    const initial = read();
    if (view.paletteDraft?.version !== state.version || view.paletteDraft?.initial !== initial) {
      view.paletteDraft = {version:state.version, initial, value:initial, theme:match(initial)};
    }
    const draft = view.paletteDraft;
    function showColors() {
      const colors = draft.value.split(' ');
      inputs.forEach((input,i) => { input.value = colors[i]; });
      picker.value = draft.theme;
    }
    showColors();
    picker.addEventListener('change', () => {
      if (draft.theme === 'custom') draft.custom = draft.value;
      draft.theme = picker.value;
      draft.value = paletteThemes.find(([id]) => id === picker.value)?.[2] || draft.custom || draft.value;
      showColors();
    });
    sets.addEventListener('input', () => {
      draft.value = read();
      draft.theme = match(draft.value);
      picker.value = draft.theme;
    });
    fill('palette', header, modeTitle, choices, element('h3','','配色'), sets);
    if (data.hasColors) panel.append(group([control('配色の上書きを解除','clearPalette','recovery')]));
    syncAppearance();
  }

  // A single renderer for all host-provided settings. Text and option labels
  // never become markup. The host binds each control to the displayed revision.
  const pageSlots = ['pageNavigation','pageTitle','pageSummary','pageFilter','pageContent'];
  const designSlots = ['palette','designs','recovery'];
  const globalSettings = new Set(['profiles','packages','routing','files','sync','providers','editor','automation']);
  let currentPage;

  function scopeOf(page) {
    // Nested routes such as sync/devices belong to the same scope as their parent.
    return globalSettings.has(page.split('/')[0]) ? 'global' : 'profile';
  }

  function selectScope(scope) {
    if (view.settingsScope !== scope) view.pageScroll.delete('overview');
    view.settingsScope = scope;
    html.dataset.scope = scope;
  }

  function settingsLayout(page) {
    if (currentPage != null) view.pageScroll.set(currentPage, root.scrollTop);
    selectScope(page ? scopeOf(page) : view.settingsScope);
    // Even a minimal legacy design must offer a way into and out of each page.
    for (const slot of ['profile','preferences','sections',...pageSlots]) {
      if (parts.has(slot)) continue;
      const node = build({tag:'div',slot,children:[]});
      if (slot === 'pageContent') parts.get('pageFilter').after(node);
      else if (slot === 'profile' && parts.has('preferences')) parts.get('preferences').before(node);
      else parts.get('palette').before(node);
    }
    for (const [name, node] of parts) {
      node.hidden = designSlots.includes(name) ? page !== 'design' : pageSlots.includes(name) !== !!page;
      if (!page && pageSlots.includes(name)) node.replaceChildren();
    }
    html.dataset.page = page || 'overview';
    currentPage = page || 'overview';
  }

  // The host decides which routes exist. Use the same categories for the
  // overview and the page switcher, irrespective of host order or language.
  const settingsCategories = [
    ['general','一般',[
      ['profile','profile','名前の変更とプロフィール ID の確認'],
      ['profiles','profile','切り替え・追加・削除・プライベート閲覧'],
      ['design','palette','テーマ・表示モード・配色・デザインの変更'],
      ['launcher','launcher','新しいタブの表示と保存場所'],
    ]],
    ['browsing','閲覧と権限',[
      ['browser','browser','Web ページの表示に使うエンジン'],
      ['permissions','permissions','サイトとランチャーに許可する操作'],
      ['extensions','extensions','このプロフィールでの利用と権限'],
      ['packages','extensions','パッケージの取り込みとアンインストール'],
      ['routing','routing','リンクを開くプロフィールの指定'],
    ]],
    ['data','データとファイル',[
      ['bookmarks','bookmarks','保存したページとフォルダ'],
      ['favorites','favorites','よく使うページ'],
      ['activity','recovery','閲覧したページの記録'],
      ['downloads','import','ダウンロードしたファイル'],
      ['files','directory','隠しファイルの表示'],
      ['database','database','テーブルの定義とリレーション'],
    ]],
    ['connections','同期と連携',[
      ['sync','sync','端末の接続と同期する項目'],
      ['providers','agent','ハーネスの設定とモデルの選択'],
      ['workspace','workspace','フォルダへのアクセス許可'],
      ['editor','workspace','OpenVSCode Server の実行ファイル'],
      ['automation','automation','ローカル API・CLI・MCP'],
    ]],
  ];

  function settingsMenu(prefs) {
    const available = new Map((prefs.sections || []).map(item => [item.id,item.title]));
    return settingsCategories.map(([id,title,entries]) => ({
      id, title, items:entries.filter(([key]) => available.has(key) && scopeOf(key) === view.settingsScope)
        .map(([id,symbol,detail]) => ({id,title:available.get(id),symbol,detail})),
    }));
  }

  function segmentedPicker(name, title, value, options, choose, disabled = false) {
    const picker = element('div');
    picker.setAttribute('role','radiogroup');
    picker.setAttribute('aria-label',title);
    for (const option of options) {
      const label = element('label');
      label.title = option.title;
      const input = element('input');
      input.type = 'radio';
      input.name = name;
      input.value = option.id;
      input.checked = option.id === value;
      input.disabled = disabled || !!option.disabled;
      input.addEventListener('change', event => {
        if (event.isTrusted && input.checked) choose(option.id);
      });
      const segment = element('span');
      if (option.badge) segment.append(option.badge);
      segment.append(part('label',element('span','truncate',option.title)));
      label.append(input,segment);
      picker.append(label);
    }
    return picker;
  }

  function settingsOverview(data, prefs) {
    const picker = segmentedPicker('settingsScope','設定の対象',view.settingsScope,[
      {id:'profile',title:data.profileName || 'プロフィール',badge:avatar(data.profileName,data.profileAvatar)},
      {id:'global',title:'グローバル',badge:icon('browser')},
    ],scope => {
      selectScope(scope);
      settingsDestinations(data,prefs);
      root.scrollTop = 0;
    });
    fill('profile',element('h1','','設定'),part('scopePicker',picker));
    settingsDestinations(data,prefs);
    fill('about','Gargantua');
  }

  function settingsDestinations(data, prefs) {
    const categories = settingsMenu(prefs).map(({id,title,items}) => {
      if (!items.length) return null;
      const category = part('category',element('div'));
      category.dataset.group = id;
      const links = element('nav');
      links.setAttribute('aria-label',title);
      for (const item of items) {
        const link = part('destination',button(item.title,item.symbol,() => send('section',{id:item.id}),'destination'));
        link.value = item.id;
        const pending = item.id === 'design' && data.pending;
        const detail = pending ? '適用待ちの変更があります' : item.detail;
        link.setAttribute('aria-description',detail);
        link.lastChild.append(part('detail',element('span',pending ? 'warning' : '',detail)));
        link.append(icon('open'));
        links.append(link);
      }
      category.append(element('h2','',title),links);
      if (data.warning && items.some(item => item.id === 'design')) category.append(element('p','warning',data.warning));
      return category;
    });
    for (const [slot,groups] of [['preferences',categories.slice(0,2)],['sections',categories.slice(2)]]) {
      fill(slot,...groups.filter(Boolean));
      parts.get(slot).hidden = !parts.get(slot).childElementCount;
    }
  }

  function settingsPicker(prefs) {
    const picker = part('pagePicker',element('select'));
    picker.setAttribute('aria-label','ほかの設定');
    picker.append(new Option('ほかの設定',''));
    for (const {title,items} of settingsMenu(prefs)) {
      const options = element('optgroup');
      options.label = title;
      for (const item of items) {
        if (item.id !== prefs.page) options.append(new Option(item.title,item.id));
      }
      if (options.childElementCount) picker.append(options);
    }
    picker.hidden = picker.options.length < 2;
    picker.addEventListener('change', event => {
      const id = picker.value;
      picker.value = '';
      if (id && event.isTrusted) send('section',{id});
    });
    return picker;
  }

  // Restore unsaved edits only while the host still offers the same field.
  function rememberField(field, key, draftID) {
    const fields = view.fields;
    const initial = field.value;
    const saved = fields.get(key);
    if (saved?.initial === initial && saved.draftID === draftID) field.value = saved.value;
    else fields.delete(key);
    field.addEventListener('input', () => fields.set(key, {initial, draftID, value:field.value}));
  }

  function settingControl(c, revision) {
    const commit = (value = '') => send('setting', {id:c.id, revision, value});
    let control;
    if (c.kind === 'select' && c.role === 'displayMode') {
      control = segmentedPicker('setting-' + c.id,c.title,c.value,c.options,selected => {
        // Keep the current panel selected until the host accepts the change.
        for (const input of control.querySelectorAll('input')) input.checked = input.value === c.value;
        commit(selected);
      },c.disabled);
    } else if (c.kind === 'select') {
      control = element('select');
      control.setAttribute('aria-label',c.title);
      control.title = c.title;
      for (const item of c.options) {
        const option = new Option(item.title,item.id);
        option.disabled = !!item.disabled;
        control.append(option);
      }
      control.value = c.value;
      control.addEventListener('change', event => {
        const selected = control.value;
        control.value = c.value;
        if (event.isTrusted && selected !== c.value) commit(selected);
      });
    } else if (c.kind === 'form') {
      control = element('form');
      const fields = c.inputs.map((item,index) => {
        const label = element('label','',item.title);
        const input = element(item.kind === 'select' ? 'select' : 'input');
        if (item.kind === 'select') {
          for (const option of item.options) input.append(new Option(option.title,option.id));
        } else {
          input.type = item.kind === 'color' ? 'color' : 'text';
          input.autocomplete = 'off';
          input.maxLength = 4096;
        }
        input.value = item.value || '';
        rememberField(input,JSON.stringify([c.id,index,item.title]), c.draftID);
        input.required = !!item.required;
        input.disabled = !!c.disabled;
        label.append(input);
        control.append(label);
        return input;
      });
      const submit = element('button','primary',c.title);
      submit.type = 'submit';
      submit.disabled = !!c.disabled;
      control.append(submit);
      control.addEventListener('submit', event => {
        event.preventDefault();
        if (event.isTrusted && !composing) send('setting',{id:c.id,revision,fields:fields.map(field => field.value)});
      });
    } else if (c.kind === 'text' || c.kind === 'multiline' || c.kind === 'search') {
      control = element('form');
      const field = element(c.kind === 'multiline' ? 'textarea' : 'input');
      if (c.kind === 'search') field.type = 'search';
      field.placeholder = c.placeholder || c.title;
      field.setAttribute('aria-label',c.title);
      field.autocomplete = 'off';
      field.maxLength = c.kind === 'multiline' ? 8192 : c.kind === 'search' ? 512 : 4096;
      field.value = c.value || '';
      rememberField(field,JSON.stringify([c.id,c.title]));
      field.disabled = !!c.disabled;
      const submit = element('button', 'secondary', c.title);
      submit.type = 'submit';
      submit.disabled = !!c.disabled;
      control.append(field, submit);
      control.addEventListener('submit', event => {
        event.preventDefault();
        if (event.isTrusted && !composing) commit(field.value);
      });
    } else if (c.kind === 'toggle') {
      control = button(c.title,'',() => commit(),'switch');
      control.setAttribute('role','switch');
      control.setAttribute('aria-checked',String(c.active));
      control.replaceChildren();
    } else {
      control = button(c.title,'',() => commit(),c.kind === 'primary' ? 'primary' : 'secondary');
    }
    if (c.disabled) control.disabled = true;
    control.dataset.control = c.kind;
    return part('control', control);
  }

  function positionAvatar(source, {width,height}, [x,y,zoom]) {
    const photo = source.querySelector('canvas');
    if (!photo) return;
    const long = Math.max(width,height);
    source.style.setProperty('--avatar-diameter',100 * Math.min(width,height) / long + '%');
    photo.style.width = 100 * width / long + '%';
    photo.style.height = 100 * height / long + '%';
    photo.style.transform = 'translate(' + (0.5-x)*zoom*100 + '%, ' + (0.5-y)*zoom*100 + '%) scale(' + zoom + ')';
  }

  async function editAvatar(row, inlineSource, inlinePreview, saved, action, revision, name, discard) {
    if (!row.isConnected || row.querySelector('dialog')) return;
    const {width,height} = action;
    const long = Math.max(width,height), short = Math.min(width,height);
    const initial = action.inputs.map(field => Number(field.value));
    let [x,y,zoom] = initial;
    let drag, pinch;
    const dialog = part('avatarEditor',element('dialog'));
    const heading = element('h2','','アバターを編集');
    dialog.setAttribute('aria-label',heading.textContent);
    const layout = element('div','cropLayout');
    const result = element('div','cropResult');
    const preview = part('avatarPreview',element('div'));
    const editor = element('div','cropEditor');
    const source = part('avatarSource',element('div'));
    // File selections exist only inside this dialog until the user presses Done.
    if (action.selection) {
      dialog.append(source);
      row.append(dialog);
      await drawRaster(source,action.selection,'avatarSource');
      if (!row.isConnected) return;
      if (!source.firstElementChild) {
        dialog.remove();
        discard();
        return;
      }
    } else {
      const original = inlineSource.querySelector('canvas');
      if (!original) return;
      const copy = original.cloneNode();
      copy.getContext('2d').drawImage(original,0,0);
      source.append(copy);
    }
    const photo = source.firstElementChild;
    const live = (action.selection ? [preview] : [preview,inlinePreview]).map(container => {
      const badge = avatar('',{colorHex:saved.colorHex});
      const canvas = part('image',element('canvas'));
      canvas.width = canvas.height = 160;
      badge.replaceChildren(canvas);
      container.replaceChildren(badge);
      return canvas;
    });
    const toolbar = part('avatarCrop',element('div'));
    const slider = element('input');
    slider.type = 'range';
    slider.min = '100';
    slider.max = '400';
    slider.setAttribute('aria-label','アバターの拡大率');
    const percent = element('span');
    const reset = button('位置と倍率をリセット','recovery',() => {
      adjust(0.5,0.5,1);
    });
    toolbar.append(slider,percent,reset);
    source.tabIndex = 0;
    source.title = 'ドラッグで移動、スクロールで拡大・縮小';
    source.setAttribute('role','group');
    source.setAttribute('aria-label','アバターの切り抜き範囲。ドラッグまたは矢印キーで移動、プラスとマイナスで拡大縮小');

    function paint() {
      slider.value = Math.round(zoom * 100);
      percent.textContent = slider.value + '%';
      slider.setAttribute('aria-valuetext',percent.textContent);
      reset.disabled = x === 0.5 && y === 0.5 && zoom === 1;
      positionAvatar(source,action,[x,y,zoom]);
      // Use the same integral source rectangle as the full-resolution PNG encoder.
      const side = Math.max(1,Math.round(short / zoom));
      const origin = (center,length) => Math.max(0,Math.min(length - side,Math.floor(center*length - side/2)));
      const sx = photo.width / width, sy = photo.height / height;
      for (const canvas of live) {
        const ctx = canvas.getContext('2d');
        ctx.clearRect(0,0,160,160);
        ctx.drawImage(photo,origin(x,width)*sx,origin(y,height)*sy,side*sx,side*sy,0,0,160,160);
      }
    }
    function adjust(cx,cy,scale) {
      zoom = Math.max(1,Math.min(4,Math.round(scale * 100) / 100));
      const radius = short / (2*zoom);
      x = Math.max(radius/width,Math.min(1-radius/width,cx));
      y = Math.max(radius/height,Math.min(1-radius/height,cy));
      paint();
    }
    function move(dx,dy) {
      const scale = source.getBoundingClientRect().width * zoom / long;
      if (scale > 0) adjust(x - dx/(width*scale),y - dy/(height*scale),zoom);
    }
    source.addEventListener('pointerdown', e => {
      if (!e.isTrusted || !e.isPrimary || e.button !== 0 || !source.querySelector('canvas')) return;
      source.focus({preventScroll:true});
      source.setPointerCapture(e.pointerId);
      drag = {id:e.pointerId,x:e.clientX,y:e.clientY};
    });
    source.addEventListener('pointermove', e => {
      if (!e.isTrusted || drag?.id !== e.pointerId) return;
      move(e.clientX - drag.x,e.clientY - drag.y);
      drag.x = e.clientX;
      drag.y = e.clientY;
    });
    function endDrag(e) {
      if (!e.isTrusted || drag?.id !== e.pointerId) return;
      drag = null;
    }
    source.addEventListener('pointerup',endDrag);
    source.addEventListener('lostpointercapture',endDrag);
    source.addEventListener('wheel', e => {
      if (!e.isTrusted || !e.deltaY || pinch) return;
      e.preventDefault();
      const delta = e.deltaY * (e.deltaMode === 1 ? 16 : 1);
      adjust(x,y,zoom * Math.exp(-delta * (e.ctrlKey ? 0.01 : 0.002)));
    },{passive:false});
    source.addEventListener('gesturestart', e => {
      if (!e.isTrusted) return;
      e.preventDefault();
      pinch = zoom;
    });
    source.addEventListener('gesturechange', e => {
      if (!e.isTrusted || !pinch) return;
      e.preventDefault();
      adjust(x,y,pinch * e.scale);
    });
    source.addEventListener('gestureend', e => {
      if (!e.isTrusted || !pinch) return;
      e.preventDefault();
      pinch = null;
    });
    source.addEventListener('keydown', e => {
      if (!e.isTrusted || e.metaKey || e.ctrlKey || e.altKey) return;
      const step = e.shiftKey ? 10 : 2;
      const delta = {ArrowLeft:[-step,0],ArrowRight:[step,0],ArrowUp:[0,-step],ArrowDown:[0,step]}[e.key];
      if (delta) move(...delta);
      else if (['+','=','-'].includes(e.key)) adjust(x,y,zoom + (e.key === '-' ? -0.1 : 0.1));
      else return;
      e.preventDefault();
    });
    slider.addEventListener('input',() => adjust(x,y,Number(slider.value)/100));
    const cancel = button('キャンセル',null,() => dialog.close(),'secondary');
    const done = button('完了',null,() => {
      // A custom design may require OS confirmation. Keep the draft open
      // until the host actually accepts the import and replaces the row.
      if (!action.selection) dialog.close();
      const fields = [x,y,zoom];
      if (action.selection || fields.some((value,i) => value !== initial[i])) {
        send('setting',{id:action.id,revision,fields:fields.map(String)});
      }
    },'primary');
    const actions = group([cancel,done]);
    result.append(element('h3','','プレビュー'),preview);
    editor.append(source,toolbar);
    layout.append(result,editor);
    dialog.append(heading,element('p','','画像をドラッグして位置を調整し、スクロールまたはスライダーで拡大・縮小できます。'),layout,actions);
    dialog.addEventListener('close',() => {
      dialog.remove();
      if (!row.isConnected) return;
      if (action.selection) {
        discard();
      } else if (inlinePreview.isConnected) {
        inlinePreview.replaceChildren(avatar(name,saved,'avatarPreview'));
      }
    },{once:true});
    row.append(dialog);
    paint();
    dialog.showModal();
    source.focus({preventScroll:true});
  }

  function avatarEditor(item, revision, name) {
    const saved = item.avatar;
    const kind = saved.imageData ? 'image' : 'color';
    if (view.savedAvatarKind !== kind) {
      view.savedAvatarKind = kind;
      view.avatarMode = kind;
    }
    const row = part('row',element('div'));
    row.dataset.profileRow = 'avatar';
    const info = part('info',element('div'));
    const preview = part('avatarPreview',element('div'));
    preview.setAttribute('role','img');
    preview.setAttribute('aria-label','アバターのプレビュー');
    info.append(part('title',element('h3','',item.title)),preview);

    const controls = part('controls',element('div'));
    const action = item.controls.find(c => c.kind === 'form' && !c.role);
    const color = part('control',element('input'));
    color.type = 'color';
    color.dataset.control = 'color';
    color.setAttribute('aria-label',action.title);
    color.value = action.inputs[0].value;
    color.disabled = !!action.disabled;
    const choose = settingControl(item.controls.find(c => c.kind === 'secure'),revision);
    const actionCrop = item.controls.find(c => c.role === 'avatarCrop');
    const crop = actionCrop?.selection ? null : actionCrop;
    const discard = item.controls.find(c => c.role === 'avatarCancel');
    const source = part('avatarSource',element(crop ? 'button' : 'div','',saved.imageData ? '' : '画像未選択'));
    if (crop) {
      source.type = 'button';
      source.title = 'アバターを編集';
      source.setAttribute('aria-label',source.title);
      source.setAttribute('aria-haspopup','dialog');
      source.addEventListener('click',openEditor);
    } else {
      source.setAttribute('role','img');
      source.setAttribute('aria-label',saved.imageData ? '元画像とアバターの表示範囲' : '画像未選択');
    }
    const picker = segmentedPicker('avatarMode','アバターの種類',view.avatarMode,[
      {id:'color',title:'色'}, {id:'image',title:'画像'}
    ],show);
    const options = element('div','avatarOptions');
    controls.append(picker,options);
    function openEditor() {
      editAvatar(row,source,preview.firstElementChild,saved,crop,revision,name);
    }
    function updatePreview() {
      const appearance = view.avatarMode === 'color' ? {colorHex:color.value} : saved;
      const badge = avatar(name,appearance,'avatarPreview');
      const editable = crop && view.avatarMode === 'image';
      preview.setAttribute('role',editable ? 'group' : 'img');
      if (!editable) return preview.replaceChildren(badge);
      const edit = element('button');
      edit.type = 'button';
      edit.setAttribute('aria-label','プレビューからアバターを編集');
      edit.setAttribute('aria-haspopup','dialog');
      edit.addEventListener('click',openEditor);
      edit.append(badge);
      preview.replaceChildren(edit);
    }
    function show(mode) {
      view.avatarMode = mode;
      if (mode === 'image') {
        options.replaceChildren(source,choose);
        if (saved.imageData && !source.querySelector('canvas')) {
          drawRaster(source,saved.sourceImage || saved.imageData,'avatarSource').then(() => {
            if (!source.childElementCount) source.textContent = '画像を読み込めません';
            else if (crop) {
              positionAvatar(source,crop,crop.inputs.map(field => Number(field.value)));
              source.append(icon('edit'));
            }
          });
        }
      } else {
        options.replaceChildren(color);
      }
      updatePreview();
    }
    // Keep the picker mounted during live adjustments. Commit the selection once.
    color.addEventListener('input',updatePreview);
    color.addEventListener('change', event => {
      if (event.isTrusted) send('setting',{id:action.id,revision,fields:[color.value]});
    });
    row.append(info,controls);
    if (actionCrop?.selection && discard) {
      view.avatarMode = 'image';
      queueMicrotask(() => editAvatar(row,source,preview,saved,actionCrop,revision,name,
        () => send('setting',{id:discard.id,revision})));
    }
    show(view.avatarMode);
    return row;
  }

  function profileNameInput(control, value) {
    const field = part('control',element('input'));
    field.type = 'text';
    field.autocomplete = 'off';
    field.placeholder = control.inputs?.[0].title || control.placeholder;
    field.setAttribute('aria-label',field.placeholder);
    field.required = true;
    field.disabled = !!control.disabled;
    field.value = value;
    function validate() {
      const text = field.value.trim();
      const tooLong = control.maxCharacters ? [...text].length > control.maxCharacters
        : new TextEncoder().encode(text).length > 1024;
      field.setCustomValidity(!text ? 'プロフィール名を入力してください。' : tooLong ? 'プロフィール名を短くしてください。' : '');
    }
    field.addEventListener('input',validate);
    validate();
    return field;
  }

  function editableProfileName(item, control, revision) {
    const title = element('h3','profileName');
    const edit = element('button','',item.title);
    edit.type = 'button';
    edit.title = control.title;
    edit.disabled = !!control.disabled;
    edit.setAttribute('aria-label',item.title + ' の名前を変更');
    title.append(avatar(item.title,item.avatar),edit);

    // Reuse a draft only for the same host action in the same document.
    const key = revision + '/' + control.id;
    function begin(previous) {
      // The display title may contain an ID that is not part of the name.
      const field = profileNameInput(control,previous?.value ?? control.value);
      field.dataset.rename = key;
      field.title = 'Enter で確定、Esc で取消';
      edit.hidden = true;
      title.append(field);
      field.addEventListener('blur',() => {
        field.remove();
        edit.hidden = false;
      },{once:true});
      field.addEventListener('keydown',event => {
        if (!event.isTrusted || event.isComposing || composing || event.keyCode === 229) return;
        if (event.key !== 'Enter' && event.key !== 'Escape') return;
        event.preventDefault();
        event.stopPropagation();
        if (event.key === 'Enter' && !field.reportValidity()) return;
        const value = field.value.trim();
        field.blur();
        edit.focus({preventScroll:true});
        if (event.key === 'Enter' && value !== control.value) send('setting',{id:control.id,revision,value});
      });
      if (previous) {
        const {selectionStart,selectionEnd} = previous;
        queueMicrotask(() => {
          if (!field.isConnected) return;
          field.focus({preventScroll:true});
          field.setSelectionRange(selectionStart,selectionEnd);
        });
      } else {
        field.focus();
        field.select();
      }
    }
    edit.addEventListener('click',event => {
      if (event.isTrusted && !suppressClick) begin();
    });
    if (document.activeElement?.dataset.rename === key) begin(document.activeElement);
    return title;
  }

  // The host owns the editor's lifetime. Keep unsaved values in this settings
  // tab across snapshot updates, without binding them to shifting row indices.
  function profileEditor(item, revision) {
    const create = item.controls.find(c => c.kind === 'form' || c.kind === 'text');
    const cancel = item.controls.find(c => c.kind === 'link');
    const engine = create.inputs?.[1] || item.controls.find(c => c.kind === 'select');
    const previous = root.querySelector('[data-profile-row=editor]');
    const focused = previous?.contains(document.activeElement) ? document.activeElement : null;
    const selection = focused?.tagName === 'INPUT' && [focused.selectionStart,focused.selectionEnd];
    const draft = view.profileDraft ??= {name:'',engine:engine.value};
    const form = part('row',element('form'));
    form.dataset.profileRow = 'editor';
    form.setAttribute('aria-label','新しいプロフィール');
    const info = part('info',element('label'));
    const badge = element('span','draftAvatar');
    badge.append(icon('profile'));
    const name = profileNameInput(create,draft.name);
    info.append(badge,name);
    const picker = part('control',element('select'));
    picker.dataset.control = 'select';
    picker.disabled = !!create.disabled || !!engine.disabled;
    picker.title = engine.title;
    picker.setAttribute('aria-label',engine.title);
    for (const option of engine.options) picker.append(new Option(option.title,option.id));
    picker.value = engine.options.some(o => o.id === draft.engine) ? draft.engine : engine.value;
    picker.addEventListener('change', () => { draft.engine = picker.value; });
    const submit = part('control',element('button','primary',create.title));
    submit.type = 'submit';
    const dismiss = settingControl(cancel,revision);
    dismiss.title = '追加をキャンセル（Esc）';
    const validate = () => {
      draft.name = name.value;
      submit.disabled = !!create.disabled || !name.value.trim() || !picker.value;
    };
    name.addEventListener('input', validate);
    validate();
    form.append(info,part('controls',group([picker,submit,dismiss])));
    form.addEventListener('submit', async event => {
      event.preventDefault();
      if (!event.isTrusted || composing || submit.disabled) return;
      submit.disabled = true;
      // The newly appended row should be visible even after a filtered search.
      view.fields.delete('filter');
      const value = name.value.trim();
      const fields = create.inputs ? {fields:[value,picker.value]} : {value};
      await send('setting',{id:create.id,revision,...fields});
      if (form.isConnected) validate();
    });
    form.addEventListener('keydown', event => {
      if (event.isTrusted && event.key === 'Escape' && !event.isComposing && !composing && !cancel.disabled) {
        event.preventDefault();
        send('setting',{id:cancel.id,revision});
      }
    });
    if (!previous || focused) queueMicrotask(() => {
      if (!form.isConnected) return;
      if (focused?.tagName === 'SELECT') picker.focus();
      else if (focused?.tagName === 'BUTTON') (focused.type === 'submit' ? submit : dismiss).focus();
      else {
        name.focus();
        if (selection) name.setSelectionRange(...selection);
      }
    });
    return form;
  }

  // Geometry comes from the same read-only schema layout as the host.
  function settingsDiagram(item, revision) {
    const d = item.diagram;
    const viewport = part('diagram',element('div'));
    viewport.tabIndex = 0;
    viewport.setAttribute('role','group');
    viewport.setAttribute('aria-label','ER図');
    const surface = part('schema',element('div'));
    surface.style.width = d.width + 'px';
    surface.style.height = d.height + 'px';
    surface.style.zoom = String(d.scale);
    const edges = document.createElementNS('http://www.w3.org/2000/svg','svg');
    edges.setAttribute('viewBox',[0,0,d.width,d.height].join(' '));
    edges.setAttribute('aria-hidden','true');
    for (const edge of d.edges) {
      const path = document.createElementNS(edges.namespaceURI,'path');
      path.setAttribute('d',edge.path);
      path.dataset.related = String(edge.related);
      edges.append(part('relation',path));
    }
    surface.append(edges);
    for (const c of item.controls) {
      const e = c.entity;
      const node = part('entity',settingControl(c,revision));
      node.setAttribute('aria-pressed',String(e.selected));
      Object.assign(node.style,{left:e.x+'px', top:e.y+'px', width:e.width+'px', height:e.height+'px'});
      const label = node.firstChild;
      label.style.height = d.header + 'px';
      label.style.marginBottom = d.inset + 'px';
      for (const col of e.columns) {
        const field = part('column',element('span','truncate',col));
        field.style.height = d.row + 'px';
        node.append(field);
      }
      surface.append(node);
    }
    viewport.append(surface);
    return viewport;
  }

  function settingsPage(prefs, heading, data) {
    const navigation = button('設定に戻る','back',() => send('overview'),'return');
    fill('pageNavigation',navigation,settingsPicker(prefs));
    fill('pageTitle',element('h1','',prefs.title));
    const name = view.settingsScope === 'profile' && prefs.profileLabel;
    const summary = prefs.summary || (view.settingsScope === 'global' ? 'グローバル' : '');
    fill('pageSummary',name ? profileLabel('p',name,data.profileAvatar) : element('p','',summary));
    parts.get('pageSummary').hidden = !name && !summary;
    if (prefs.page === 'profile') {
      const id = element('p','','プロフィール ID　');
      id.append(element('span','copyable',data.profile));
      parts.get('pageSummary').append(id);
      parts.get('pageSummary').hidden = false;
    }
    const groups = prefs.groups || [];
    if (prefs.page === 'design' && !groups.length) {
      parts.get('pageContent').hidden = true;
      parts.get('pageFilter').hidden = true;
      return;
    }
    // Page-wide controls stay available even when the filter hides every card.
    const display = groups.find(g => g.role === 'viewControls');
    const cards = groups.filter(g => g !== display);
    const panels = cards.map(g => {
      const panel = part('group',element('section'));
      panel.dataset.group = g.id;
      if (g.title) panel.append(heading(g.icon || 'settings',g.title));
      if (g.detail) panel.append(part('description',element('p','',g.detail)));
      for (const item of g.items || []) {
        if (item.role === 'avatarEditor') {
          panel.append(avatarEditor(item,prefs.revision,data.profileName));
          continue;
        }
        const profileFooter = g.id === 'profiles' && item.controls.some(c => c.kind === 'link');
        if (profileFooter && item.controls.length > 1) {
          panel.append(profileEditor(item,prefs.revision));
          continue;
        }
        const rename = g.id === 'profiles' && item.controls.find(c => c.kind === 'text');
        const row = part('row',element('div'));
        if (item.current) row.setAttribute('aria-current','true');
        const info = part('info',element('div'));
        if (rename) info.append(part('title',editableProfileName(item,rename,prefs.revision)));
        else if (item.title) info.append(part('title',item.avatar
          ? profileLabel('h3',item.title,item.avatar) : element('h3','',item.title)));
        if (item.detail) info.append(part('detail',element('p','',item.detail)));
        if (info.childElementCount) row.append(info);
        if (item.diagram) row.append(settingsDiagram(item,prefs.revision));
        else if (item.controls?.length) {
          const controls = item.controls.filter(c => c !== rename).map(control => settingControl(control,prefs.revision));
          if (profileFooter) {
            row.dataset.profileRow = 'add';
            controls[0].prepend(icon('newTab'));
            if (view.profileDraft) {
              view.profileDraft = null;
              requestAnimationFrame(() => controls[0].focus());
            }
          } else if (g.id === 'profiles') {
            row.dataset.profileRow = 'entry';
            row.setAttribute('role','group');
            row.setAttribute('aria-label',[item.title,item.detail].filter(Boolean).join(' '));
            for (const control of controls) {
              if (['danger','secure'].includes(control.dataset.control)) control.setAttribute('aria-haspopup','dialog');
            }
          }
          row.append(part('controls',group(controls)));
        }
        panel.append(row);
      }
      return panel;
    });
    const missing = empty('settings', panels.length ? '一致する項目はありません' : '項目はありません');
    const content = parts.get('pageContent');
    const previous = content.querySelector('[data-part=diagram]');
    const pan = previous && [previous.scrollLeft,previous.scrollTop];
    const modeSelector = '[data-control=select][role=radiogroup]';
    const previousMode = content.querySelector(modeSelector);
    const modeFocused = previousMode?.contains(document.activeElement);
    const children = [...panels,missing];
    if (display) {
      const bar = part('viewControls',element('div'));
      bar.dataset.group = display.id;
      for (const item of display.items) {
        for (const c of item.controls) bar.append(settingControl(c,prefs.revision));
      }
      if (display.detail) bar.append(part('description',element('p','',display.detail)));
      children.unshift(bar);
    }
    const editFocus = ['button[data-part=avatarSource]','[data-part=avatarPreview] button']
      .find(selector => content.querySelector(selector) === document.activeElement);
    fill('pageContent',...children);
    if (editFocus) content.querySelector(editFocus)?.focus({preventScroll:true});
    if (pan) content.querySelector('[data-part=diagram]')?.scrollTo(...pan);
    const mode = content.querySelector(modeSelector);
    const selected = mode?.querySelector('input:checked');
    if (selected && previousMode && selected.value !== previousMode.querySelector('input:checked')?.value) {
      view.fields.delete('filter');
      view.pageScroll.delete(currentPage);
    }
    if (modeFocused) selected?.focus({preventScroll:true});
    const filter = element('input');
    filter.type = 'search';
    filter.setAttribute('aria-label','設定項目を絞り込む');
    filter.placeholder = '項目を絞り込む';
    const filterSlot = parts.get('pageFilter');
    // Keep the form and the newly created item visible even after a filtered search.
    const editingBookmark = prefs.page === 'bookmarks' && cards.some(g => g.id === 'editor');
    if (editingBookmark) view.fields.delete('filter');
    filterSlot.hidden = editingBookmark || !!content.querySelector('[data-control=search]') ||
      cards.reduce((sum,g) => sum + (g.items || []).length,0) < 8;
    function apply() {
      const term = filter.value.trim().toLocaleLowerCase();
      for (const panel of panels) {
        const matches = panel.querySelector('h2')?.textContent.toLocaleLowerCase().includes(term);
        const rows = panel.querySelectorAll('[data-part=row]');
        for (const row of rows) {
          if (row.dataset.profileRow === 'add' || row.dataset.profileRow === 'editor') continue;
          row.hidden = !!term && !matches && !row.textContent.toLocaleLowerCase().includes(term);
        }
        panel.hidden = !!term && !matches && !Array.from(rows).some(row => !row.hidden);
      }
      missing.hidden = panels.some(panel => !panel.hidden);
    }
    if (!state.sample) filter.addEventListener('input',apply);
    if (!filterSlot.hidden) rememberField(filter,'filter');
    fill('pageFilter',filter);
    apply();
  }

  function hiddenFiles(prefs) {
    const hidden = element('input');
    hidden.type = 'checkbox';
    hidden.checked = !!prefs.showHidden;
    hidden.addEventListener('change', event => {
      hidden.checked = !!prefs.showHidden;
      if (event.isTrusted) send('toggleHidden');
    });
    const label = element('label');
    label.append(hidden, '隠しファイルを表示');
    return label;
  }

  function settings(data) {
    const heading = (symbol,label) => {
      const h = element('h2');
      h.append(icon(symbol),label);
      return h;
    };
    if (state.sample && data.components) return componentGallery(data,heading);
    const prefs = data.preferences || {};
    const page = data.private ? 'files' : prefs.page;
    const previousPage = currentPage;
    const focused = root.contains(document.activeElement);
    settingsLayout(page);
    if (view.page !== currentPage) {
      view.page = currentPage;
      view.fields.clear();
      view.savedAvatarKind = null;
      view.profileDraft = null;
      view.paletteDraft = null;
      parts.get('palette').replaceChildren();
    }
    const changed = previousPage !== currentPage;
    if (changed) parts.get('pageFilter').replaceChildren();
    if (changed && state.sample) document.body.scrollTop = 0;
    if (data.private) {
      fill('pageNavigation',button('設定を閉じる','back',() => send('close',{id:data.tab}),'return'));
      fill('pageTitle',element('h1','','ローカルファイル'));
      fill('pageSummary',element('p','','プライベート閲覧ではファイルの表示だけを変更できます。'));
      parts.get('pageFilter').hidden = true;
      const files = part('group',element('section'));
      files.dataset.group = 'directory';
      files.append(heading('directory','フォルダの表示'), hiddenFiles(prefs));
      fill('pageContent',files);
      return;
    }
    if (!page) settingsOverview(data, prefs);
    else {
      settingsPage(prefs, heading, data);
      if (page === 'design') designSettings(data,heading);
    }
    root.scrollTop = view.pageScroll.get(currentPage) || 0;
    if (changed && focused) {
      const target = page ? parts.get('pageNavigation').querySelector('button') :
        Array.from(root.querySelectorAll('[data-part=destination]')).find(b => b.value === previousPage);
      target?.focus({preventScroll:true});
    }
  }

  function designSettings(data, heading) {
    const control = (label, kind, symbol, primary = false) =>
      button(label, symbol, () => send(kind),primary ? 'primary' : 'secondary');
    paletteEditor(data, heading, control);
    const preview = button('プレビュー','designs',() => {
      const {initial,value} = view.paletteDraft;
      send('preview', value === initial ? {} : {value});
    },'primary');
    const design = [heading('designs','デザインの変更'),element('p','','選択中の配色で現在のデザインを確認できます。編集したファイルは「デザイン」メニューから読み込めます。')];
    if (data.warning) design.push(element('p','warning',data.warning));
    if (data.pending) design.push(group([control('適用待ちの変更を確認','review','designs',true)]));
    design.push(group([preview,control('編集用フォルダ','draft','directory'),
      control('デザインを読み込む','import','import'),control('書き出す','export','export')]));
    fill('designs', ...design);
    fill('recovery',group([control('直前のデザインを確認','rollback','recovery'),control('標準に戻す','reset','reload')]));
  }

  const reviewScreens = [
    ['shell','外枠'], ['agent','エージェント'], ['directory','フォルダ'], ['settings','設定'],
    ['settingsDesign','デザイン'], ['settingsPage','ブックマーク'], ['components','コンポーネント'],
  ];

  // Reuse the settings page renderer for the common controls and their states.
  function componentControls(data, heading) {
    const controls = [
      {title:'ボタン',controls:[
        {kind:'primary',title:'保存'}, {kind:'action',title:'取消'}, {kind:'danger',title:'削除'},
        {kind:'action',title:'無効',disabled:true},
      ]},
      {title:'スイッチ',controls:[
        {kind:'toggle',title:'通知',active:true}, {kind:'toggle',title:'自動保存',active:false},
        {kind:'toggle',title:'無効',disabled:true,active:false},
      ]},
      {title:'選択ボタン',controls:[{kind:'select',role:'displayMode',title:'表示形式',value:'list',
        options:[{id:'list',title:'一覧'},{id:'settings',title:'設定'}]}]},
      {title:'プルダウン',controls:[{kind:'select',title:'保存先',value:'bar',
        options:[{id:'bar',title:'ブックマークバー'},{id:'travel',title:'旅行'},{id:'documents',title:'資料'}]}]},
      {title:'テキスト入力',controls:[{kind:'text',title:'変更',value:'サンプル'}]},
      {title:'検索欄',controls:[{kind:'search',title:'検索',placeholder:'キーワードを入力'}]},
      {title:'複数行の入力',controls:[{kind:'multiline',title:'保存',value:'旅行のしおり\n駅前の広場に集合'}]},
      {title:'フォーム',controls:[{kind:'form',title:'追加',inputs:[
        {kind:'text',title:'名前',value:'資料'}, {kind:'color',title:'色',value:'#3d8b63'},
      ]}]},
    ];
    settingsPage({...data.preferences,page:'components',title:'ブックマーク',summary:'保存したページとフォルダを管理します。',
      groups:[{id:'controls',title:'ボタンと入力欄',icon:'settings',items:controls}]},heading,data);
    // A search control normally hides the separate page filter. Show both here.
    parts.get('pageFilter').hidden = false;
    settingsOverview(data,data.preferences);
    designSettings(data,heading);
  }

  const componentNames = {
    tabCollection:'タブ一覧', toggleTabs:'タブ一覧の開閉', openTab:'開く', newTab:'ブラウザ',
    back:'戻る', forward:'進む', reload:'再読み込み', address:'アドレス欄', engine:'閲覧エンジン',
    agent:'エージェント', directory:'ディレクトリ', settings:'設定', content:'表示領域', profile:'プロフィール', status:'通知',
    conversations:'会話一覧', thread:'メッセージ', composer:'メッセージ入力', agentTools:'会話の操作',
    provider:'ハーネス', model:'モデル', activity:'動作状況',
    breadcrumbs:'パンくず', entries:'ファイル一覧', parent:'親フォルダ', location:'現在の場所',
    filter:'絞り込み', summary:'項目数', filePreview:'ファイルのプレビュー',
    palette:'テーマと配色', designs:'デザインの変更', preferences:'一般・閲覧と権限', sections:'データとファイル・同期と連携',
    recovery:'復旧', about:'アプリ情報', pageNavigation:'ページ移動', pageTitle:'ページ名',
    pageSummary:'説明', pageFilter:'項目の絞り込み', pageContent:'ページの内容',
  };

  // A role's stylesheet must not change controls from a different screen.
  // Keep the preview bar in its separate, trusted WebView as for normal samples.
  function componentGroup(screen, catalog) {
    const title = element('h2','',reviewScreens.find(([id]) => id === screen.role)[1]);
    title.prepend(icon(screen.role === 'shell' ? 'designs' : screen.role));
    const container = element('div');
    container.dataset.componentGroup = '';
    container.append(title);
    catalog.append(container);
    if (screen.role === 'settings') return container;
    const host = element('div');
    host.dataset.componentSurface = '';
    container.append(host);
    const shadow = host.attachShadow({mode:'open'});
    const surface = element('html','componentExamples');
    Object.assign(surface.dataset,{role:screen.role,theme:html.dataset.theme,appearance:html.dataset.appearance,
      platform:state.platform,mode:screen.data.mode || screen.role,sample:''});
    const sheet = element('style');
    // This isolated HTML element is the screen root inside the shadow tree.
    sheet.textContent = [state.palette,screen.css].map(css => css.replace(/:root\b/g,'html')).join('\n');
    shadow.append(document.querySelector('link[rel=stylesheet]').cloneNode(),sheet,surface);
    return surface;
  }

  // Keep native focus, keyboard and form behavior, but never run a screen's
  // command or restore its host-provided selection in the gallery.
  function componentInteractions(scope) {
    scope.addEventListener('submit', event => {
      event.preventDefault();
      event.stopPropagation();
    }, true);
    scope.addEventListener('change', event => {
      // The theme picker only updates its own color swatches.
      if (event.target.matches('select:not([data-part=themePicker]), input[type=radio]')) event.stopPropagation();
    }, true);
    scope.addEventListener('click', event => {
      const target = event.target.closest('button');
      if (!target) return;
      event.stopPropagation();
      if (target.disabled) return;
      if (target.matches('[role=switch]')) {
        target.setAttribute('aria-checked',String(target.getAttribute('aria-checked') !== 'true'));
      } else if (target.matches('[role=tab]')) {
        for (const tab of scope.querySelectorAll('[role=tab]')) {
          tab.tabIndex = tab === target ? 0 : -1;
          tab.parentElement.dataset.selected = String(tab === target);
          tab.setAttribute('aria-selected',String(tab === target));
        }
      } else if (target.hasAttribute('aria-pressed')) {
        for (const button of scope.querySelectorAll('button[aria-pressed]')) {
          button.setAttribute('aria-pressed',String(button === target));
        }
      } else if (target.matches('[data-part=entry], [data-part=conversation]')) {
        const attribute = target.dataset.part === 'entry' ? 'aria-selected' : 'aria-current';
        for (const row of target.parentElement.children) row.removeAttribute(attribute);
        target.setAttribute(attribute,'true');
      }
    }, true);
  }

  function componentGallery(data, heading) {
    const offset = html.dataset.page === 'components' ? document.body.scrollTop : 0;
    html.dataset.page = 'components';
    html.dataset.scope = 'profile';
    const catalog = element('main');
    catalog.dataset.componentCatalog = '';
    root.replaceChildren(catalog);
    // Use the public slots even if an older layout omits optional components.
    // Each shadow tree handles its own non-composed form events.
    for (const screen of data.components) {
      parts.clear();
      const container = componentGroup(screen,catalog);
      componentInteractions(screen.role === 'settings' ? catalog : container);
      for (const slot of screen.slots) {
        const label = element('h3','',componentNames[slot] || slot);
        label.append(element('code','',slot));
        const row = element('div');
        row.dataset.componentRow = '';
        const node = build({tag:slot === 'palette' ? 'section' : 'div',slot,children:[]});
        if (['pageContent','palette','preferences','sections','designs'].includes(slot)) row.classList.add('wide');
        if (['toggleTabs','openTab','newTab','back','forward','reload','agent','directory','settings','engine',
          'parent','location','filter','summary'].includes(slot)) row.classList.add('compact');
        row.append(label,node);
        container.append(row);
      }
      if (screen.role === 'shell') {
        shell({...screen.data,canBack:true,status:'ブックマークに追加しました'});
        parts.get('tabCollection').setAttribute('aria-orientation','vertical');
      } else if (screen.role === 'agent') agent(screen.data);
      else if (screen.role === 'directory') {
        directory(screen.data);
        parts.get('filePreview').hidden = false;
        parts.get('filePreview').querySelector('pre').textContent = 'メモ.txt\n駅前の広場に集合';
      } else {
        componentControls(data,heading);
        const content = parts.get('pageContent');
        content.querySelector('h2').append(element('code','','pageContent'));
        const intro = element('header');
        intro.append(element('h1','','コンポーネント'),element('p','','見本を操作して、選択中や入力中の表示を確認できます。変更は保存されません。'));
        catalog.prepend(intro,content.parentElement);
      }
      for (const node of parts.values()) {
        if (node.hidden) node.after(element('p','','この環境では非表示'));
      }
    }
    parts.clear();
    document.body.scrollTop = offset;
  }

  function review() {
    const select = kind => invoke('review_action', {kind,token:state.token}).catch(refresh);
    const picker = element('select','screenPicker');
    picker.setAttribute('aria-label','プレビューの画面');
    const buttons = reviewScreens.map(([id,title]) => {
      picker.append(new Option(title,id,false,state.screen === id));
      const b = button(title, '', () => select(id), 'screen');
      b.setAttribute('aria-current',String(state.screen === id));
      return b;
    });
    picker.addEventListener('change',() => select(picker.value));
    const alternative = html.dataset.theme === 'dark' ? 'light' : 'dark';
    const switchTheme = button(appearances[alternative] + 'でプレビュー', alternative, () => select(alternative));
    const caption = state.current ? '適用中' : 'プレビュー';
    const actions = [button(state.current ? '閉じる' : '取消','',() => select('cancel'),'secondary')];
    if (!state.current) {
      const apply = button('適用…','',() => select('apply'),'primary');
      apply.disabled = state.valid !== true;
      actions.push(apply);
    }
    root.replaceChildren(element('h3','truncate', caption + '  /  ' + state.name),...buttons, picker, switchTheme,
      element('span','warning',!state.current && state.valid === false ? '外枠の配置を確認' : ''),...actions);
  }

  const observer = new ResizeObserver(queueMeasurement);
  function selectView(data) {
    if (currentPage != null) view.pageScroll.set(currentPage,root.scrollTop);
    if (parts.has('thread')) view.threadScroll = parts.get('thread').scrollTop;
    const live = new Set(data.openViews);
    for (const id of tabViews.keys()) if (!live.has(id)) tabViews.delete(id);
    delete data.openViews;
    view = tabViews.get(data.view);
    if (!view) {
      view = {drafts:new Map(), pageScroll:new Map(), settingsScope:'profile', fields:new Map()};
      if (data.view) tabViews.set(data.view,view);
    }
  }

  async function refresh() {
    const request = ++renderId;
    const next = await invoke('present').catch(() => null);
    if (!next || request !== renderId) return;
    // Samples share a WebView without tab IDs. A gallery edit must not block navigation.
    if (composing && !next.sample && state?.data?.view === next.data?.view) return;
    composing = false;
    const previous = state;
    state = next;
    html.dataset.role = next.role;
    html.dataset.platform = next.platform;
    syncAppearance();
    if (next.role === 'review') {
      frame(false);
      return review();
    }
    if (next.role !== 'shell' && caption) {
      caption.host.remove();
      caption = null;
    }
    if (next.role !== 'shell') selectView(next.data);
    html.dataset.mode = next.data.mode || next.role;
    html.dataset.private = String(!!next.data.private);
    html.dataset.loading = String(!!next.data.loading);
    html.toggleAttribute('data-sample',next.sample);
    // Only the gallery permits local interaction. Other samples are read-only.
    const scrollSample = next.sample && next.role === 'settings';
    const gallery = scrollSample && !!next.data.components;
    root.inert = next.sample && !gallery;
    if (scrollSample && !gallery) document.body.tabIndex = 0;
    else document.body.removeAttribute('tabindex');
    const key = JSON.stringify([next.role,next.version,next.css,next.palette,next.layout,next.data.profile,next.data.view,gallery]);
    const mounted = key === layoutKey;
    if (!mounted) {
      layoutKey = key;
      observer.disconnect();
      parts.clear();
      currentPage = null;
      openTarget = null;
      delete html.dataset.tabsHidden;
      delete html.dataset.tabOrientation;
      delete html.dataset.page;
      delete html.dataset.scope;
      lastBounds = null;
      document.getElementById('theme').textContent = next.css;
      document.getElementById('palette').textContent = next.palette;
      if (!gallery) root.replaceChildren(...next.layout.map(build));
      if (next.role === 'shell') {
        observer.observe(root);
        for (const item of parts.values()) observer.observe(item);
      }
    }
    // An unrelated tab update must not reset a drag or reopen a pending crop.
    if (mounted && next.role === 'settings' && next.data.preferences?.page === 'profile' &&
        previous.data.preferences?.revision === next.data.preferences.revision &&
        root.querySelector('dialog[data-part=avatarEditor][open]')) return;
    if (mounted && (gallery || previous.epoch === next.epoch) && JSON.stringify(previous.data) === JSON.stringify(next.data)) {
      queueMeasurement();
      return;
    }
    const render = {shell,agent,directory,settings}[next.role];
    render(next.data, mounted ? previous.data : null);
  }
  // Keep the current input and its selection intact during an IME session.
  document.addEventListener('compositionstart', () => { composing = true; });
  document.addEventListener('compositionend', () => { composing = false; setTimeout(refresh, 0); });
  systemDark.addEventListener('change', () => {
    if (!state || state.appearance !== 'system') return;
    syncAppearance();
    if (state.role === 'review') review();
    queueMeasurement();
  });
  window.addEventListener('resize',queueMeasurement);
  document.fonts.ready.then(queueMeasurement);
  window.gargantuaRefresh = refresh;
  refresh();
})();
