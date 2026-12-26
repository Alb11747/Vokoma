import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:cryptography/cryptography.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:vokoma/updates/update_service.dart';
import 'package:vokoma/updates/update_screen.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory directory;
  late SharedPreferences preferences;
  late SimpleKeyPair key;
  late String public;
  final payload = utf8.encode('generated package fixture');
  late List<int> metadata;
  late List<int> signature;
  final requests = <String>[];
  setUp(() async {
    directory = await Directory.systemTemp.createTemp('vokoma-update-test-');
    SharedPreferences.setMockInitialValues({});
    preferences = await SharedPreferences.getInstance();
    key = await Ed25519().newKeyPair();
    public = base64Encode((await key.extractPublicKey()).bytes);
    requests.clear();
  });
  tearDown(() async {
    await directory.delete(recursive: true);
  });

  Future<void> manifest({String version = '0.1.1-nightly.52', String channel = 'nightly'}) async {
    metadata = utf8.encode(
      jsonEncode({
        'schema': 1,
        'channel': channel,
        'version': version,
        'assets': {
          'android': {'name': 'Vokoma.apk', 'size': payload.length, 'sha256': sha256.convert(payload).toString()},
          'windows': {
            'name': 'Vokoma-full.nupkg',
            'size': payload.length,
            'sha256': sha256.convert(payload).toString(),
          },
        },
      }),
    );
    signature = (await Ed25519().sign(metadata, keyPair: key)).bytes;
  }

  Future<void> pending() async {
    await File('${directory.path}/update.json').writeAsBytes(metadata);
    await File('${directory.path}/update.json.sig').writeAsBytes(signature);
    await File('${directory.path}/Vokoma.apk').writeAsBytes(payload);
    await File('${directory.path}/Vokoma-full.nupkg').writeAsBytes(payload);
  }

  http.Client client({bool tamper = false}) => MockClient((request) async {
    requests.add(request.url.path);
    if (request.url.host == 'api.github.com') {
      return http.Response(
        jsonEncode([
          {
            'draft': false,
            'prerelease': true,
            'tag_name': 'nightly-0.1.1-nightly.52',
            'published_at': '2026-01-01T00:00:00Z',
            'assets': [
              for (final name in ['update.json', 'update.json.sig', 'Vokoma.apk', 'Vokoma-full.nupkg'])
                {
                  'name': name,
                  'browser_download_url': 'https://github.com/Alb11747/Vokoma/releases/download/nightly-fixture/$name',
                },
            ],
          },
        ]),
        200,
      );
    }
    return http.Response.bytes(
      request.url.path.endsWith('update.json')
          ? metadata
          : request.url.path.endsWith('.sig')
          ? signature
          : tamper
          ? List.filled(payload.length, 0)
          : payload,
      200,
    );
  });
  Future<void> initialize(UpdateService service, {String version = '0.1.0+1'}) =>
      service.initialize(preferences: preferences, directory: directory, version: version);

  test('episode A finishing shutdown cannot release episode B playback veto', () async {
    await manifest();
    await pending();
    var installs = 0;
    final service = UpdateService(
      publicKey: public,
      platform: 'android',
      androidCanInstall: () async => true,
      androidInstall: (_) async {
        installs++;
        return 'Installed';
      },
    );
    addTearDown(service.dispose);
    final releaseA = service.reservePlayer();
    final shutdownA = Completer<void>();
    final closedA = shutdownA.future.whenComplete(releaseA);
    final releaseB = service.reservePlayer();
    shutdownA.complete();
    await closedA;
    releaseA(); // A duplicate completion must not release B either.
    await initialize(service);
    expect(service.playerOpen, isTrue);
    expect(installs, 0);
    releaseB();
    await initialize(service);
    expect(installs, 1);
    expect(service.playerOpen, isFalse);
  });
  test('a valid signed downgrade never downloads a package or starts installation', () async {
    await manifest();
    var installs = 0;
    final service = UpdateService(
      client: client(),
      publicKey: public,
      platform: 'android',
      androidCanInstall: () async => true,
      androidInstall: (_) async {
        installs++;
        return 'Installed';
      },
    );
    addTearDown(service.dispose);
    await initialize(service, version: '0.2.0+80');
    await service.check();
    expect(service.status, contains('never downgrade'));
    expect(installs, 0);
    expect(requests.where((path) => path.endsWith('.apk')), isEmpty);
    expect(await File('${directory.path}/update.json').exists(), isFalse);
  });
  test('a payload hash mismatch cannot become a pending update', () async {
    await manifest();
    var installs = 0;
    final service = UpdateService(
      client: client(tamper: true),
      publicKey: public,
      platform: 'android',
      androidCanInstall: () async => true,
      androidInstall: (_) async {
        installs++;
        return 'Installed';
      },
    );
    addTearDown(service.dispose);
    await initialize(service);
    await service.check();
    expect(service.status, contains('hash/size mismatch'));
    expect(installs, 0);
    expect(await File('${directory.path}/update.json').exists(), isFalse);
  });
  test('after a check the new package is there and older ones are gone', () async {
    await manifest();
    for (final (platform, name) in [('android', 'Vokoma.apk'), ('windows', 'Vokoma-full.nupkg')]) {
      final old = File('${directory.path}/old-$name');
      await old.writeAsString('old');
      final service = UpdateService(
        client: client(),
        publicKey: public,
        platform: platform,
        windowsError: () async => null,
        androidCanInstall: () async => true,
      );
      addTearDown(service.dispose);
      await initialize(service);
      await service.check();
      expect(service.status, startsWith('Ready'));
      expect(await File('${directory.path}/$name').readAsBytes(), payload);
      expect(await old.exists(), isFalse);
    }
  });
  test('pending metadata from the old channel is ignored at startup', () async {
    await manifest(channel: 'stable', version: '0.2.0');
    await pending();
    var installs = 0;
    final service = UpdateService(
      publicKey: public,
      platform: 'android',
      androidCanInstall: () async => true,
      androidInstall: (_) async {
        installs++;
        return 'Installed';
      },
    );
    addTearDown(service.dispose);
    await initialize(service);
    expect(installs, 0);
    expect(service.applyError, isNull);
    expect(await File('${directory.path}/update.json').exists(), isTrue);
  });
  test('failed Windows version is remembered across launches and checks, and error is visible', () async {
    await manifest();
    await pending();
    var attempts = 0;
    UpdateService service() => UpdateService(
      client: client(),
      publicKey: public,
      platform: 'windows',
      windowsError: () async => 'Velopack could not read the package',
      windowsApply: (_, _) async {
        attempts++;
        throw const FileSystemException('Velopack failed');
      },
    );
    final first = service();
    addTearDown(first.dispose);
    await initialize(first);
    expect(attempts, 1);
    expect(first.installing, isFalse);
    expect(preferences.getString('updateAttemptedVersion'), '0.1.1-nightly.52');
    final second = service();
    addTearDown(second.dispose);
    await initialize(second);
    await second.check();
    expect(attempts, 1);
    expect(second.applyError, contains('Velopack could not read'));
  });
  test('another signature is explained once, in plain words', () async {
    await manifest();
    await pending();
    final service = UpdateService(
      publicKey: public,
      platform: 'android',
      androidCanInstall: () async => true,
      androidInstall: (_) => throw PlatformException(code: 'install', message: 'Signing certificate mismatch'),
    );
    addTearDown(service.dispose);
    await initialize(service);
    expect(service.status, 'The update could not be installed.');
    expect(service.applyError, startsWith('It is signed with another key'));
    expect('${service.status}${service.applyError}', isNot(contains('Exception')));
  });
  test('lost Android callback times out and releases the installation lock', () async {
    await manifest();
    await pending();
    final service = UpdateService(
      publicKey: public,
      platform: 'android',
      installTimeout: const Duration(milliseconds: 1),
      androidCanInstall: () async => true,
      androidInstall: (_) => Completer<String?>().future,
    );
    addTearDown(service.dispose);
    await initialize(service);
    expect(service.installing, isFalse);
    expect(service.applyError, contains('did not report a result'));
  });

  group('without the permission to install', () {
    late bool allowed;
    late List<String> calls;
    setUp(() {
      allowed = false;
      calls = [];
    });
    UpdateService make() {
      final service = UpdateService(
        client: client(),
        publicKey: public,
        platform: 'android',
        androidCanInstall: () async => allowed,
        androidOpenSetting: () async => calls.add('setting'),
        androidInstall: (_) async {
          calls.add('install');
          if (!allowed) throw PlatformException(code: 'approval');
          return 'Installed';
        },
      );
      addTearDown(service.dispose);
      return service;
    }

    test('a start keeps the update and opens nothing', () async {
      await manifest();
      await pending();
      final service = make();
      await initialize(service);
      expect((service.needsPermission, service.applyError), (true, null));
      expect(calls, isEmpty);
      expect(await File('${directory.path}/Vokoma.apk').exists(), isTrue);

      // Back without having allowed it, then with it.
      await service.installAfterPermission();
      expect(service.needsPermission, isTrue);
      expect(calls, isEmpty);
      allowed = true;
      final release = service.reservePlayer();
      await service.installAfterPermission();
      expect(calls, isEmpty, reason: 'a player is open');
      release();
      await service.installAfterPermission();
      expect(service.needsPermission, isFalse);
      expect(calls, ['install']);
      expect(requests, isEmpty, reason: 'nothing is downloaded again');
    });

    test('coming back during a check installs after it, unless a player is open then', () async {
      await manifest();
      for (final playing in [false, true]) {
        calls.clear();
        allowed = false;
        await pending();
        final service = make();
        await initialize(service);
        final check = service.check();
        allowed = true;
        await service.installAfterPermission();
        expect(calls, isEmpty, reason: 'the check is running');
        if (playing) service.reservePlayer();
        await check;
        // The check has told that it is over; the next to tell is the install.
        final done = Completer<void>();
        service.addListener(() {
          if (!done.isCompleted) done.complete();
        });
        await done.future.timeout(const Duration(seconds: 20));
        expect(calls, playing ? isEmpty : ['install'], reason: '${service.status} ${service.applyError}');
      }
    });

    test('a check explains it as soon as the update is there', () async {
      await manifest();
      final service = make();
      await initialize(service);
      expect(service.needsPermission, isFalse);
      await service.check();
      expect((service.needsPermission, service.status), (true, 'Ready: 0.1.1-nightly.52'));
      expect(calls, isEmpty);
    });

    testWidgets('About / updates explains it, and coming back installs', (tester) async {
      final service = make();
      await tester.runAsync(() async {
        await manifest();
        await pending();
        await initialize(service);
      });
      await tester.pumpWidget(MaterialApp(home: UpdateScreen(service: service)));
      expect(find.textContaining('Android needs your permission'), findsOneWidget);
      await tester.tap(find.text('Open the Android setting'));
      await tester.pump();
      expect(calls, ['setting']);
      allowed = true;
      for (final state in [AppLifecycleState.inactive, AppLifecycleState.hidden, AppLifecycleState.paused]) {
        tester.binding.handleAppLifecycleStateChanged(state);
      }
      await tester.runAsync(() async {
        for (final state in [AppLifecycleState.hidden, AppLifecycleState.inactive, AppLifecycleState.resumed]) {
          tester.binding.handleAppLifecycleStateChanged(state);
        }
        await Future<void>.delayed(const Duration(milliseconds: 200));
      });
      await tester.pump();
      expect(calls, ['setting', 'install']);
      expect(find.textContaining('Android needs your permission'), findsNothing);
    });
  });
}
