import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:http/http.dart' as http;
import 'package:package_info_plus/package_info_plus.dart';
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'release.dart';

class UpdateService extends ChangeNotifier {
  UpdateService({
    http.Client? client,
    this.publicKey = updatePublicKey,
    String? platform,
    this.installTimeout = const Duration(minutes: 5),
    Future<void> Function(Directory directory, String version)? windowsApply,
    Future<String?> Function(String path)? androidInstall,
    Future<bool> Function()? androidCanInstall,
    Future<void> Function()? androidOpenSetting,
    Future<String?> Function()? windowsError,
  }) : _http = client ?? http.Client(),
       _platform = platform ?? Platform.operatingSystem,
       _windowsApply = windowsApply ?? _launchWindows,
       _androidInstall = androidInstall ?? _installAndroid,
       _androidCanInstall = androidCanInstall ?? _canInstallAndroid,
       _androidOpenSetting = androidOpenSetting ?? _openAndroidSetting,
       _windowsError = windowsError ?? _readWindowsError;
  final String publicKey;
  final String _platform;
  final Duration installTimeout;
  final Future<void> Function(Directory, String) _windowsApply;
  final Future<String?> Function(String) _androidInstall;
  final Future<bool> Function() _androidCanInstall;
  final Future<void> Function() _androidOpenSetting;
  final Future<String?> Function() _windowsError;
  String? applyError;

  /// An update is downloaded, but the user has not allowed Vokoma to install
  /// apps. About / updates explains it; nothing opens Android's setting by
  /// itself.
  bool needsPermission = false;
  AppLifecycleListener? _return;
  final Set<Object> _players = {};
  bool get playerOpen => _players.isNotEmpty;

  /// Reserve synchronously before navigation; release only this player's lease
  /// after its engine and proxy have finished closing.
  VoidCallback reservePlayer() {
    final token = Object();
    _players.add(token);
    interact();
    return () {
      _players.remove(token);
      interact();
    };
  }

  static final instance = UpdateService();
  static const _native = MethodChannel('app.vokoma/updates');
  UpdateChannel channel = UpdateChannel.nightly;
  InstallPolicy policy = InstallPolicy.restart;
  String currentVersion = '0.0.0+0';
  String status = 'Not checked';
  DateTime? lastCheck;
  bool installing = false;
  bool _busy = false;
  bool _ready = false;
  bool _attempted = false;
  DateTime _interaction = DateTime.now();
  late SharedPreferences _preferences;
  late Directory _directory;
  Timer? _timer;

  /// The user came back from Android's setting. Not lost while something else
  /// is running.
  bool _installRequested = false;
  DateTime _nextCheck = DateTime.now();
  final http.Client _http;

  final _startup = Completer<void>();

  /// Completes when a pending update was installed or ruled out at launch. An
  /// open player prevents that, so nothing may open one by itself before.
  Future<void> get startupChecked => _startup.future;

  void interact() => _interaction = DateTime.now();

  Future<void> start() async {
    try {
      final info = await PackageInfo.fromPlatform();
      await initialize(
        preferences: await SharedPreferences.getInstance(),
        directory: Directory('${(await getApplicationSupportDirectory()).path}/updates'),
        version: '${info.version}+${info.buildNumber}',
      );
      _startup.complete();
      await check();
      _timer = Timer.periodic(const Duration(seconds: 30), (_) async {
        if (!_ready || _busy || installing) return;
        if (!DateTime.now().isBefore(_nextCheck)) {
          await check();
        } else {
          _busy = true;
          try {
            await _apply();
          } catch (error) {
            status = 'Update failed: $error';
            notifyListeners();
          } finally {
            _finish();
          }
        }
      });
    } catch (error) {
      if (!_startup.isCompleted) _startup.complete();
      status = 'Updates unavailable: $error';
      notifyListeners();
    }
  }

  Future<void> initialize({
    required SharedPreferences preferences,
    required Directory directory,
    required String version,
  }) async {
    _preferences = preferences;
    channel = UpdateChannel.values.byName(preferences.getString('updateChannel') ?? 'nightly');
    policy = InstallPolicy.values.byName(preferences.getString('installPolicy') ?? 'restart');
    lastCheck = DateTime.tryParse(preferences.getString('updateLastCheck') ?? '');
    currentVersion = version;
    _directory = directory;
    await directory.create(recursive: true);
    _ready = true;
    _busy = true;
    try {
      if (_platform == 'windows') applyError = await _windowsError();
      await _apply(startup: true);
    } catch (error) {
      applyError = 'Pending update failed: $error';
    } finally {
      _finish();
    }
  }

  Future<void> configure(UpdateChannel value, InstallPolicy installPolicy) async {
    if (!_ready || _busy || installing) return;
    _busy = true;
    try {
      await _preferences.setString('updateChannel', value.name);
      await _preferences.setString('installPolicy', installPolicy.name);
      channel = value;
      policy = installPolicy;
    } finally {
      _busy = false;
    }

    notifyListeners();
    await check();
  }

  Future<List<int>> _get(Uri uri) async {
    final response = await _http
        .get(uri, headers: {'Accept': 'application/vnd.github+json'})
        .timeout(const Duration(seconds: 45));
    if (response.statusCode != 200) throw HttpException('Update HTTP ${response.statusCode}');
    return response.bodyBytes;
  }

  Future<void> check() async {
    if (!_ready || _busy || installing) return;
    _busy = true;
    _nextCheck = DateTime.now().add(const Duration(hours: 4));
    status = 'Checking';
    notifyListeners();
    try {
      final release = selectRelease(jsonDecode(utf8.decode(await _get(releaseEndpoint(channel)))), channel);
      if (release['draft'] == true || (channel == UpdateChannel.stable && release['prerelease'] == true)) {
        throw const FormatException('Not a published release on this channel');
      }
      final assets = {
        for (final a in release['assets'] as List) a['name'] as String: Uri.parse(a['browser_download_url'] as String),
      };
      Uri url(String name) {
        final uri = assets[name];
        if (uri == null ||
            uri.scheme != 'https' ||
            uri.host != 'github.com' ||
            !uri.path.startsWith('/Alb11747/Vokoma/releases/download/')) {
          throw const FormatException('Missing or invalid release asset');
        }
        return uri;
      }

      final bytes = await _get(url('update.json'));
      final signature = await _get(url('update.json.sig'));
      if (!await verifyManifest(bytes, signature, publicKey: publicKey)) {
        throw const FormatException('Invalid update signature');
      }
      final manifest = ReleaseManifest.parse(bytes, channel);
      lastCheck = DateTime.now();
      await _preferences.setString('updateLastCheck', lastCheck!.toIso8601String());
      if (ReleaseVersion.parse(manifest.version).compareTo(ReleaseVersion.parse(currentVersion)) <= 0) {
        needsPermission = false;
        status = 'Up to date (channel changes never downgrade)';
        return;
      }
      final asset = manifest.assets[_platform == 'windows' ? 'windows' : 'android'];
      if (asset == null) throw const FormatException('Missing platform package');
      status = 'Downloading ${manifest.version}';
      notifyListeners();
      final file = File('${_directory.path}/${asset.name}');
      if (!await _matches(file, asset)) {
        final response = await _http.send(http.Request('GET', url(asset.name))).timeout(const Duration(seconds: 45));
        if (response.statusCode != 200) throw HttpException('Package HTTP ${response.statusCode}');
        final sink = file.openWrite();
        var count = 0;
        try {
          await for (final chunk in response.stream.timeout(const Duration(seconds: 60))) {
            count += chunk.length;
            if (count > asset.size) throw const FormatException('Package exceeds signed size');
            sink.add(chunk);
          }
        } finally {
          await sink.close();
        }
        if (!await _matches(file, asset)) throw const FormatException('Package hash/size mismatch');
      }
      // Publish pending metadata only after the complete download was authenticated.
      await File('${_directory.path}/update.json.sig').writeAsBytes(signature, flush: true);
      await File('${_directory.path}/update.json').writeAsBytes(bytes, flush: true);
      await for (final old in _directory.list()) {
        // By name: on Windows the listed paths have other separators.
        final name = old.uri.pathSegments.last;
        if (old is File && name != asset.name && (name.endsWith('.nupkg') || name.endsWith('.apk'))) {
          await old.delete();
        }
      }
      _attempted = false;
      status = 'Ready: ${manifest.version}';
      needsPermission = !await _mayInstallPackages();
      await _apply();
    } catch (error) {
      status = 'Update failed: $error';
    } finally {
      _finish();
    }
  }

  /// Ends what set [_busy], and then does what the user asked for meanwhile.
  void _finish() {
    _busy = false;
    notifyListeners();
    if (_installRequested) unawaited(installAfterPermission());
  }

  Future<bool> _mayInstallPackages() async => _platform != 'android' || await _androidCanInstall();

  /// Opens Android's setting. The downloaded update is installed when the user
  /// comes back and has allowed it.
  Future<void> openInstallSetting() async {
    _return?.dispose();
    _return = AppLifecycleListener(
      onResume: () {
        _return?.dispose();
        _return = null;
        unawaited(installAfterPermission());
      },
    );
    try {
      await _androidOpenSetting();
    } catch (error) {
      _return?.dispose();
      _return = null;
      applyError = 'Could not open the setting: $error';
      notifyListeners();
    }
  }

  @visibleForTesting
  Future<void> installAfterPermission() async {
    _installRequested = true;
    if (!_ready || _busy || installing) return;
    _installRequested = false;
    _busy = true;
    try {
      // The user has asked for it, so neither the policy nor the time counts.
      await _apply(requested: true);
    } catch (error) {
      status = 'Update failed: $error';
    } finally {
      _finish();
    }
  }

  Future<bool> _matches(File file, ReleaseAsset asset) async =>
      await file.exists() &&
      await file.length() == asset.size &&
      (await sha256.bind(file.openRead()).first).toString() == asset.sha256;

  Future<void> _apply({bool startup = false, bool requested = false}) async {
    if (_attempted ||
        installing ||
        !mayInstall(
          policy: policy,
          startup: startup || requested,
          playerOpen: playerOpen,
          idleFor: DateTime.now().difference(_interaction),
        )) {
      return;
    }
    if (needsPermission && !await _mayInstallPackages()) return;
    needsPermission = false;
    final metadata = File('${_directory.path}/update.json');
    if (!await metadata.exists()) return;
    final bytes = await metadata.readAsBytes();
    if (!await verifyManifest(
      bytes,
      await File('${_directory.path}/update.json.sig').readAsBytes(),
      publicKey: publicKey,
    )) {
      throw const FormatException('Pending update signature invalid');
    }
    // A channel change invalidates a pending update from the old channel.
    final json = jsonDecode(utf8.decode(bytes)) as Map<String, dynamic>;
    if (json['channel'] != channel.name) return;
    final manifest = ReleaseManifest.parse(bytes, channel);
    if (ReleaseVersion.parse(manifest.version).compareTo(ReleaseVersion.parse(currentVersion)) <= 0) return;
    if (_platform == 'windows' && _preferences.getString('updateAttemptedVersion') == manifest.version) {
      applyError ??=
          'The update to ${manifest.version} did not complete. Automatic retry is disabled for this version.';
      return;
    }
    final asset = manifest.assets[_platform == 'windows' ? 'windows' : 'android']!;
    final file = File('${_directory.path}/${asset.name}');
    if (!await _matches(file, asset)) throw const FormatException('Pending package changed');
    if (!await _mayInstallPackages()) {
      needsPermission = true;
      status = 'Ready: ${manifest.version}';
      notifyListeners();
      return;
    }
    // Re-check after every asynchronous verification; opening a player wins.
    if (!mayInstall(
      policy: policy,
      startup: startup || requested,
      playerOpen: playerOpen,
      idleFor: DateTime.now().difference(_interaction),
    )) {
      return;
    }
    _attempted = true;
    installing = true;
    try {
      if (_platform == 'windows') {
        // Feed is constructed from authenticated bytes, never fetched from the network.
        final feed = {
          'Assets': [
            {
              'PackageId': 'Vokoma',
              'Version': manifest.version,
              'Type': 'Full',
              'FileName': asset.name,
              'SHA1': (await sha1.bind(file.openRead()).first).toString().toUpperCase(),
              'SHA256': asset.sha256.toUpperCase(),
              'Size': asset.size,
            },
          ],
        };
        if (playerOpen) return;
        await File('${_directory.path}/releases.win.json').writeAsString(jsonEncode(feed));
        if (playerOpen) return;
        await _preferences.setString('updateAttemptedVersion', manifest.version);
        await _windowsApply(_directory, manifest.version);
      } else if (_platform == 'android') {
        final result = await _androidInstall(file.path).timeout(
          installTimeout,
          onTimeout: () {
            throw TimeoutException(
              'Android install did not report a result. Check the system installer before trying again.',
            );
          },
        );
        status = result ?? 'Install requested';
        // Do not repeatedly prompt on each timer tick. A new launch/check retries.
        await metadata.delete();
      }
    } catch (error) {
      if (error is PlatformException && error.code == 'approval') {
        // Taken away a moment ago.
        needsPermission = true;
        _attempted = false;
        return;
      }
      status = 'The update could not be installed.';
      final reason = error is PlatformException ? error.message ?? error.code : '$error';
      applyError = reason.contains('Signing certificate mismatch')
          ? 'It is signed with another key than the installed app. Android does not allow that.'
          : reason;
    } finally {
      installing = false;
    }
  }

  static Future<void> _launchWindows(Directory directory, String version) async {
    final launcher = File('${File(Platform.resolvedExecutable).parent.path}/VokomaLauncher.exe');
    if (!await launcher.exists()) throw const FileSystemException('Install the Windows release to enable updates');
    await Process.start(launcher.path, ['--apply', directory.path, '$pid'], mode: ProcessStartMode.detached);
    exit(0);
  }

  static Future<String?> _installAndroid(String path) => _native.invokeMethod<String>('install', {'path': path});
  static Future<bool> _canInstallAndroid() async => (await _native.invokeMethod<bool>('canInstall'))!;
  static Future<void> _openAndroidSetting() => _native.invokeMethod<void>('openInstallSetting');
  static Future<String?> _readWindowsError() async {
    final root = Platform.environment['LOCALAPPDATA'];
    if (root == null) return null;
    final file = File('$root/Vokoma/updater-error.txt');
    return await file.exists() ? file.readAsString() : null;
  }

  @override
  void dispose() {
    _timer?.cancel();
    _return?.dispose();
    _http.close();
    super.dispose();
  }
}
