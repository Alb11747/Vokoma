import 'dart:convert';

import 'package:http/http.dart' as http;

/// The JSON object in an answer of the server, or an [ApiException].
Map<String, dynamic> decodeResponse(http.Response response) {
  final status = response.statusCode;
  Object? body;
  try {
    body = response.body.isEmpty ? null : jsonDecode(response.body);
  } on FormatException {
    body = null;
  }
  if (status >= 200 && status < 300 && body is Map<String, dynamic>) return body;
  if (body is Map<String, dynamic> && body['error'] is Map<String, dynamic>) {
    final error = body['error'] as Map<String, dynamic>;
    throw ApiException(status, error['code'] as String? ?? 'unknown', error['message'] as String? ?? '');
  }
  throw ApiException(status, 'bad_response', 'Unexpected response from the server (HTTP $status).');
}

class ApiException implements Exception {
  const ApiException(this.statusCode, this.code, this.message);

  final int statusCode;
  final String code;
  final String message;

  @override
  String toString() => message.isEmpty ? 'Server error $code (HTTP $statusCode)' : message;
}

/// The server no longer accepts this device's session.
class SessionExpiredException implements Exception {
  const SessionExpiredException();

  @override
  String toString() => 'Signed out: log in again.';
}
