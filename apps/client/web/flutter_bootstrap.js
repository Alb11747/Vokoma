{{flutter_js}}
{{flutter_build_config}}

// Even a glyph we don't ship must never cause a request to Google Fonts.
_flutter.loader.load({
  config: { fontFallbackBaseUrl: new URL('assets/fonts/fallback/', document.baseURI).href },
  serviceWorkerSettings: { serviceWorkerVersion: {{flutter_service_worker_version}} },
});
