#include "numpad.h"

// Compile-time tests run as part of every runner build, without a live hook.
static_assert(NumpadDigit(0x4f, false) == 1 && NumpadDigit(0x50, false) == 2 &&
              NumpadDigit(0x51, false) == 3 && NumpadDigit(0x4b, false) == 4 &&
              NumpadDigit(0x4c, false) == 5 && NumpadDigit(0x4d, false) == 6);
static_assert(!NumpadDigit(0x4b, true) && !NumpadDigit(0x02, false) &&
              !NumpadDigit(0x52, false) && !NumpadDigit(0x47, false));

constexpr bool CheckPress(int digit) {
  using D = KeyDecision;
  Numpad keys;
  const auto repeat = digit == 2 || digit == 5 ? D::consume : D::dispatch;
  return keys.Handle(digit, false, false, false, false, 1) == D::dispatch &&
         keys.Handle(digit, false, false, false, false, 1) == repeat &&
         keys.Handle(digit, false, false, false, false, 0) == D::consume &&
         keys.Handle(digit, false, false, false, false, 2) == D::consume &&
         keys.Handle(digit, true, false, true, false, 2) == D::consume &&
         keys.Handle(digit, false, false, true, false, 2) == D::pass &&
         keys.Handle(digit, false, false, false, false, 2) == D::pass &&
         keys.Handle(digit, true, false, false, false, 2) == D::pass &&
         keys.Handle(digit, false, true, true, false, 2) == D::dispatch &&
         keys.Handle(digit, true, true, false, false, 0) == D::consume &&
         keys.Handle(digit, false, false, false, false, 0) == D::pass &&
         keys.Handle(digit, true, false, false, false, 3) == D::pass &&
         keys.Handle(digit, false, false, false, true, 3) == D::pass;
}

static_assert(CheckPress(1) && CheckPress(2) && CheckPress(3) &&
              CheckPress(4) && CheckPress(5) && CheckPress(6));

constexpr bool CheckOverlap() {
  using D = KeyDecision;
  Numpad keys;
  return keys.Handle(3, false, false, false, false, 1) == D::dispatch &&
         keys.Handle(3, false, true, true, false, 1) == D::consume &&
         !keys.ResetIfDetached(0) &&
         keys.Handle(3, true, false, false, false, 0) == D::consume &&
         keys.Handle(3, true, true, false, false, 0) == D::consume;
}

static_assert(CheckOverlap());

constexpr bool CheckDetachWithoutRelease() {
  using D = KeyDecision;
  Numpad keys;
  return keys.Handle(2, false, false, false, false, 1) == D::dispatch &&
         keys.Handle(3, false, true, true, false, 1) == D::dispatch &&
         keys.PostFailed(3, true, true) == D::pass &&
         keys.Handle(3, false, true, true, false, 1) == D::pass &&
         keys.Handle(4, false, false, false, false, 1) == D::dispatch &&
         keys.Handle(4, false, false, false, false, 1) == D::dispatch &&
         keys.PostFailed(4, false, false) == D::consume &&
         keys.ResetIfDetached(-1) &&
         !keys.ResetIfDetached(2) &&
         keys.Handle(2, false, false, false, false, 2) == D::dispatch &&
         keys.Handle(3, false, true, true, false, 2) == D::dispatch &&
         keys.Handle(4, false, false, false, false, 2) == D::dispatch;
}

static_assert(CheckDetachWithoutRelease());
