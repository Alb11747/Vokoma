/// What the web app needs from the browser page around it. An interface,
/// because the implementation only compiles for the browser.
abstract interface class WebPage {
  /// Replaces the app with the sign-in page.
  void openSignIn();

  /// Shows where to get the Windows and Android app, in a new tab.
  void openAppDownloads();

  /// False on an iPhone, for example.
  bool get canFullscreen;

  /// The browser only allows this right after a click or a key press.
  Future<void> toggleFullscreen();
  Future<void> leaveFullscreen();
}
