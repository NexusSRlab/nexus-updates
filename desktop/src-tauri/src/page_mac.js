// Solo macOS: la barra de título va integrada en la de Nexus.
(function () {
  if (window.__nexusShellMac) return; window.__nexusShellMac = true;
  // Barra de título integrada: el semáforo de macOS flota sobre la barra oscura
  // de Nexus. Se le deja hueco a la izquierda (compensando el zoom, que la
  // carcasa pasa en --nx-shell-zoom) y la barra sirve para arrastrar la ventana
  // ("deep": todo lo que no sea botón, enlace o campo).
  function shellChrome() {
    if (!document.head || document.getElementById('nx-shell-css')) return;
    var st = document.createElement('style');
    st.id = 'nx-shell-css';
    st.textContent =
      'nav.navbar{padding-left:calc(78px / var(--nx-shell-zoom,1)) !important;' +
      'min-height:calc(52px / var(--nx-shell-zoom,1));}' +
      '#nexus-splash{padding-top:28px;}';
    document.head.appendChild(st);
  }
  function markDrag() {
    var nav = document.querySelector('nav.navbar');
    if (nav && !nav.hasAttribute('data-tauri-drag-region')) nav.setAttribute('data-tauri-drag-region', 'deep');
    var sp = document.getElementById('nexus-splash');
    if (sp && !sp.hasAttribute('data-tauri-drag-region')) sp.setAttribute('data-tauri-drag-region', 'deep');
  }
  // El script de arrastre de Tauri no llega a páginas servidas desde
  // 127.0.0.1: el mismo gesto, hecho aquí con el único permiso que tiene la
  // página (mover y maximizar la ventana; ver capabilities/nexus-drag.json).
  var CLICKABLE = /^(A|BUTTON|INPUT|SELECT|TEXTAREA|LABEL|SUMMARY|OPTION)$/;
  function inDragBar(ev) {
    var path = ev.composedPath ? ev.composedPath() : [];
    for (var i = 0; i < path.length; i++) {
      var el = path[i];
      if (!(el instanceof HTMLElement)) continue;
      if (CLICKABLE.test(el.tagName) || el.isContentEditable ||
          /^(button|link|menuitem|tab|checkbox|radio|switch|option)$/.test(el.getAttribute('role') || '') ||
          el.classList.contains('dropdown-menu')) return false;
      var a = el.getAttribute('data-tauri-drag-region');
      if (a === 'false') return false;
      if (a === 'deep') return true;
    }
    return false;
  }
  // Arrastre: la orden nativa de Tauri llega tarde desde esta página y macOS
  // la ignora, así que se sigue el ratón y se recoloca la ventana.
  function inv(cmd, args) { return window.__nexusInvoke('plugin:window|' + cmd, args); }
  var drag = null;
  document.addEventListener('mousedown', function (ev) {
    if (ev.button !== 0 || ev.detail > 1 || !inDragBar(ev)) return;
    ev.preventDefault();
    var d = { sx: ev.screenX, sy: ev.screenY, wx: null, wy: null, busy: false, nx: null, ny: null };
    drag = d;
    Promise.all([inv('outer_position'), inv('scale_factor')]).then(function (r) {
      if (drag !== d) return;
      d.wx = r[0].x / r[1]; d.wy = r[0].y / r[1];
    }).catch(function () { drag = null; });
  }, true);
  function pump() {
    var d = drag;
    if (!d || d.busy || d.wx === null || d.nx === null) return;
    var x = d.nx, y = d.ny; d.nx = null;
    d.busy = true;
    inv('set_position', { value: { Logical: { x: x, y: y } } })
      .catch(function () {}).then(function () { d.busy = false; pump(); });
  }
  document.addEventListener('mousemove', function (ev) {
    var d = drag;
    if (!d) return;
    if (!(ev.buttons & 1)) { drag = null; return; }
    if (d.wx === null) return;
    d.nx = d.wx + (ev.screenX - d.sx);
    d.ny = d.wy + (ev.screenY - d.sy);
    pump();
  }, true);
  document.addEventListener('mouseup', function () { drag = null; }, true);
  document.addEventListener('dblclick', function (ev) {
    if (inDragBar(ev)) { ev.preventDefault(); inv('toggle_maximize').catch(function () {}); }
  }, true);
  function chrome() { shellChrome(); markDrag(); }
  if (document.readyState === 'loading') document.addEventListener('DOMContentLoaded', chrome); else chrome();
  new MutationObserver(markDrag).observe(document.documentElement, { childList: true, subtree: true });
})();
