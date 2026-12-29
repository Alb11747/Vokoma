import 'package:flutter/widgets.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  // Build target only. Never fall through to native session or player startup.
  debugPrint('Vokoma web has no application screen or playback yet.');
}
