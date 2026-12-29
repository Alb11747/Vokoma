#ifndef RUNNER_FLUTTER_WINDOW_H_
#define RUNNER_FLUTTER_WINDOW_H_

#include <flutter/dart_project.h>
#include <flutter/flutter_view_controller.h>
#include <flutter/method_channel.h>
#include <flutter/standard_method_codec.h>

#include <memory>
#include <string>

#include "win32_window.h"

// A window that does nothing but host a Flutter view.
class FlutterWindow : public Win32Window {
 public:
  // Creates a new FlutterWindow hosting a Flutter view running |project|.
  explicit FlutterWindow(const flutter::DartProject& project);
  virtual ~FlutterWindow();

 protected:
  // Win32Window:
  bool OnCreate() override;
  void OnDestroy() override;
  LRESULT MessageHandler(HWND window, UINT const message, WPARAM const wparam,
                         LPARAM const lparam) noexcept override;

 private:
  // The project to run.
  flutter::DartProject project_;

  // The Flutter instance hosted by this window.
  std::unique_ptr<flutter::FlutterViewController> flutter_controller_;

  // "vokoma/window": the modes the player can put the window in. The other
  // side is lib/platform/window.dart.
  std::unique_ptr<flutter::MethodChannel<flutter::EncodableValue>> window_channel_;

  enum class WindowMode { kNormal, kFullscreen, kPip };

  // Every change goes through the normal window, so there is only one state to
  // save and restore. Returns what failed, or an empty string. After a failure
  // |mode_| says what the window is: normal, or still the mode that could not be
  // undone. Asking for another mode then tries again.
  std::string SetMode(WindowMode mode, double opacity);
  bool EnterFullscreen(HWND hwnd);
  bool EnterPip(HWND hwnd);
  // Undoes everything the other modes change. Until all of it has worked, the
  // mode, the saved window and the exit button stay, so it can be repeated.
  bool RestoreNormal(HWND hwnd);

  // Leaves picture-in-picture without being asked by the player, and tells it
  // whether that worked.
  void LeavePip(const std::string& error);
  // Stops the timer and removes the exit button and the subclass.
  void ReleasePip();
  // Solid while the modifier is held, else see-through and click-through.
  bool SetPipAdjusting(HWND hwnd, bool adjusting);
  void PollPipModifier(HWND hwnd);
  LRESULT PipHitTest(HWND hwnd, LPARAM lparam);
  bool CreateExitButton(HWND hwnd);
  bool LayoutExitButton(HWND hwnd);

  WindowMode mode_ = WindowMode::kNormal;
  bool changing_mode_ = false;
  // The window may be partly normal. It must not let clicks through again.
  bool restore_failed_ = false;

  // The normal window, saved when leaving it.
  LONG_PTR saved_style_ = 0;
  LONG_PTR saved_ex_style_ = 0;
  WINDOWPLACEMENT saved_placement_ = {sizeof(WINDOWPLACEMENT)};

  BYTE pip_alpha_ = 255;
  bool pip_adjusting_ = false;
  // Inside Windows' own loop for dragging and resizing.
  bool pip_moving_ = false;
  HWND pip_child_ = nullptr;
  HWND exit_window_ = nullptr;
  HWND exit_button_ = nullptr;
  HFONT exit_font_ = nullptr;
  UINT exit_font_dpi_ = 0;
};

#endif  // RUNNER_FLUTTER_WINDOW_H_
