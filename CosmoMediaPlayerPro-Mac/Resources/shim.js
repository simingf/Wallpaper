/* macOS host shim. Injected before upstream's web/js/bridge.js.
 * The page and bridge.js talk to the Windows host through WebView2's window.chrome.webview
 * (postMessage / addEventListener('message')). This provides the same object on WKWebView,
 * so every upstream web file runs unchanged. The host delivers messages by calling
 * window.__cosmoHost(<object>). */
(function () {
  'use strict';
  if (window.chrome && window.chrome.webview) return;
  var listeners = [];
  window.chrome = window.chrome || {};
  window.chrome.webview = {
    postMessage: function (m) {
      window.webkit.messageHandlers.cosmo.postMessage(typeof m === 'string' ? m : JSON.stringify(m));
    },
    addEventListener: function (type, fn) { if (type === 'message') listeners.push(fn); },
    removeEventListener: function (type, fn) { listeners = listeners.filter(function (f) { return f !== fn; }); }
  };
  // Kept for `CosmoPlayer --snapshot`, which reports them.
  window.__cosmoErrors = [];
  window.addEventListener('error', function (e) { window.__cosmoErrors.push(String(e.message) + ' @' + e.filename + ':' + e.lineno); });
  window.__cosmoHost = function (data) {
    var ev = { data: data };
    for (var i = 0; i < listeners.length; i++) {
      try { listeners[i](ev); } catch (e) { console.error(e); }
    }
  };
})();
