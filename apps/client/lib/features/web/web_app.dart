import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../api/web_api.dart';
import '../../engine/browser_engine.dart';
import '../../platform/web_page.dart';
import 'web_library_screen.dart';
import 'web_watch.dart';

/// The separate passkey page establishes a cookie before Flutter opens history.
class WebApp extends StatefulWidget {
  const WebApp({
    super.key,
    required this.api,
    required this.page,
    required this.createEngine,
    required this.createWatch,
  });

  final WebApi api;
  final WebPage page;
  final BrowserEngine Function() createEngine;

  /// Called once the session is known, with the device id from the server.
  final FutureOr<WebWatch> Function(String deviceId) createWatch;

  @override
  State<WebApp> createState() => _WebAppState();
}

class _WebAppState extends State<WebApp> with WidgetsBindingObserver {
  WebWatch? _current;
  bool _ended = false;
  late Future<WebWatch> _watch;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    widget.api.onSignedOut = () => unawaited(_signedOut());
    _start();
  }

  void _start() {
    // The builder below shows an error. It can come before that listens.
    _watch = _initialize()..ignore();
  }

  Future<WebWatch> _initialize() async {
    final previous = _current;
    _current = null;
    if (previous != null) await previous.close();
    final id = await widget.api.session();
    if (!mounted || _ended) throw const SessionExpiredException();
    final watch = await widget.createWatch(id);
    if (!mounted || _ended) {
      await watch.close();
      throw const SessionExpiredException();
    }
    _current = watch;
    watch.active(WidgetsBinding.instance.lifecycleState != AppLifecycleState.hidden);
    return watch;
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.hidden) _current?.active(false);
    if (state == AppLifecycleState.resumed) _current?.active(true);
  }

  Future<void> _signedOut() async {
    _ended = true;
    try {
      await _current?.close().timeout(const Duration(seconds: 2));
    } catch (error) {
      debugPrint('Could not finish saving watch history: ${error.runtimeType}');
    } finally {
      if (mounted) widget.page.openSignIn();
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    widget.api.onSignedOut = null;
    unawaited(_current?.close());
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => MaterialApp(
    title: 'Vokoma',
    theme: ThemeData(
      colorScheme: ColorScheme.fromSeed(seedColor: Colors.teal, brightness: Brightness.dark),
    ),
    // Let the focused menu dismiss itself before WidgetsApp handles Escape.
    // A tooltip on the library behind the player can still consume the key.
    builder: (context, child) =>
        Shortcuts(shortcuts: const {SingleActivator(LogicalKeyboardKey.escape): DismissIntent()}, child: child!),
    home: FutureBuilder<WebWatch>(
      future: _watch,
      builder: (context, snapshot) {
        if (snapshot.connectionState == ConnectionState.done) {
          if (snapshot.data case final watch?) {
            return WebLibraryScreen(
              api: widget.api,
              page: widget.page,
              watch: watch,
              retryWatch: () => setState(_start),
              createEngine: widget.createEngine,
            );
          }
          // Without a session the sign-in page is already on its way.
          if (snapshot.error case final error? when error is! SessionExpiredException) {
            return Scaffold(
              body: WebErrorView(error: error, onRetry: () => setState(_start)),
            );
          }
        }
        return const Scaffold(body: Center(child: CircularProgressIndicator()));
      },
    ),
  );
}
