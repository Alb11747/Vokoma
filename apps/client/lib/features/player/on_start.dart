/// What starting the app opens.
enum OnStart {
  lastAnywhere('Last video on any device'),
  lastHere('Last video on this device'),
  startScreen('Start screen');

  const OnStart(this.label);
  final String label;
}
