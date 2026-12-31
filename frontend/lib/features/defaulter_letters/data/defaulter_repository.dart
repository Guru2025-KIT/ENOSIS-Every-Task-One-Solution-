import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:http/http.dart' as http;
import 'package:universal_html/html.dart' as html;
import 'package:flutter/foundation.dart' show kIsWeb;

import '../../../core/network/api_client.dart';

/// A problem the server explained in plain words (shown to the faculty as it is).
class DefaulterApiException implements Exception {
  final String message;
  const DefaulterApiException(this.message);
  @override
  String toString() => message;
}

/// Calls of the Defaulter Letters module. Every method returns plain JSON maps / bytes;
/// the server does the Excel reading, the field mapping and the Word / PDF creation.
class DefaulterRepository {
  DefaulterRepository._();

  static const String _base = '/api/defaulter-letters';

  static String _detail(http.Response r) {
    try {
      final body = jsonDecode(utf8.decode(r.bodyBytes));
      final d = body is Map ? body['detail'] : null;
      if (d is String) return d;
      if (d is List && d.isNotEmpty) {
        final first = d.first;
        if (first is Map && first['msg'] != null) return first['msg'].toString();
      }
    } catch (_) {}
    return 'The server could not finish this (${r.statusCode}).';
  }

  static Map<String, dynamic> _map(http.Response r) {
    if (r.statusCode < 200 || r.statusCode >= 300) throw DefaulterApiException(_detail(r));
    final body = jsonDecode(utf8.decode(r.bodyBytes));
    return Map<String, dynamic>.from(body as Map);
  }

  static Future<T> _guard<T>(Future<T> Function() run) async {
    try {
      return await run();
    } on DefaulterApiException {
      rethrow;
    } on TimeoutException {
      throw const DefaulterApiException(
          'This is taking too long. Wait a moment and try again (large files need more time).');
    } on FormatException {
      throw const DefaulterApiException(
          'The server sent a reply the app could not read. Restart the backend and try again.');
    } on TypeError {
      throw const DefaulterApiException(
          'The server sent a reply the app could not read. Restart the backend and try again.');
    } catch (_) {
      // only a genuine network failure reaches here
      throw const DefaulterApiException(
          'The server could not be reached. Check that the backend is running and the connection is working.');
    }
  }

  // ─── template ────────────────────────────────────────────────────────────

  static Future<Map<String, dynamic>> getTemplate() =>
      _guard(() async => _map(await ApiClient.get('$_base/template')));

  static Future<Map<String, dynamic>> saveDesign(Map<String, dynamic> design) =>
      _guard(() async => _map(await ApiClient.putJson('$_base/template/design', design)));

  static Future<Map<String, dynamic>> uploadTemplate(List<int> bytes, String name) =>
      _guard(() async {
        final streamed = await ApiClient.uploadFile('$_base/template/upload',
            fileBytes: bytes, fileName: name, fieldName: 'file', timeoutSeconds: 90);
        return _map(await http.Response.fromStream(streamed));
      });

  static Future<Map<String, dynamic>> resetTemplate() =>
      _guard(() async => _map(await ApiClient.delete('$_base/template')));

  static Future<List<int>> downloadTemplate() => _guard(() async {
        final r = await ApiClient.get('$_base/template/download');
        if (r.statusCode != 200) throw DefaulterApiException(_detail(r));
        return r.bodyBytes.toList();
      });

  // ─── Excel ───────────────────────────────────────────────────────────────

  static Future<Map<String, dynamic>> parseSheet(
    List<int> bytes,
    String name, {
    Map<String, String?>? mapping,
    double minAttendance = 75,
    bool includeAll = false,
    bool tidyAddress = true,
  }) =>
      _guard(() async {
        final streamed = await ApiClient.uploadFile('$_base/parse',
            fileBytes: bytes,
            fileName: name,
            fieldName: 'file',
            timeoutSeconds: 40,
            fields: {
              if (mapping != null) 'mapping': jsonEncode(mapping),
              'min_attendance': minAttendance.toString(),
              'include_all': includeAll.toString(),
              'tidy_address': tidyAddress.toString(),
            });
        return _map(await http.Response.fromStream(streamed));
      });

  // ─── preview and export ──────────────────────────────────────────────────

  static Map<String, dynamic> _rowBody(Map<String, dynamic> r) => {
        'student_name': r['student_name'] ?? '',
        'parent_name': r['parent_name'] ?? '',
        'address': r['address'] ?? '',
        'mobile': r['mobile'] ?? '',
        'attendance': r['attendance'],
        'included': r['included'] == true,
      };

  static Future<Map<String, dynamic>> preview(Map<String, dynamic>? row,
          {Map<String, String> extras = const {}}) =>
      _guard(() async => _map(await ApiClient.postJson(
          '$_base/preview', {'row': row == null ? null : _rowBody(row), 'extras': extras},
          timeoutSeconds: 30)));

  /// One consolidated file: the blank template first, then every selected student's letter.
  static Future<List<int>> export(String format, List<Map<String, dynamic>> rows,
          {Map<String, String> extras = const {}}) =>
      _guard(() async {
        final r = await ApiClient.postJson(
            '$_base/export',
            {'format': format, 'rows': rows.map(_rowBody).toList(), 'extras': extras},
            timeoutSeconds: 180, retryOnTimeout: false);
        if (r.statusCode != 200) throw DefaulterApiException(_detail(r));
        return r.bodyBytes.toList();
      });

  /// Saves a file from the browser. Returns false where saving is not supported (mobile app).
  static bool saveFile(String filename, List<int> bytes, String mime) {
    if (!kIsWeb) return false;
    final blob = html.Blob([Uint8List.fromList(bytes)], mime);
    final url = html.Url.createObjectUrlFromBlob(blob);
    html.AnchorElement(href: url)
      ..setAttribute('download', filename)
      ..click();
    html.Url.revokeObjectUrl(url);
    return true;
  }
}
