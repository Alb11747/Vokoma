#ifndef RUNNER_NUMPAD_H_
#define RUNNER_NUMPAD_H_

// Set 1 scan codes. Dedicated navigation keys have the extended flag.
// NumLock changes the virtual key, so don't use it to identify a digit.
constexpr int NumpadDigit(unsigned long scan, bool extended) {
  if (extended) return 0;
  switch (scan) {
    case 0x4f: return 1;
    case 0x50: return 2;
    case 0x51: return 3;
    case 0x4b: return 4;
    case 0x4c: return 5;
    case 0x4d: return 6;
    default: return 0;
  }
}

enum class KeyDecision { pass, consume, dispatch };

// Only the six matching keys have state. A positive value owns the press
// for that activation, -1 passes it through until release, 0 is idle.
struct Numpad {
  // Hardware and remapped releases may arrive in either order. A second
  // source overlapping an owned press is swallowed without another action.
  static constexpr int kDuplicate = 0x7fffffff;
  int presses[2][6]{};

  // A suspended player keeps its pairs. A detached player must unhook
  // immediately, even if the keyboard disappeared before sending key-up.
  constexpr bool ResetIfDetached(int session) {
    if (session >= 0) return false;
    *this = {};
    return true;
  }

  constexpr KeyDecision PostFailed(int digit, bool injected, bool first) {
    // Preserve ownership of a repeat, but let a failed first press through.
    if (!first) return KeyDecision::consume;
    presses[injected][digit - 1] = -1;
    return KeyDecision::pass;
  }

  constexpr KeyDecision Handle(int digit, bool up, bool injected, bool alt,
                               bool other_modifier, int activation) {
    auto& press = presses[injected][digit - 1];
    const int previous = press;
    if (up) {
      press = 0;
      return previous > 0 ? KeyDecision::consume : KeyDecision::pass;
    }
    if (!previous) {
      // Bare hardware or an injected Alt remap. Leave physical Alt codes
      // alone. A remapper that hides the original Alt code is ambiguous.
      if (activation <= 0 || other_modifier || injected != alt) {
        press = -1;
      } else {
        press = presses[!injected][digit - 1] > 0 ? kDuplicate : activation;
      }
    }
    if (press < 0) return KeyDecision::pass;
    if (press != activation || (previous && (digit == 2 || digit == 5))) {
      return KeyDecision::consume;
    }
    return KeyDecision::dispatch;
  }
};

#endif  // RUNNER_NUMPAD_H_
