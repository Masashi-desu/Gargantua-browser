// Bundled UI glue. Construct elements, bind trusted events and measure CSS
// rectangles. The role, operations and current objects come from Rust.
(() => {
  'use strict';
  const invoke = window.__TAURI__.core.invoke;
  const root = document.getElementById('app');
  const html = document.documentElement;
  const parts = new Map();
  const drafts = new Map();
  let submittedFrom;
  const folders = new Map();
  let composing = false;
  const icons = {
    newTab: 'M5 12h14M12 5v14',
    close: 'M6 6l12 12M18 6L6 18',
    back: 'M20 12H4m7-7-7 7 7 7',
    forward: 'M4 12h16m-7-7 7 7-7 7',
    parent: 'M12 20V4m-7 7 7-7 7 7',
    reload: 'M20 11a8 8 0 1 0-1 5M20 4v7h-7',
    stop: 'M5 5h14v14H5z',
    agent: 'M12 2q0 10 10 10-10 0-10 10 0-10-10-10Q12 12 12 2ZM19 1v6m-3-3h6',
    directory: 'M3 7V5a1 1 0 0 1 1-1h6l2 3h8a1 1 0 0 1 1 1v10a2 2 0 0 1-2 2H5a2 2 0 0 1-2-2zM3 9h18',
    profile: 'M16 8a4 4 0 1 1-8 0 4 4 0 1 1 8 0M4 21a8 7 0 0 1 16 0',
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
    list.setAttribute('aria-orientation', vertical ? 'vertical' : 'horizontal');
    return {vertical,reversed};
  }

  function tabKeys(node, tab, list) {
    node.addEventListener('keydown', event => {
      if (!event.isTrusted || event.metaKey || event.ctrlKey || event.isComposing) return;
      const {vertical,reversed} = tabAxis(list);
      const arrows = vertical ? ['ArrowUp','ArrowDown'] : ['ArrowLeft','ArrowRight'];
      const forward = event.key === arrows[1];
      if (event.altKey) {
        if (!tab.window || !arrows.includes(event.key)) return;
        event.preventDefault();
        const ids = state.data.tabs.filter(t => t.window === tab.window).map(t => t.id);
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
    if (!tab.window) return;
    const order = () => state.data.tabs.filter(t => t.window === tab.window).map(t => t.id);
    node.addEventListener('pointerdown', event => {
      if (!event.isTrusted || event.button !== 0) return;
      suppressClick = false;
      dragging = {x:event.clientX, y:event.clientY, order:order(), id:tab.id, start:state.epoch};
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

  function shell(data, previous) {
    const list = parts.get('tabCollection');
    list.setAttribute('role', 'tablist');
    list.setAttribute('aria-label', 'タブ');
    if (!previous || data.selected !== previous.selected || JSON.stringify(data.tabs) !== JSON.stringify(previous.tabs)) {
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
        dragTab(select, tab, list);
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
    for (const [key, label] of [['newTab','新しいタブ'],['back','戻る'],['forward','進む'],
      ['reload',data.loading ? '停止' : '再読み込み'],['agent','エージェント'],
      ['directory','フォルダを開く'],['settings','設定']]) {
      const control = button(label, key === 'reload' && data.loading ? 'stop' : key, () => send(key));
      if (key === 'newTab') control.append(part('label', element('span', 'truncate', label)));
      if (key === 'settings' && data.pending) {
        control.dataset.pending = '';
        control.title = '設定（適用待ちのデザインがあります）';
        control.setAttribute('aria-label', control.title);
      }
      if (key === 'back') control.disabled = !data.canBack;
      if (key === 'forward') control.disabled = !data.canForward;
      if (key === 'agent' && parts.has(key)) parts.get(key).hidden = !data.canAgent;
      fill(key, control);
    }
    fill('profile', button(data.private ? 'プライベート' : data.profileName || 'プロフィール', 'profile', () => send('profile'), 'profile'));
    const actions = parts.get('newTab')?.parentElement;
    if (actions && actions.children.length > 1 && [...actions.children].every(child =>
      ['newTab','agent','directory','settings'].includes(child.dataset.ui))) {
      actions.setAttribute('role', 'group');
      actions.setAttribute('aria-label', 'タブで開く');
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
      const separate = fitFrame();
      const list = parts.get('tabCollection');
      const {vertical} = tabAxis(list);
      // The final scrollport depends on the title insets, status, new-tab
      // button and orientation. Keep manual scrolling until it changes.
      const reveal = [state.data.selected,vertical,list.clientWidth,list.clientHeight].join('/');
      if (revealedTab !== reveal) {
        revealedTab = reveal;
        list.querySelector('[data-selected="true"]')?.scrollIntoView({block:'nearest', inline:'nearest'});
      }
      const shellRegions = [...parts.keys()].filter(key =>
        !['address','content','settings','tabCollection'].includes(key));
      const geometry = {viewport:{x:0, y:0, width:innerWidth, height:innerHeight}, separate,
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
      if (prepended) thread.scrollTop = thread.scrollHeight - offset;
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
        submittedFrom = undefined;
        drafts.set(state.data.session || '', input.value);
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
    if (!previous || previous.session !== session) field.value = drafts.get(session) || '';
    function sendMessage() {
      const input = parts.get('composer').querySelector('textarea');
      if (!input.value.trim() || !state.data.canSend) return;
      submittedFrom = state.data.session;
      send('send', {value:input.value});
    }
    // Only a host-confirmed message clears a draft. A denied confirmation,
    // an IPC failure or a provider error leaves the user's input in place.
    const latest = (data.messages || []).filter(item => item.role === 'user').at(-1);
    if (latest && previous && submittedFrom === previous.session && added > 0 && !prepended) {
      // The first accepted message gives a new conversation its permanent ID.
      const origin = previous.session;
      const sent = drafts.get(origin);
      if ((origin === session || origin === data.draftSession) && sent && latest.text.trim() === sent.trim()) {
        submittedFrom = undefined;
        drafts.delete(origin);
        if (origin === session && field.value === sent) field.value = '';
      }
    }
    // History may contain identical text even when the user did not submit it.
    if (!sameSession) submittedFrom = undefined;
    form.querySelector('button')?.remove();
    const submit = data.canStop ? button('停止','stop',() => send('stop'),'secondary') : button('送信','send',sendMessage,'primary');
    submit.disabled = !data.canStop && !data.canSend;
    form.append(part(data.canStop ? 'stop' : 'send', submit));
  }

  // Decode only raster bytes. A local document never becomes an iframe,
  // image URL, HTML fragment, or a navigation of the trusted webview.
  async function drawRaster(node, data) {
    try {
      const binary = atob(data);
      const bytes = new Uint8Array(binary.length);
      for (let i = 0; i < bytes.length; ++i) bytes[i] = binary.charCodeAt(i);
      if (!/^(?:\x89PNG|\xff\xd8\xff|GIF8|BM|RIFF....WEBP|....ftypavi[fs])/s.test(binary)) return;
      const image = await createImageBitmap(new Blob([bytes]));
      try {
        if (!node.isConnected || !image.width || !image.height) return;
        const scale = Math.min(1, 4096 / Math.max(image.width,image.height));
        const canvas = part('image',element('canvas'));
        canvas.setAttribute('role','img');
        canvas.setAttribute('aria-label','画像のプレビュー');
        canvas.width = Math.max(1,Math.round(image.width * scale));
        canvas.height = Math.max(1,Math.round(image.height * scale));
        canvas.getContext('2d').drawImage(image,0,0,canvas.width,canvas.height);
        node.replaceChildren(canvas);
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
      fill('entries', ...(visible.length ? visible : [empty('directory',query ? '一致する項目はありません' : '項目がありません')]));
      fill('summary', data.error || (query ? visible.length + '項目' : data.summary ?? entries.length + '項目'));
    }
    // Different tabs can have the same folder revision. Save only local,
    // transient interaction state, scoped to the tab and the current listing.
    const saved = folders.get(data.tab);
    const current = saved && saved.revision === data.revision ? saved : {revision:data.revision, text:'', scroll:0};
    folders.set(data.tab, current);
    if (folders.size > 64) folders.delete(folders.keys().next().value);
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

  function syncAppearance() {
    const preference = state.appearance || 'system';
    const theme = preference === 'system' ? (systemDark.matches ? 'dark' : 'light') : preference;
    html.dataset.theme = theme;
    html.dataset.appearance = preference;
    if (state.role === 'settings') {
      for (const choice of root.querySelectorAll('button[data-appearance]')) {
        choice.setAttribute('aria-pressed', String(choice.dataset.appearance === preference));
      }
      const status = root.querySelector('[data-part="currentTheme"]');
      if (status) status.textContent = preference === 'system' ? '現在は' + appearances[theme] : '';
    }
  }

  // Read both cascades synchronously in Settings, including hand-written CSS.
  // Only the current selection is painted, and no second document is needed.
  function paletteEditor(data, heading, control) {
    const panel = parts.get('palette');
    if (!panel || panel.childElementCount) return;
    const choices = group(Object.entries(appearances).map(([name,title]) => {
      const choice = button(title, name, () => send('appearance',{id:name}), 'secondary');
      choice.dataset.appearance = name;
      return choice;
    }));
    choices.classList.add('appearances');
    choices.setAttribute('role', 'group');
    choices.setAttribute('aria-label', '表示モード');
    const status = part('currentTheme', element('span'));
    status.setAttribute('role','status');
    const header = heading('palette','配色');
    header.append(status);
    const sets = element('div','colorSets');
    const inputs = [];
    let edited = '';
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
        input.addEventListener('input', () => { edited = theme; });
        label.append(input, title);
        inputs.push(input);
        swatches.append(label);
      }
      set.append(legend,swatches);
      sets.append(set);
    }
    const confirm = button('色を確認', '', () => send('palette',
      {id:edited, value:inputs.map(input => input.value).join(' ')}), 'primary');
    fill('palette', header, choices, sets, group([confirm,
      ...(data.hasColors ? [control('配色の上書きを解除','clearPalette','recovery')] : [])]));
    syncAppearance();
  }

  // A single renderer for all host-provided settings. Text and option labels
  // never become markup. The host binds each control to the displayed revision.
  const pageSlots = ['pageNavigation','pageTitle','pageSummary','pageFilter','pageContent'];
  const pageScroll = new Map();
  let currentPage;
  function settingsLayout(page) {
    if (currentPage != null) pageScroll.set(currentPage, root.scrollTop);
    // Profiles exported before detail slots existed still have a designs slot.
    for (const slot of pageSlots) {
      if (parts.has(slot)) continue;
      const node = build({tag:'div',slot,children:[]});
      parts.get('designs').parentElement.append(node);
    }
    for (const [name, node] of parts) {
      node.hidden = pageSlots.includes(name) !== !!page;
      if (!page && pageSlots.includes(name)) node.replaceChildren();
    }
    html.dataset.page = page || 'overview';
    currentPage = page || 'overview';
  }

  function settingsPicker(prefs) {
    const picker = part('pagePicker',element('select'));
    picker.setAttribute('aria-label','ほかの設定');
    picker.append(new Option('ほかの設定',''));
    for (const item of [...(prefs.page ? prefs.sections || [] : []),...(prefs.more || [])]) {
      if (item.id !== prefs.page) picker.append(new Option(item.title,item.id));
    }
    picker.hidden = picker.options.length < 2;
    picker.addEventListener('change', event => {
      const id = picker.value;
      picker.value = '';
      if (id && event.isTrusted) send('section',{id});
    });
    return picker;
  }

  function settingControl(c, revision) {
    const commit = (value = '') => send('setting', {id:c.id, revision, value});
    let control;
    if (c.kind === 'select') {
      control = element('select');
      control.setAttribute('aria-label',c.title);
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
      const fields = c.inputs.map(item => {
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

  function settingsPage(prefs, heading) {
    const navigation = button('設定に戻る','back',() => send('overview'),'return');
    fill('pageNavigation',navigation,settingsPicker(prefs));
    fill('pageTitle',element('h1','',prefs.title));
    fill('pageSummary',element('p','',prefs.summary));
    parts.get('pageSummary').hidden = !prefs.summary;
    const groups = prefs.groups || [];
    const panels = groups.map(g => {
      const panel = part('group',element('section'));
      panel.dataset.group = g.id;
      if (g.title) panel.append(heading(g.icon || 'settings',g.title));
      if (g.detail) panel.append(part('description',element('p','',g.detail)));
      for (const item of g.items || []) {
        const row = part('row',element('div'));
        if (item.current) row.setAttribute('aria-current','true');
        const info = part('info',element('div'));
        if (item.title) info.append(part('title',element('h3','',item.title)));
        if (item.detail) info.append(part('detail',element('p','',item.detail)));
        if (info.childElementCount) row.append(info);
        if (item.diagram) row.append(settingsDiagram(item,prefs.revision));
        else if (item.controls?.length) row.append(part('controls',group(
          item.controls.map(control => settingControl(control,prefs.revision)))));
        panel.append(row);
      }
      return panel;
    });
    const missing = empty('settings', panels.length ? '一致する項目はありません' : '項目はありません');
    const content = parts.get('pageContent');
    const previous = content.querySelector('[data-part=diagram]');
    const pan = previous && [previous.scrollLeft,previous.scrollTop];
    fill('pageContent',...panels,missing);
    if (pan) content.querySelector('[data-part=diagram]')?.scrollTo(...pan);
    const filter = element('input');
    filter.type = 'search';
    filter.setAttribute('aria-label','設定項目を絞り込む');
    filter.placeholder = '項目を絞り込む';
    const filterSlot = parts.get('pageFilter');
    filterSlot.hidden = !!content.querySelector('[data-control=search]') || groups.reduce((sum,g) => sum + (g.items || []).length,0) < 8;
    function apply() {
      const term = filter.value.trim().toLocaleLowerCase();
      for (const panel of panels) {
        const matches = panel.querySelector('h2')?.textContent.toLocaleLowerCase().includes(term);
        const rows = panel.querySelectorAll('[data-part=row]');
        for (const row of rows) row.hidden = !!term && !matches && !row.textContent.toLocaleLowerCase().includes(term);
        panel.hidden = !!term && !matches && !Array.from(rows).some(row => !row.hidden);
      }
      missing.hidden = panels.some(panel => !panel.hidden);
    }
    filter.addEventListener('input',apply);
    if (!filterSlot.hidden) filter.value = filterSlot.firstChild?.value || '';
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
    const prefs = data.preferences || {};
    const page = data.private ? 'files' : prefs.page;
    const changed = currentPage !== (page || 'overview');
    settingsLayout(page);
    if (changed) parts.get('pageFilter')?.replaceChildren();
    const heading = (symbol,label) => {
      const h = element('h2');
      h.append(icon(symbol),label);
      return h;
    };
    if (data.private) {
      fill('pageNavigation',button('設定を閉じる','back',() => send('close',{id:'settings'}),'return'));
      fill('pageTitle',element('h1','','ローカルファイル'));
      fill('pageSummary',element('p','','プライベート閲覧ではファイルの表示だけを変更できます。'));
      parts.get('pageFilter').hidden = true;
      const files = part('group',element('section'));
      files.dataset.group = 'directory';
      files.append(heading('directory','フォルダの表示'), hiddenFiles(prefs));
      fill('pageContent',files);
      return;
    }
    if (page) {
      settingsPage(prefs, heading);
      root.scrollTop = pageScroll.get(currentPage) || 0;
      return;
    }
    const control = (label, kind, symbol, primary = false) =>
      button(label, symbol, () => send(kind),primary ? 'primary' : 'secondary');
    fill('profile',element('h1', '', '設定'),element('p','',data.profileName),
      element('span','copyable',data.profile));
    paletteEditor(data, heading, control);
    const design = [heading('designs','デザイン'),element('p','','タブの配置や各画面の見た目は、編集用フォルダのHTMLとCSSで変更できます。')];
    if (data.warning) design.push(element('p','warning',data.warning));
    if (data.pending) design.push(group([control('適用待ちの変更を確認','review','designs',true)]));
    design.push(group([control('編集用フォルダ','draft','directory'),control('プレビュー','preview','designs'),
      control('読み込む','import','import'),control('書き出す','export','export')]));
    fill('designs', ...design);
    fill('preferences',heading('settings','ブラウザ'),hiddenFiles(prefs),group([control('詳細設定','advanced','settings')]));
    const sections = (data.preferences?.sections || []).map(({id,title}) =>
      button(title, '', () => send('section', {id}), 'secondary'));
    if (parts.has('sections')) parts.get('sections').hidden = !sections.length && !prefs.more?.length;
    fill('sections',heading('designs','管理'), group([...sections,settingsPicker(prefs)]));
    fill('recovery',heading('recovery','デザインの復元'),element('p','','表示が崩れたときは、アプリの「デザイン」メニューからも標準に戻せます。'),
      group([control('直前のデザインを確認','rollback','recovery'),control('標準に戻す','reset','')]));
    fill('about', 'Gargantua');
    root.scrollTop = pageScroll.get(currentPage) || 0;
  }

  function review() {
    const select = kind => invoke('review_action', {kind,token:state.token}).catch(refresh);
    const buttons = [['shell','外枠'],['agent','エージェント'],['directory','フォルダ'],['settings','設定'],['settingsPage','管理']].map(([id,title]) => {
      const b = button(title, '', () => select(id), 'screen');
      b.setAttribute('aria-current',String(state.screen === id));
      return b;
    });
    const alternative = html.dataset.theme === 'dark' ? 'light' : 'dark';
    const switchTheme = button(appearances[alternative] + 'でプレビュー', alternative, () => select(alternative));
    const apply = button('適用…','',() => select('apply'),'primary');
    apply.disabled = state.valid !== true;
    root.replaceChildren(element('h3','truncate', 'プレビュー  /  ' + state.name),...buttons, switchTheme,
      element('span','warning',state.valid === false ? '外枠の配置を確認' : ''),
      button('取消','',() => select('cancel'),'secondary'), apply);
  }

  const observer = new ResizeObserver(queueMeasurement);
  async function refresh() {
    const request = ++renderId;
    const next = await invoke('present').catch(() => null);
    if (!next || request !== renderId || composing) return;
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
    html.dataset.mode = next.data.mode || next.role;
    html.dataset.private = String(!!next.data.private);
    html.dataset.loading = String(!!next.data.loading);
    html.toggleAttribute('data-sample',next.sample);
    root.inert = next.sample;
    const key = JSON.stringify([next.role,next.version,next.css,next.palette,next.layout,next.data.profile]);
    const mounted = key === layoutKey;
    if (!mounted) {
      layoutKey = key;
      observer.disconnect();
      parts.clear();
      pageScroll.clear();
      currentPage = null;
      delete html.dataset.page;
      lastBounds = null;
      document.getElementById('theme').textContent = next.css;
      document.getElementById('palette').textContent = next.palette;
      root.replaceChildren(...next.layout.map(build));
      if (next.role === 'shell') {
        observer.observe(root);
        for (const item of parts.values()) observer.observe(item);
      }
    }
    if (mounted && previous.epoch === next.epoch && JSON.stringify(previous.data) === JSON.stringify(next.data)) {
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
