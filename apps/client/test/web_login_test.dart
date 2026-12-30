import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

void main() {
  final page = File('web/login.html').readAsStringSync();
  final script = File('web/login.js').readAsStringSync();

  test('sign-in and setup use only local passkey assets', () {
    expect(page, contains("default-src 'none'"));
    expect(page, contains("form-action 'none'"));
    expect(page, contains("script-src 'self'"));
    expect(page, isNot(matches(RegExp(r'<form|type="password"|\son\w+='))));
    expect(page, contains('autocomplete="one-time-code"'));
    expect(script, contains('X-Vokoma-Enrollment'));
    expect(script, contains('startRegistration'));
    expect(script, contains('startAuthentication'));
    expect(script, isNot(contains('/api/auth/login')));
    expect(script, isNot(matches(RegExp('setItem|sessionStorage|location.search|indexedDB'))));
    expect(script, contains('vokoma-history-'));
    expect(script, contains('reviewHistory("confirm")'));
    expect(script, contains('reviewHistory("signIn")'));
  });
}
