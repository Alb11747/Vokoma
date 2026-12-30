import 'dart:js_interop';
import 'dart:js_interop_unsafe';

import 'package:web/web.dart' as web;

import 'web_page.dart';

/// Only for the browser: its libraries do not exist elsewhere.
class BrowserPage implements WebPage {
  const BrowserPage();

  @override
  void openSignIn() => web.window.location.replace('/login.html');

  @override
  void openAppDownloads() =>
      web.window.open('https://github.com/Alb11747/Vokoma/releases', '_blank', 'noopener,noreferrer');

  // The property is missing where the browser has no fullscreen for pages.
  @override
  bool get canFullscreen => web.document.has('fullscreenEnabled') && web.document.fullscreenEnabled;

  @override
  Future<void> toggleFullscreen() async {
    if (web.document.fullscreenElement != null) return leaveFullscreen();
    await web.document.documentElement?.requestFullscreen().toDart;
  }

  @override
  Future<void> leaveFullscreen() async {
    if (web.document.fullscreenElement != null) await web.document.exitFullscreen().toDart;
  }
}
