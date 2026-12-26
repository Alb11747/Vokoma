import 'package:flutter/material.dart';

import 'release.dart';
import 'update_service.dart';

class UpdateScreen extends StatelessWidget {
  const UpdateScreen({super.key, this.benchmark, this.service});

  /// Another one than the app's, for tests.
  final UpdateService? service;

  /// The Benchmark section, shown when signed in.
  final Widget? benchmark;

  @override
  Widget build(BuildContext context) {
    final service = this.service ?? UpdateService.instance;
    return ListenableBuilder(
      listenable: service,
      builder: (context, _) => Scaffold(
        appBar: AppBar(title: const Text('About / updates')),
        body: ListView(
          padding: const EdgeInsets.all(24),
          children: [
            Text('Vokoma ${service.currentVersion}'),
            DropdownButton<UpdateChannel>(
              value: service.channel,
              items: [
                for (final channel in UpdateChannel.values) DropdownMenuItem(value: channel, child: Text(channel.name)),
              ],
              onChanged: (value) async {
                if (value != null) await service.configure(value, service.policy);
              },
            ),
            DropdownButton<InstallPolicy>(
              value: service.policy,
              items: const [
                DropdownMenuItem(value: InstallPolicy.restart, child: Text('Install on next restart')),
                DropdownMenuItem(value: InstallPolicy.idle, child: Text('Install when idle, never during playback')),
              ],
              onChanged: (value) async {
                if (value != null) await service.configure(service.channel, value);
              },
            ),
            Text('Last check: ${service.lastCheck?.toLocal().toString().split('.').first ?? 'Never'}'),
            Text(service.status),
            if (service.applyError != null) Text(service.applyError!),
            if (service.needsPermission) ...[
              const SizedBox(height: 16),
              const Text(
                'An update is downloaded, but Android needs your permission before Vokoma can install it. '
                'Turn on "Allow from this source" on the next screen, then come back. '
                'The update is then installed.',
              ),
              FilledButton(onPressed: service.openInstallSetting, child: const Text('Open the Android setting')),
              const SizedBox(height: 16),
            ],
            OutlinedButton(onPressed: service.check, child: const Text('Check now')),
            ?benchmark,
          ],
        ),
      ),
    );
  }
}
