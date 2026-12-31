// Corre en cada página de la ventana antes que nada (también en la de Nexus).
// No le da ningún permiso: solo cambia clics, zoom y avisos.
(function () {
  if (window.__nexusShell) return; window.__nexusShell = true;
  // Órdenes a la ventana (las únicas que admite de la página; ver capabilities).
  window.__nexusInvoke = function (cmd, args) {
    var I = window.__TAURI_INTERNALS__;
    return (I && I.invoke) ? I.invoke(cmd, args || {}) : Promise.reject('no ipc');
  };
  // «Se ve Nexus»: lo dice la propia página. Una página de error, o una ventana que
  // se ha quedado muerta, no puede decirlo, y entonces el lanzador abre el navegador.
  window.__nexusHere = function () {
    if (window !== window.top || location.hostname !== '127.0.0.1') return;
    window.__nexusInvoke('nx_ready').catch(function () {});
  };
  if (document.readyState === 'loading') document.addEventListener('DOMContentLoaded', window.__nexusHere);
  else window.__nexusHere();
  document.addEventListener('click', function (ev) {
    var a = ev.target && ev.target.closest ? ev.target.closest('a[href]') : null;
    if (!a) return;
    // Los botones de descarga de Shiny abren su enlace en «pestaña nueva»; en una
    // ventana sin pestañas eso se perdía. Sin target, el enlace con «download» descarga.
    if (a.hasAttribute('download') || a.classList.contains('shiny-download-link')) {
      a.removeAttribute('target');
      return;
    }
    // Enlaces de fuera (DOI, PubMed, OSF…): al navegador del sistema.
    var u; try { u = new URL(a.href, location.href); } catch (e) { return; }
    if ((u.protocol === 'http:' || u.protocol === 'https:') &&
        u.hostname !== '127.0.0.1' && u.hostname !== 'localhost') {
      ev.preventDefault(); ev.stopPropagation();
      window.open(u.href, '_blank');
    }
  }, true);
  // Zoom con el teclado. En macOS el menú ya atiende Cmd = − 0, pero no «+», que
  // en el teclado español es otra tecla. En Windows no hay menú: van las tres.
  var MAC = /Mac/.test(navigator.platform);
  document.addEventListener('keydown', function (ev) {
    if (!(MAC ? ev.metaKey : ev.ctrlKey) || ev.altKey) return;
    var dir = ev.key === '+' || (!MAC && ev.key === '=') ? 1
            : !MAC && ev.key === '-' ? -1 : !MAC && ev.key === '0' ? 0 : null;
    if (dir === null || (MAC && ev.code === 'Equal')) return;
    ev.preventDefault();
    window.__nexusInvoke('nx_zoom', { dir: dir }).catch(function () {});
  }, true);
  window.__nexusToast = function (text) {
    var d = document.createElement('div');
    d.textContent = text;
    d.style.cssText = 'position:fixed;right:18px;bottom:18px;z-index:2147483647;' +
      'background:#1f1f1f;color:#fff;padding:10px 14px;border-radius:8px;' +
      'font:13px system-ui,-apple-system,sans-serif;' +
      'box-shadow:0 4px 18px rgba(0,0,0,.25);max-width:420px;opacity:0;transition:opacity .2s';
    document.body.appendChild(d);
    requestAnimationFrame(function () { d.style.opacity = '1'; });
    setTimeout(function () { d.style.opacity = '0'; setTimeout(function () { d.remove(); }, 300); }, 4500);
  };
})();
