#include "flutter_window.h"

#include <commctrl.h>
#include <flutter_windows.h>
#include <windowsx.h>

#include <algorithm>
#include <cmath>
#include <optional>
#include <variant>

#include "flutter/generated_plugin_registrant.h"
#include "numpad.h"

namespace {

// The single runner window installs the hook on its message-loop thread.
// No Flutter calls, logging or allocation on the keyboard input path.
constexpr UINT kNumpadMessage = WM_APP + 0x56;
HHOOK keyboard_hook = nullptr;
HWND player_window = nullptr;
int activation = 0;
Numpad numpad;

bool Held(int key) {
  return (GetAsyncKeyState(key) & 0x8000) != 0;
}

LRESULT CALLBACK PlaybackKey(int code, WPARAM message, LPARAM data) {
  if (code == HC_ACTION) {
    const auto& key = *reinterpret_cast<const KBDLLHOOKSTRUCT*>(data);
    const int digit = NumpadDigit(key.scanCode, (key.flags & LLKHF_EXTENDED) != 0);
    if (digit && key.vkCode != VK_PACKET) {
      const bool up = (key.flags & LLKHF_UP) != 0;
      const bool injected = (key.flags & LLKHF_INJECTED) != 0;
      auto& press = numpad.presses[injected][digit - 1];
      const bool first = !up && !press;
      // The hook runs before the OS updates key state. Don't take over a
      // repeat of a key already down when the hook was installed.
      const bool held_before_install = first && Held(static_cast<int>(key.vkCode));
      const bool alt = (key.flags & LLKHF_ALTDOWN) != 0 || Held(VK_MENU);
      const bool other = held_before_install || Held(VK_SHIFT) || Held(VK_CONTROL) ||
                         Held(VK_LWIN) || Held(VK_RWIN);
      const auto decision = numpad.Handle(digit, up, injected, alt, other, activation);
      if (decision == KeyDecision::dispatch) {
        if (!PostMessage(player_window, kNumpadMessage, digit, activation)) {
          // A full queue must not eat a new press with no playback action.
          if (!first) return 1;
          press = -1;
        } else {
          return 1;
        }
      } else if (decision == KeyDecision::consume) {
        if (activation < 0 && up && !numpad.OwnsPress()) {
          PostMessage(player_window, kNumpadMessage, 0, 0);
        }
        return 1;
      }
    }
  }
  return CallNextHookEx(nullptr, code, message, data);
}

bool StopNumpad() {
  activation = -1;
  if (keyboard_hook && !UnhookWindowsHookEx(keyboard_hook)) return false;
  keyboard_hook = nullptr;
  player_window = nullptr;
  numpad = {};
  return true;
}

// Zero suspends new presses. On detach finish any swallowed pairs first.
bool SetNumpad(HWND window, int session) {
  activation = session;
  if (session < 0 && !numpad.OwnsPress()) return StopNumpad();
  if (session > 0 && !keyboard_hook) {
    player_window = window;
    keyboard_hook = SetWindowsHookEx(WH_KEYBOARD_LL, PlaybackKey, GetModuleHandle(nullptr), 0);
    if (!keyboard_hook) {
      activation = 0;
      return false;
    }
  }
  return true;
}

constexpr wchar_t kExitWindowClass[] = L"VOKOMA_PIP_EXIT";
constexpr WORD kExitButtonId = 0x5650;
constexpr UINT_PTR kPipTimerId = 0x5650;
constexpr UINT_PTR kPipSubclassId = 1;

// Often enough that the window feels solid as soon as the keys are down.
constexpr UINT kPipPollMs = 50;

// The player offers 30% and more. Less would be hard to find again.
constexpr double kMinPipOpacity = 0.2;

// Sizes at 96 dpi.
constexpr int kPipWidth = 480;
constexpr int kPipHeight = 270;
constexpr int kPipMinWidth = 240;
constexpr int kPipMinHeight = 135;
constexpr int kPipMargin = 16;
constexpr int kPipResizeBorder = 12;
constexpr int kExitWidth = 72;
constexpr int kExitHeight = 26;

int Scaled(HWND hwnd, int size) {
  return MulDiv(size, static_cast<int>(FlutterDesktopGetDpiForHWND(hwnd)), 96);
}

// SetWindowLongPtr returns the old value, so 0 alone does not mean an error.
bool SetLong(HWND hwnd, int index, LONG_PTR value) {
  SetLastError(ERROR_SUCCESS);
  return SetWindowLongPtr(hwnd, index, value) != 0 || GetLastError() == ERROR_SUCCESS;
}

// The Flutter view covers the whole window. While it is subclassed, the mouse
// reaches the window below it, which Windows can then drag and resize.
LRESULT CALLBACK PassHitTestToParent(HWND hwnd, UINT message, WPARAM wparam, LPARAM lparam,
                                     UINT_PTR id, DWORD_PTR) {
  if (message == WM_NCHITTEST) {
    return HTTRANSPARENT;
  }
  if (message == WM_NCDESTROY) {
    RemoveWindowSubclass(hwnd, PassHitTestToParent, id);
  }
  return DefSubclassProc(hwnd, message, wparam, lparam);
}

// Holds the exit button and passes its clicks on to the main window.
LRESULT CALLBACK ExitWindowProc(HWND hwnd, UINT message, WPARAM wparam, LPARAM lparam) {
  if (message == WM_COMMAND) {
    // Posted, because the main window destroys this one in response.
    PostMessage(GetWindow(hwnd, GW_OWNER), WM_COMMAND, wparam, lparam);
    return 0;
  }
  return DefWindowProc(hwnd, message, wparam, lparam);
}

}  // namespace

FlutterWindow::FlutterWindow(const flutter::DartProject& project)
    : project_(project) {}

FlutterWindow::~FlutterWindow() {}

bool FlutterWindow::OnCreate() {
  if (!Win32Window::OnCreate()) {
    return false;
  }

  RECT frame = GetClientArea();

  // The size here must match the window dimensions to avoid unnecessary surface
  // creation / destruction in the startup path.
  flutter_controller_ = std::make_unique<flutter::FlutterViewController>(
      frame.right - frame.left, frame.bottom - frame.top, project_);
  // Ensure that basic setup of the controller was successful.
  if (!flutter_controller_->engine() || !flutter_controller_->view()) {
    return false;
  }
  RegisterPlugins(flutter_controller_->engine());

  window_channel_ = std::make_unique<flutter::MethodChannel<flutter::EncodableValue>>(
      flutter_controller_->engine()->messenger(), "vokoma/window",
      &flutter::StandardMethodCodec::GetInstance());
  window_channel_->SetMethodCallHandler(
      [this](const flutter::MethodCall<flutter::EncodableValue>& call,
             std::unique_ptr<flutter::MethodResult<flutter::EncodableValue>> result) {
        if (call.method_name() == "setNumpad") {
          const auto* session = std::get_if<int32_t>(call.arguments());
          if (!session) {
            result->Error("bad_args", "Expected a numpad activation number");
          } else if (!SetNumpad(GetHandle(), *session)) {
            result->Error("hook_failed", "Could not change the global numpad shortcuts");
          } else {
            result->Success();
          }
        } else if (call.method_name() == "setMode") {
          const auto* args = std::get_if<flutter::EncodableMap>(call.arguments());
          const std::string* name = nullptr;
          const double* opacity = nullptr;
          if (args) {
            auto it = args->find(flutter::EncodableValue("mode"));
            if (it != args->end()) name = std::get_if<std::string>(&it->second);
            it = args->find(flutter::EncodableValue("opacity"));
            if (it != args->end()) opacity = std::get_if<double>(&it->second);
          }
          WindowMode mode = WindowMode::kNormal;
          bool valid = name != nullptr;
          if (name && *name == "fullscreen") {
            mode = WindowMode::kFullscreen;
          } else if (name && *name == "pip") {
            mode = WindowMode::kPip;
            // Also false for NaN.
            valid = opacity && *opacity >= kMinPipOpacity && *opacity <= 1.0;
          } else if (name && *name != "normal") {
            valid = false;
          }
          if (!valid) {
            result->Error("bad_args", "setMode takes a mode, and an opacity for pip");
            return;
          }
          const std::string error = SetMode(mode, opacity ? *opacity : 1.0);
          if (error.empty()) {
            result->Success();
          } else {
            const char* now = mode_ == WindowMode::kPip          ? "pip"
                              : mode_ == WindowMode::kFullscreen ? "fullscreen"
                                                                 : "normal";
            result->Error("window_failed", error, flutter::EncodableValue(now));
          }
        } else {
          result->NotImplemented();
        }
      });
  SetChildContent(flutter_controller_->view()->GetNativeWindow());

  flutter_controller_->engine()->SetNextFrameCallback([&]() {
    this->Show();
  });

  // Flutter can complete the first frame before the "show window" callback is
  // registered. The following call ensures a frame is pending to ensure the
  // window is shown. It is a no-op if the first frame hasn't completed yet.
  flutter_controller_->ForceRedraw();

  return true;
}

std::string FlutterWindow::SetMode(WindowMode mode, double opacity) {
  HWND hwnd = GetHandle();
  if (!hwnd) {
    return "The window is closed";
  }
  if (mode == mode_ && !restore_failed_) {
    return "";
  }
  changing_mode_ = true;
  std::string error;
  if (mode_ != WindowMode::kNormal && !RestoreNormal(hwnd)) {
    error = "Could not restore the window (error " + std::to_string(GetLastError()) + ")";
  }
  if (error.empty() && mode != WindowMode::kNormal) {
    saved_style_ = GetWindowLongPtr(hwnd, GWL_STYLE);
    saved_ex_style_ = GetWindowLongPtr(hwnd, GWL_EXSTYLE);
    saved_placement_.length = sizeof(WINDOWPLACEMENT);
    if (!GetWindowPlacement(hwnd, &saved_placement_)) {
      error = "Could not read the window's place";
    } else {
      // Set first: the messages sent during the change depend on it.
      mode_ = mode;
      pip_alpha_ = static_cast<BYTE>(std::lround(opacity * 255));
      const bool entered =
          mode == WindowMode::kFullscreen ? EnterFullscreen(hwnd) : EnterPip(hwnd);
      if (!entered) {
        error = "Could not change the window (error " + std::to_string(GetLastError()) + ")";
        if (!RestoreNormal(hwnd)) {
          error += ", nor restore it";
          // It may have failed before there was a button to try again with.
          if (mode == WindowMode::kPip && !IsWindowVisible(exit_window_)) {
            CreateExitButton(hwnd);
          }
        }
      }
    }
  }
  changing_mode_ = false;
  return error;
}

bool FlutterWindow::EnterFullscreen(HWND hwnd) {
  MONITORINFO monitor = {sizeof(MONITORINFO)};
  if (!GetMonitorInfo(MonitorFromWindow(hwnd, MONITOR_DEFAULTTONEAREST), &monitor)) {
    return false;
  }
  const RECT& r = monitor.rcMonitor;
  return SetLong(hwnd, GWL_STYLE, saved_style_ & ~(WS_OVERLAPPEDWINDOW | WS_MAXIMIZE)) &&
         SetWindowPos(hwnd, HWND_TOP, r.left, r.top, r.right - r.left, r.bottom - r.top,
                      SWP_NOOWNERZORDER | SWP_FRAMECHANGED);
}

bool FlutterWindow::EnterPip(HWND hwnd) {
  MONITORINFO monitor = {sizeof(MONITORINFO)};
  if (!GetMonitorInfo(MonitorFromWindow(hwnd, MONITOR_DEFAULTTONEAREST), &monitor)) {
    return false;
  }
  const RECT& work = monitor.rcWork;
  const int margin = Scaled(hwnd, kPipMargin);
  const int width = std::min<int>(Scaled(hwnd, kPipWidth), work.right - work.left - 2 * margin);
  const int height =
      std::min<int>(Scaled(hwnd, kPipHeight), work.bottom - work.top - 2 * margin);

  // Windows resizes only windows with WS_THICKFRAME. WM_NCCALCSIZE takes away
  // the frame that comes with it. Without WS_MAXIMIZEBOX a drag to the edge of
  // the screen does not snap.
  const LONG_PTR style =
      (saved_style_ & ~(WS_OVERLAPPEDWINDOW | WS_MAXIMIZE)) | WS_POPUP | WS_THICKFRAME;
  if (!SetLong(hwnd, GWL_STYLE, style) ||
      !SetWindowPos(hwnd, HWND_TOPMOST, work.right - margin - width,
                    work.bottom - margin - height, width, height, SWP_FRAMECHANGED)) {
    return false;
  }
  pip_child_ = flutter_controller_->view()->GetNativeWindow();
  if (!SetWindowSubclass(pip_child_, PassHitTestToParent, kPipSubclassId, 0)) {
    return false;
  }
  // A window that lets clicks through gets no input, so the modifier has to be
  // asked for. This reads the state of two keys and needs no keyboard hook.
  // Clicks pass through only once there is a way back.
  return CreateExitButton(hwnd) && SetTimer(hwnd, kPipTimerId, kPipPollMs, nullptr) != 0 &&
         SetPipAdjusting(hwnd, false);
}

bool FlutterWindow::RestoreNormal(HWND hwnd) {
  if (pip_moving_) {
    // Ends Windows' loop, which would move the restored window.
    ReleaseCapture();
    pip_moving_ = false;
  }
  // The order matters when a step fails. The window takes clicks again first,
  // and it stays on top, together with the exit button, until the end.
  // SetWindowPlacement maximizes the window again. It might do nothing if the
  // style already said so. Only SetWindowPos may change WS_EX_TOPMOST.
  constexpr LONG_PTR kTopmost = WS_EX_TOPMOST;
  const LONG_PTR ex_style =
      (saved_ex_style_ & ~kTopmost) | (GetWindowLongPtr(hwnd, GWL_EXSTYLE) & kTopmost);
  const HWND order = (saved_ex_style_ & kTopmost) ? HWND_TOPMOST : HWND_NOTOPMOST;
  if (!SetLong(hwnd, GWL_EXSTYLE, ex_style) ||
      !SetLong(hwnd, GWL_STYLE, saved_style_ & ~static_cast<LONG_PTR>(WS_MAXIMIZE)) ||
      !SetWindowPlacement(hwnd, &saved_placement_) ||
      !SetWindowPos(hwnd, order, 0, 0, 0, 0,
                    SWP_NOMOVE | SWP_NOSIZE | SWP_NOACTIVATE | SWP_NOOWNERZORDER |
                        SWP_FRAMECHANGED)) {
    restore_failed_ = true;
    pip_adjusting_ = (GetWindowLongPtr(hwnd, GWL_EXSTYLE) & WS_EX_TRANSPARENT) == 0;
    return false;
  }
  restore_failed_ = false;
  const bool was_pip = mode_ == WindowMode::kPip;
  mode_ = WindowMode::kNormal;
  if (was_pip) {
    ReleasePip();
    // A window that is no longer layered has to be drawn anew.
    RedrawWindow(hwnd, nullptr, nullptr,
                 RDW_ERASE | RDW_INVALIDATE | RDW_FRAME | RDW_ALLCHILDREN);
    if (flutter_controller_) {
      flutter_controller_->ForceRedraw();
    }
  }
  return true;
}

void FlutterWindow::LeavePip(const std::string& error) {
  if (mode_ != WindowMode::kPip) {
    return;
  }
  std::string message = SetMode(WindowMode::kNormal, 1.0);
  if (message.empty()) {
    message = error;
  }
  if (window_channel_) {
    window_channel_->InvokeMethod(
        mode_ == WindowMode::kNormal ? "pipExited" : "pipExitFailed",
        std::make_unique<flutter::EncodableValue>(message.empty()
                                                      ? flutter::EncodableValue()
                                                      : flutter::EncodableValue(message)));
  }
}

void FlutterWindow::ReleasePip() {
  if (HWND hwnd = GetHandle()) {
    KillTimer(hwnd, kPipTimerId);
  }
  pip_moving_ = false;
  if (pip_child_) {
    RemoveWindowSubclass(pip_child_, PassHitTestToParent, kPipSubclassId);
    pip_child_ = nullptr;
  }
  if (exit_window_) {
    // Destroys the button inside, too. Windows may already have done it,
    // because it belongs to the main window.
    if (IsWindow(exit_window_)) {
      DestroyWindow(exit_window_);
    }
    exit_window_ = nullptr;
    exit_button_ = nullptr;
  }
  if (exit_font_) {
    DeleteObject(exit_font_);
    exit_font_ = nullptr;
    exit_font_dpi_ = 0;
  }
  pip_adjusting_ = false;
}

bool FlutterWindow::SetPipAdjusting(HWND hwnd, bool adjusting) {
  // For a layered window WS_EX_TRANSPARENT means that clicks go to whatever is
  // behind it, also in other apps.
  LONG_PTR ex_style = GetWindowLongPtr(hwnd, GWL_EXSTYLE) | WS_EX_LAYERED | WS_EX_TRANSPARENT;
  if (adjusting) {
    ex_style &= ~static_cast<LONG_PTR>(WS_EX_TRANSPARENT);
  }
  if (!SetLong(hwnd, GWL_EXSTYLE, ex_style) ||
      !SetLayeredWindowAttributes(hwnd, 0, adjusting ? BYTE{255} : pip_alpha_, LWA_ALPHA)) {
    return false;
  }
  pip_adjusting_ = adjusting;
  return true;
}

void FlutterWindow::PollPipModifier(HWND hwnd) {
  // Letting go of the keys during a drag must not cut it off.
  if (pip_moving_) {
    return;
  }
  // The left Alt key only: Windows reports AltGr as Ctrl and the right one, so
  // typing "@" on some keyboards would otherwise make the window solid.
  const bool held = (GetAsyncKeyState(VK_CONTROL) & 0x8000) != 0 &&
                    (GetAsyncKeyState(VK_LMENU) & 0x8000) != 0;
  if (held == pip_adjusting_ || (restore_failed_ && !held)) {
    return;
  }
  // After a failed restore the user tries again, not this timer.
  if (!SetPipAdjusting(hwnd, held) && !restore_failed_) {
    LeavePip("Could not change the window (error " + std::to_string(GetLastError()) + ")");
  }
}

LRESULT FlutterWindow::PipHitTest(HWND hwnd, LPARAM lparam) {
  RECT r;
  if (!pip_adjusting_ || !GetWindowRect(hwnd, &r)) {
    return HTTRANSPARENT;
  }
  const int border = Scaled(hwnd, kPipResizeBorder);
  const int x = GET_X_LPARAM(lparam);
  const int y = GET_Y_LPARAM(lparam);
  const bool left = x < r.left + border;
  const bool right = x >= r.right - border;
  if (y < r.top + border) {
    return left ? HTTOPLEFT : right ? HTTOPRIGHT : HTTOP;
  }
  if (y >= r.bottom - border) {
    return left ? HTBOTTOMLEFT : right ? HTBOTTOMRIGHT : HTBOTTOM;
  }
  return left ? HTLEFT : right ? HTRIGHT : HTCAPTION;
}

// A window of its own, because the main one lets all clicks through. It is a
// standard button, so screen readers can name and press it.
bool FlutterWindow::CreateExitButton(HWND hwnd) {
  const HINSTANCE instance = GetModuleHandle(nullptr);
  WNDCLASS window_class{};
  window_class.hCursor = LoadCursor(nullptr, IDC_ARROW);
  window_class.lpszClassName = kExitWindowClass;
  window_class.hInstance = instance;
  window_class.lpfnWndProc = ExitWindowProc;
  if (!RegisterClass(&window_class) && GetLastError() != ERROR_CLASS_ALREADY_EXISTS) {
    return false;
  }
  if (exit_window_) {
    DestroyWindow(exit_window_);  // From an attempt that failed halfway.
    exit_window_ = nullptr;
    exit_button_ = nullptr;
  }
  // Owned by the main window, so it stays above it and is hidden with it.
  exit_window_ = CreateWindowEx(WS_EX_TOPMOST | WS_EX_TOOLWINDOW | WS_EX_NOACTIVATE,
                                kExitWindowClass, L"Vokoma picture-in-picture", WS_POPUP, 0, 0,
                                0, 0, hwnd, nullptr, instance, nullptr);
  if (!exit_window_) {
    return false;
  }
  exit_button_ = CreateWindowEx(
      0, L"BUTTON", L"Exit PiP", WS_CHILD | WS_VISIBLE | WS_TABSTOP | BS_PUSHBUTTON, 0, 0, 0, 0,
      exit_window_, reinterpret_cast<HMENU>(static_cast<UINT_PTR>(kExitButtonId)), instance,
      nullptr);
  if (!exit_button_) {
    return false;
  }
  if (!LayoutExitButton(hwnd)) {
    return false;
  }
  ShowWindow(exit_window_, SW_SHOWNOACTIVATE);
  return IsWindowVisible(exit_window_) != 0;
}

bool FlutterWindow::LayoutExitButton(HWND hwnd) {
  RECT r;
  if (!exit_button_ || !GetWindowRect(hwnd, &r)) {
    return false;
  }
  const int width = Scaled(hwnd, kExitWidth);
  const int height = Scaled(hwnd, kExitHeight);
  // Leaves the edges free for resizing.
  const int inset = Scaled(hwnd, kPipResizeBorder);
  if (!SetWindowPos(exit_window_, nullptr, r.right - inset - width, r.top + inset, width, height,
                    SWP_NOZORDER | SWP_NOACTIVATE) ||
      !MoveWindow(exit_button_, 0, 0, width, height, TRUE)) {
    return false;
  }

  const UINT dpi = FlutterDesktopGetDpiForHWND(hwnd);
  if (dpi == exit_font_dpi_) {
    return true;
  }
  HFONT font = CreateFont(-Scaled(hwnd, 12), 0, 0, 0, FW_NORMAL, FALSE, FALSE, FALSE,
                          DEFAULT_CHARSET, OUT_DEFAULT_PRECIS, CLIP_DEFAULT_PRECIS,
                          CLEARTYPE_QUALITY, DEFAULT_PITCH | FF_DONTCARE, L"Segoe UI");
  if (!font) {
    return true;  // The button keeps the font it has.
  }
  SendMessage(exit_button_, WM_SETFONT, reinterpret_cast<WPARAM>(font), TRUE);
  if (exit_font_) {
    DeleteObject(exit_font_);
  }
  exit_font_ = font;
  exit_font_dpi_ = dpi;
  return true;
}

void FlutterWindow::OnDestroy() {
  StopNumpad();
  ReleasePip();
  mode_ = WindowMode::kNormal;
  window_channel_ = nullptr;
  if (flutter_controller_) {
    flutter_controller_ = nullptr;
  }

  Win32Window::OnDestroy();
}

LRESULT
FlutterWindow::MessageHandler(HWND hwnd, UINT const message,
                              WPARAM const wparam,
                              LPARAM const lparam) noexcept {
  if (message == kNumpadMessage) {
    if (activation < 0 && !numpad.OwnsPress()) {
      StopNumpad();
    } else if (activation > 0 && lparam == activation && wparam >= 1 && wparam <= 6 &&
               window_channel_) {
      window_channel_->InvokeMethod("numpad", std::make_unique<flutter::EncodableValue>(
          flutter::EncodableList{flutter::EncodableValue(activation),
                                 flutter::EncodableValue(static_cast<int>(wparam))}));
    }
    return 0;
  }
  // Moving a window to a monitor with another scale makes Windows suggest a
  // new size. The place that is being restored is already the right one.
  if (changing_mode_ && message == WM_DPICHANGED) {
    return 0;
  }
  if (mode_ == WindowMode::kPip) {
    // While the window is being restored, and if that fails halfway, the title
    // bar can be back already. Then Windows handles the frame.
    const bool bare = (GetWindowLongPtr(hwnd, GWL_STYLE) & WS_CAPTION) != WS_CAPTION;
    switch (message) {
      case WM_NCCALCSIZE:
        if (bare) return 0;  // No frame: the picture fills the window.
        break;
      case WM_NCHITTEST:
        if (bare) return PipHitTest(hwnd, lparam);
        break;
      case WM_NCLBUTTONDBLCLK:
        return 0;  // Would maximize the window.
      case WM_GETMINMAXINFO: {
        auto* info = reinterpret_cast<MINMAXINFO*>(lparam);
        info->ptMinTrackSize = {Scaled(hwnd, kPipMinWidth), Scaled(hwnd, kPipMinHeight)};
        return 0;
      }
      case WM_ENTERSIZEMOVE:
        pip_moving_ = true;
        break;
      case WM_EXITSIZEMOVE:
        pip_moving_ = false;
        break;
      case WM_MOVE:
      case WM_SIZE:
        // If this fails, the button still works where it was.
        LayoutExitButton(hwnd);
        break;
      case WM_TIMER:
        if (wparam == kPipTimerId) {
          PollPipModifier(hwnd);
          return 0;
        }
        break;
      case WM_COMMAND:
        if (LOWORD(wparam) == kExitButtonId && HIWORD(wparam) == BN_CLICKED) {
          LeavePip("");
          // The click went to the button, so the app may come to the front.
          SetForegroundWindow(hwnd);
          return 0;
        }
        break;
    }
  }

  // Give Flutter, including plugins, an opportunity to handle window messages.
  if (flutter_controller_) {
    std::optional<LRESULT> result =
        flutter_controller_->HandleTopLevelWindowProc(hwnd, message, wparam,
                                                      lparam);
    if (result) {
      return *result;
    }
  }

  switch (message) {
    case WM_FONTCHANGE:
      flutter_controller_->engine()->ReloadSystemFonts();
      break;
  }

  return Win32Window::MessageHandler(hwnd, message, wparam, lparam);
}
