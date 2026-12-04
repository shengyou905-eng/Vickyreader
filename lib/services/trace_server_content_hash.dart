import 'dart:convert';
import 'package:crypto/crypto.dart';

/// Wire protocol 1: mirrors traceConfirmation.contentHash, not local_hash.
/// Keep JS falsy defaults, UTF-16 key ordering and JSON number semantics.
class TraceServerContentHash {
  static const fields = [
    'source',
    'book_id',
    'book_title',
    'chapter_index',
    'chapter_title',
    'original_text',
    'user_input',
    'ai_explanation',
    'auto_summary',
  ];

  static bool _falsy(Object? v) =>
      v == null || v == false || v == '' || (v is num && v == 0);

  static String canonical(Map row) => _encode({
    for (final field in fields) field: _falsy(row[field]) ? '' : row[field],
    'auto_tags': _falsy(row['auto_tags']) ? [] : row['auto_tags'],
    'metadata_json': _falsy(row['metadata_json']) ? {} : row['metadata_json'],
    'is_important': row['is_important'] == true,
  });

  static String hash(Map row) =>
      sha256.convert(utf8.encode(canonical(row))).toString();

  static int? _arrayIndex(String s) {
    final n = int.tryParse(s);
    return n != null && n >= 0 && n < 4294967295 && '$n' == s ? n : null;
  }

  static String _encode(Object? v) {
    if (v == null) return 'null';
    if (v is bool) return v ? 'true' : 'false';
    if (v is String) return _string(v);
    if (v is num) return _number(v);
    if (v is List) return '[${v.map(_encode).join(',')}]';
    if (v is Map) {
      if (v.keys.any((k) => k is! String)) {
        throw const FormatException('Non-JSON key');
      }
      final keys = v.keys.cast<String>().toList()
        ..sort((a, b) {
          // JSON.stringify enumerates array-index keys first, even after sort().
          final ai = _arrayIndex(a), bi = _arrayIndex(b);
          if (ai != null && bi != null) return ai.compareTo(bi);
          if (ai != null) return -1;
          if (bi != null) return 1;
          return a.compareTo(b);
        });
      return '{${keys.map((k) => '${_string(k)}:${_encode(v[k])}').join(',')}}';
    }
    throw const FormatException('Non-JSON value');
  }

  static String _string(String value) {
    final out = StringBuffer('"');
    for (var i = 0; i < value.length; i++) {
      final c = value.codeUnitAt(i);
      switch (c) {
        case 34:
          out.write(r'\"');
        case 92:
          out.write(r'\\');
        case 8:
          out.write(r'\b');
        case 9:
          out.write(r'\t');
        case 10:
          out.write(r'\n');
        case 12:
          out.write(r'\f');
        case 13:
          out.write(r'\r');
        default:
          if (c >= 0xd800 &&
              c <= 0xdbff &&
              i + 1 < value.length &&
              value.codeUnitAt(i + 1) >= 0xdc00 &&
              value.codeUnitAt(i + 1) <= 0xdfff) {
            out.write(value.substring(i, i + 2));
            i++;
          } else if (c < 32 || (c >= 0xd800 && c <= 0xdfff)) {
            out.write('\\u${c.toRadixString(16).padLeft(4, '0')}');
          } else {
            out.writeCharCode(c);
          }
      }
    }
    return '${out.toString()}"';
  }

  static String _number(num value) {
    final n = value.toDouble(); // Node's JSON parser uses IEEE-754 numbers.
    if (!n.isFinite) throw const FormatException('Non-finite JSON number');
    if (n == 0) return '0';
    final negative = n < 0;
    final parts = n.abs().toString().toLowerCase().split('e');
    final mantissa = parts.first.split('.');
    var digits = mantissa.join();
    var point =
        mantissa.first.length + (parts.length == 2 ? int.parse(parts[1]) : 0);
    while (digits.startsWith('0')) {
      digits = digits.substring(1);
      point--;
    }
    while (digits.endsWith('0')) {
      digits = digits.substring(0, digits.length - 1);
    }
    String result;
    if (point > 0 && point <= 21) {
      result = point >= digits.length
          ? digits.padRight(point, '0')
          : '${digits.substring(0, point)}.${digits.substring(point)}';
    } else if (point <= 0 && point > -6) {
      result = '0.${''.padRight(-point, '0')}$digits';
    } else {
      final exp = point - 1;
      result =
          '${digits[0]}${digits.length > 1 ? '.${digits.substring(1)}' : ''}'
          'e${exp >= 0 ? '+' : ''}$exp';
    }
    return '${negative ? '-' : ''}$result';
  }
}
