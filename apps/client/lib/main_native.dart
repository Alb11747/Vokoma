import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:path_provider/path_provider.dart';

import 'api/api.dart';
import 'api/token_store.dart';
import 'engine/mpv_engine.dart';
import 'features/browser/browser_screen.dart';
import 'features/login/login_screen.dart';
import 'sync/sync_client.dart';
import 'sync/native_watch_store.dart';
import 'updates/update_service.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  MpvEngine.initialize();

  final store = SecureTokenStore();
  Api? api;
  String? restoreError;
  try {
    api = await Api.restore(store);
  } catch (error) {
    // A keystore that cannot be read must not stop the app from starting;
    // the user can still log in, and sees why the old session is gone.
    restoreError = 'Could not read the saved session: $error';
  }
  final folder = Directory('${(await getApplicationSupportDirectory()).path}/watch');
  HardwareKeyboard.instance.addHandler((_) {
    UpdateService.instance.interact();
    return false;
  });
  unawaited(UpdateService.instance.start());
  runApp(
    VokomaApp(
      store: store,
      initialApi: api,
      initialError: restoreError,
      openWatchStore: (api) => NativeWatchStore.open(folder, server: api.server, username: api.username),
      updatesChecked: UpdateService.instance.startupChecked,
    ),
  );
}

class VokomaApp extends StatefulWidget {
  const VokomaApp({
    super.key,
    required this.store,
    required this.openWatchStore,
    required this.updatesChecked,
    this.initialApi,
    this.initialError,
  });

  final TokenStore store;
  final Api? initialApi;
  final String? initialError;
  final WatchStore Function(Api api) openWatchStore;

  /// See [UpdateService.startupChecked].
  final Future<void> updatesChecked;

  @override
  State<VokomaApp> createState() => _VokomaAppState();
}

class _VokomaAppState extends State<VokomaApp> with WidgetsBindingObserver {
  final _navigator = GlobalKey<NavigatorState>();
  Api? _api;
  SyncClient? _sync;
  String? _message;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _message = widget.initialError;
    if (widget.initialApi case final api?) _use(api);
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _sync?.close();
    super.dispose();
  }

  void _use(Api api) {
    _api = api;
    api.onSignedOut = () => _signedOut('The server ended this session. Log in again.');
    WatchStore store;
    try {
      store = widget.openWatchStore(api);
    } catch (error) {
      // Watching must stay possible. The server still gets everything while
      // there is a connection.
      store = NativeWatchStore.inMemory();
      WidgetsBinding.instance.addPostFrameCallback((_) {
        final context = _navigator.currentContext;
        if (context == null || !context.mounted) return;
        unawaited(
          showDialog<void>(
            context: context,
            builder: (dialog) => AlertDialog(
              title: const Text('Watch history cannot be saved on this device'),
              content: Text('It is kept only until the app closes, or on the server while connected.\n\n$error'),
              actions: [TextButton(onPressed: () => Navigator.pop(dialog), child: const Text('OK'))],
            ),
          ),
        );
      });
    }
    // The first sync starts here, at the start of the app.
    _sync = SyncClient(api, store)..active = true;
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) _sync?.active = true;
    if (state == AppLifecycleState.hidden) _sync?.active = false;
  }

  void _signedOut(String? message) {
    _navigator.currentState?.popUntil((route) => route.isFirst);
    setState(() {
      _sync?.close();
      _sync = null;
      _api?.close();
      _api = null;
      _message = message;
    });
  }

  @override
  Widget build(BuildContext context) {
    final api = _api;
    return MaterialApp(
      title: 'Vokoma',
      builder: (context, child) => Listener(onPointerDown: (_) => UpdateService.instance.interact(), child: child),
      navigatorKey: _navigator,
      theme: ThemeData(
        colorScheme: ColorScheme.fromSeed(seedColor: Colors.teal, brightness: Brightness.dark),
      ),
      home: api == null
          ? LoginScreen(
              store: widget.store,
              message: _message,
              onSignedIn: (api) => setState(() {
                _use(api);
                _message = null;
              }),
            )
          : BrowserScreen(
              key: ObjectKey(api),
              api: api,
              sync: _sync!,
              onSignedOut: _signedOut,
              // Not after logging in, only when the app starts.
              openLastAfter: api == widget.initialApi ? widget.updatesChecked : null,
            ),
    );
  }
}
