import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

/// The sign-in page is a contract with the server and with password managers.
/// `server/src/browser.ts` refuses a form with any other field.
void main() {
  final page = File('web/login.html').readAsStringSync().replaceAll(RegExp(r'<!--.*?-->', dotAll: true), '');

  test('the form posts exactly the user name and the password', () {
    final form = RegExp(r'<form[^>]*>').allMatches(page).single.group(0)!;
    expect(form, contains('method="post"'));
    expect(form, contains('action="/api/auth/login"'));
    expect(form, contains('enctype="application/x-www-form-urlencoded"'));
    expect([for (final m in RegExp(r'\sname="(\w+)"\s+type=').allMatches(page)) m[1]], ['username', 'password']);
    expect(RegExp('<(input|button|select|textarea)').allMatches(page), hasLength(3));
    expect(page, contains('type="password" autocomplete="current-password"'));
    expect(page, contains('type="text" autocomplete="username"'));
  });

  test('the server can show a fixed message through the fragment', () {
    for (final id in ['invalid', 'limited']) {
      expect(RegExp('<p class="message" id="$id" role="alert">[^<]+</p>').allMatches(page), hasLength(1));
    }
    expect(page, contains('.message { display: none;'));
    expect(page, contains('.message:target { display: block; }'));
  });

  test('no script can read the password, and the Origin header is sent', () {
    expect(page, contains("default-src 'none'"));
    expect(page, isNot(contains('<script')));
    expect(page, isNot(matches(RegExp(r'\son\w+='))));
    expect(page, isNot(contains('no-referrer')));
  });
}
