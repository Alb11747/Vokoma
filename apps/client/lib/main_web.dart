import 'package:flutter/widgets.dart';
import 'package:http/http.dart' as http;

import 'api/web_api.dart';
import 'engine/web_engine.dart';
import 'features/web/web_app.dart';
import 'platform/browser_page.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  runApp(WebApp(api: WebApi(Uri.base, http.Client()), page: const BrowserPage(), createEngine: WebEngine.new));
}
