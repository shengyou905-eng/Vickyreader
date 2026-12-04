import 'dart:convert';
import 'dart:async';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
import 'package:path/path.dart' as p;
import 'package:shared_preferences/shared_preferences.dart';
import '../config/constants.dart';
import 'app_http_client.dart';
import 'api_request_exception.dart';
import 'auth_session_scope.dart';
import 'trace_sync_conflict.dart';

class BmobApi {
  static const _tokenKey = 'auth_token';
  static const _userIdKey = 'auth_user_id';
  static const _emailKey = 'auth_email';
  static const _hasPasswordKey = 'auth_has_password';
  static const _appleLinkedKey = 'auth_apple_linked';
  static const _sessionKey = 'auth_session_v2';
  static const _authTimeout = Duration(seconds: 20);
  static const _mingtaiTimeout = Duration(seconds: 20);
  static const _mingtaiUploadTimeout = Duration(seconds: 75);

  String? _token;
  String? _userId;
  String? _email;
  bool _hasPassword = true;
  bool _appleLinked = false;
  int _authOperation = 0;
  bool _authChanging = false;
  Future<void> _sessionWrites = Future<void>.value();

  BmobApi._();

  static final BmobApi instance = BmobApi._();

  Future<void> init() async {
    if (_authChanging) return;
    final operation = _authOperation;
    final prefs = await SharedPreferences.getInstance();
    if (_authChanging || operation != _authOperation) return;
    final envelope = prefs.getString(_sessionKey);
    if (envelope == null) {
      _token = prefs.getString(_tokenKey);
      _userId = prefs.getString(_userIdKey);
      _email = prefs.getString(_emailKey);
      _hasPassword = prefs.getBool(_hasPasswordKey) ?? true;
      _appleLinked = prefs.getBool(_appleLinkedKey) ?? false;
    } else {
      try {
        final data = jsonDecode(envelope) as Map<String, dynamic>;
        if (data['version'] != 2) throw const FormatException();
        _token = data['token'] as String?;
        _userId = data['user_id'] as String?;
        if (_token?.isNotEmpty == true && (_userId?.isEmpty ?? true)) {
          throw const FormatException();
        }
        _email = data['email'] as String?;
        _hasPassword = data['has_password'] as bool? ?? true;
        _appleLinked = data['apple_linked'] as bool? ?? false;
      } catch (_) {
        _token = null;
        _userId = null;
        _email = null;
        _hasPassword = true;
        _appleLinked = false;
      }
    }
    AuthSessionScope.publish(_userId, _token);
  }

  int _beginAuth() {
    _authChanging = true;
    _authOperation++;
    AuthSessionScope.beginTransition();
    return _authOperation;
  }

  void _checkAuth(int operation) {
    if (operation != _authOperation) throw const StaleAuthSession();
  }

  Future<void> _finishAuth(int operation) async {
    if (operation != _authOperation) return;
    // A superseded write may already have reached preferences. Reconcile to
    // the committed identity before allowing readers to initialize again.
    await _writeSession(() async {
      if (operation != _authOperation) return;
      final prefs = await SharedPreferences.getInstance();
      await _persistEnvelope(prefs, _sessionEnvelope());
      final values = <String, Object?>{
        _tokenKey: _token,
        _userIdKey: _userId,
        _emailKey: _email,
        _hasPasswordKey: _userId == null ? null : _hasPassword,
        _appleLinkedKey: _userId == null ? null : _appleLinked,
      };
      for (final item in values.entries) {
        if (item.value == null) {
          await prefs.remove(item.key);
        } else if (item.value is bool) {
          await prefs.setBool(item.key, item.value as bool);
        } else {
          await prefs.setString(item.key, item.value as String);
        }
      }
      if (operation != _authOperation) return;
      _authChanging = false;
      AuthSessionScope.publish(_userId, _token);
    });
  }

  Future<void> _writeSession(Future<void> Function() write) {
    final result = _sessionWrites.then((_) => write());
    _sessionWrites = result.catchError((Object _) {});
    return result;
  }

  String _sessionEnvelope() => jsonEncode({
    'version': 2,
    'token': _token,
    'user_id': _userId,
    'email': _email,
    'has_password': _hasPassword,
    'apple_linked': _appleLinked,
  });

  Future<void> _persistEnvelope(SharedPreferences prefs, String value) async {
    if (!await prefs.setString(_sessionKey, value)) {
      throw StateError('Unable to save account session');
    }
  }

  bool get isLoggedIn => _token?.trim().isNotEmpty ?? false;
  String? get userId => _userId;
  String? get email => _email;
  String? get token => _token;
  bool get hasPassword => _hasPassword;
  bool get appleLinked => _appleLinked;

  // ---- Auth ----

  Future<Map<String, dynamic>?> signUp(String email, String password) async {
    final operation = _beginAuth();
    try {
      final res = await _postJsonWithRetry(
        Uri.parse('${AppConstants.apiBaseUrl}/api/auth/register'),
        {'email': email, 'password': password},
      );

      if (res.statusCode == 201) {
        final data = jsonDecode(res.body) as Map<String, dynamic>;
        final user = data['user'] as Map<String, dynamic>;
        await _saveSession(
          operation: operation,
          token: data['token'] as String,
          userId: user['id'] as String,
          email: user['email'] as String? ?? email,
          hasPassword: user['has_password'] != false,
          appleLinked: user['apple_linked'] == true,
        );
        return data;
      }
      final err = _tryDecodeError(res.body, res.statusCode);
      return {'error': err};
    } catch (e) {
      return {'error': _friendlyError(e)};
    } finally {
      await _finishAuth(operation);
    }
  }

  Future<Map<String, dynamic>?> signIn(String email, String password) async {
    final operation = _beginAuth();
    try {
      final res = await _postJsonWithRetry(
        Uri.parse('${AppConstants.apiBaseUrl}/api/auth/login'),
        {'email': email, 'password': password},
      );

      if (res.statusCode == 200) {
        final data = jsonDecode(res.body) as Map<String, dynamic>;
        final user = data['user'] as Map<String, dynamic>;
        await _saveSession(
          operation: operation,
          token: data['token'] as String,
          userId: user['id'] as String,
          email: user['email'] as String? ?? email,
          hasPassword: user['has_password'] != false,
          appleLinked: user['apple_linked'] == true,
        );
        return data;
      }
      final err = _tryDecodeError(res.body, res.statusCode);
      return {'error': err};
    } catch (e) {
      return {'error': _friendlyError(e)};
    } finally {
      await _finishAuth(operation);
    }
  }

  Future<Map<String, dynamic>> prepareAppleAuth() async {
    final res = await _postJsonOnce(
      Uri.parse('${AppConstants.apiBaseUrl}/api/auth/apple/prepare'),
      const {},
    );
    if (res.statusCode == 200) {
      return jsonDecode(res.body) as Map<String, dynamic>;
    }
    throw Exception(_tryDecodeError(res.body, res.statusCode));
  }

  Future<Map<String, dynamic>> completeAppleAuth({
    required Map<String, dynamic> credential,
    required bool bind,
  }) async {
    final operation = bind ? _authOperation : _beginAuth();
    try {
      final endpoint = bind ? 'bind' : 'login';
      final res = await _postJsonOnce(
        Uri.parse('${AppConstants.apiBaseUrl}/api/auth/apple/$endpoint'),
        credential,
        headers: bind ? _authHeaders(contentType: '') : null,
      );
      final data = jsonDecode(res.body) as Map<String, dynamic>;
      if (res.statusCode != 200 && res.statusCode != 201) {
        throw Exception(_tryDecodeError(res.body, res.statusCode));
      }
      if (bind) {
        await _writeSession(() async {
          _checkAuth(operation);
          final prefs = await SharedPreferences.getInstance();
          await prefs.setBool(_appleLinkedKey, true);
          _checkAuth(operation);
          _appleLinked = true;
          await _persistEnvelope(prefs, _sessionEnvelope());
        });
        return data;
      }

      final user = data['user'] as Map<String, dynamic>;
      await _saveSession(
        operation: operation,
        token: data['token'] as String,
        userId: user['id'] as String,
        email: user['email'] as String? ?? '',
        hasPassword: user['has_password'] == true,
        appleLinked: true,
      );
      return data;
    } finally {
      if (!bind) await _finishAuth(operation);
    }
  }

  Future<void> signOut() async {
    final token = _token?.trim() ?? '';
    final operation = _beginAuth();
    _token = null;
    _userId = null;
    _email = null;
    _hasPassword = true;
    _appleLinked = false;
    final signedOutEnvelope = _sessionEnvelope();
    try {
      await _writeSession(() async {
        final prefs = await SharedPreferences.getInstance();
        await _persistEnvelope(prefs, signedOutEnvelope);
        for (final key in [
          _tokenKey,
          _userIdKey,
          _emailKey,
          _hasPasswordKey,
          _appleLinkedKey,
        ]) {
          await prefs.remove(key);
        }
      });
    } finally {
      await _finishAuth(operation);
    }
    if (token.isNotEmpty) {
      try {
        await AppHttp.client
            .post(
              Uri.parse('${AppConstants.apiBaseUrl}/api/auth/logout'),
              headers: {
                'Accept': 'application/json',
                'Authorization': 'Bearer $token',
              },
            )
            .timeout(_authTimeout);
      } catch (_) {
        // 本地退出不能被网络状态阻塞；服务端 JWT 仍会按过期时间失效。
      }
    }
  }

  // ---- Data CRUD ----

  Future<List<Map<String, dynamic>>> select(
    String table, {
    String? whereJson,
    String? order,
    int? limit,
  }) async {
    final queryParams = <String, String>{};
    if (whereJson != null) queryParams['where'] = whereJson;
    if (order != null) queryParams['order'] = order;
    if (limit != null) queryParams['limit'] = limit.toString();

    final uri = Uri.parse(
      '${AppConstants.apiBaseUrl}/api/classes/$table',
    ).replace(queryParameters: queryParams.isNotEmpty ? queryParams : null);

    final res = await AppHttp.client
        .get(uri, headers: _authHeaders())
        .timeout(const Duration(seconds: 10));
    if (res.statusCode == 200) {
      final data = jsonDecode(res.body) as Map<String, dynamic>;
      return List<Map<String, dynamic>>.from(data['results'] ?? []);
    }
    throw Exception('查询失败 (HTTP ${res.statusCode}): ${res.body}');
  }

  Future<Map<String, dynamic>?> create(
    String table,
    Map<String, dynamic> body,
  ) async {
    final res = await AppHttp.client
        .post(
          Uri.parse('${AppConstants.apiBaseUrl}/api/classes/$table'),
          headers: _authHeaders(),
          body: jsonEncode(body),
        )
        .timeout(const Duration(seconds: 10));
    if (res.statusCode == 201) {
      return jsonDecode(res.body) as Map<String, dynamic>;
    }
    throw Exception('创建失败 (HTTP ${res.statusCode}): ${res.body}');
  }

  Future<bool> update(
    String table,
    String objectId,
    Map<String, dynamic> body,
  ) async {
    final res = await AppHttp.client
        .put(
          Uri.parse('${AppConstants.apiBaseUrl}/api/classes/$table/$objectId'),
          headers: _authHeaders(),
          body: jsonEncode(body),
        )
        .timeout(const Duration(seconds: 10));
    if (res.statusCode == 200) return true;
    throw Exception('更新失败 (HTTP ${res.statusCode}): ${res.body}');
  }

  Future<bool> delete(String table, String objectId) async {
    final res = await AppHttp.client
        .delete(
          Uri.parse('${AppConstants.apiBaseUrl}/api/classes/$table/$objectId'),
          headers: _authHeaders(),
        )
        .timeout(const Duration(seconds: 10));
    if (res.statusCode == 200) return true;
    throw Exception('删除失败 (HTTP ${res.statusCode}): ${res.body}');
  }

  Future<Map<String, dynamic>?> createUserEntry(
    Map<String, dynamic> body,
  ) async {
    final res = await AppHttp.client
        .post(
          Uri.parse('${AppConstants.apiBaseUrl}/api/entries'),
          headers: _authHeaders(),
          body: jsonEncode(body),
        )
        .timeout(const Duration(seconds: 10));
    if (res.statusCode == 201) {
      final data = jsonDecode(res.body) as Map<String, dynamic>;
      return data['entry'] as Map<String, dynamic>?;
    }
    throw Exception('创建 user_entry 失败 (HTTP ${res.statusCode}): ${res.body}');
  }

  Future<Map<String, dynamic>?> upsertUserEntryByClientId(
    String clientEntryId,
    Map<String, dynamic> body,
  ) async {
    final scope = AuthSessionScope.capture();
    await _requireConditionalTraceSync();
    scope.check();
    final safeId = Uri.encodeComponent(clientEntryId);
    final res = await AppHttp.client
        .put(
          Uri.parse('${AppConstants.apiBaseUrl}/api/entries/client/$safeId'),
          headers: _authHeaders(),
          body: jsonEncode(body),
        )
        .timeout(const Duration(seconds: 10));
    if (res.statusCode == 200 || res.statusCode == 201) {
      final data = jsonDecode(res.body) as Map<String, dynamic>;
      return data['entry'] as Map<String, dynamic>?;
    }
    _throwTraceConflict(res, clientEntryId);
    throw Exception('同步 user_entry 失败 (HTTP ${res.statusCode})');
  }

  Future<void> deleteUserEntryByClientId(
    String clientEntryId,
    Map<String, dynamic> version,
  ) async {
    final scope = AuthSessionScope.capture();
    await _requireConditionalTraceSync();
    scope.check();
    final safeId = Uri.encodeComponent(clientEntryId);
    final res = await AppHttp.client
        .delete(
          Uri.parse('${AppConstants.apiBaseUrl}/api/entries/client/$safeId'),
          headers: _authHeaders(),
          body: jsonEncode(version),
        )
        .timeout(const Duration(seconds: 10));
    if (res.statusCode != 204) {
      _throwTraceConflict(res, clientEntryId);
      throw Exception('删除 user_entry 失败 (HTTP ${res.statusCode})');
    }
  }

  Future<void> permanentlyDeleteBookData(String bookId) async {
    final res = await AppHttp.client
        .delete(
          Uri.parse(
            '${AppConstants.apiBaseUrl}/api/library/books/${Uri.encodeComponent(bookId)}/data',
          ),
          headers: _authHeaders(),
        )
        .timeout(const Duration(seconds: 15));
    if (res.statusCode != 204) {
      throw Exception(
        'Permanent book deletion failed (HTTP ${res.statusCode})',
      );
    }
  }

  Future<void> _requireConditionalTraceSync() async {
    final scope = AuthSessionScope.capture();
    scope.check();
    final res = await AppHttp.client
        .get(
          Uri.parse(
            '${AppConstants.apiBaseUrl}/api/entries?sync_capabilities=1',
          ),
          headers: _authHeaders(),
        )
        .timeout(const Duration(seconds: 10));
    scope.check();
    final data = res.statusCode == 200 ? jsonDecode(res.body) : null;
    final c = data is Map ? data['sync_capabilities'] : null;
    if (c is! Map || c['protocol'] != 1 || c['conditional_writes'] != true) {
      throw StateError('Server does not support safe trace synchronization');
    }
  }

  void _throwTraceConflict(http.Response response, String clientEntryId) {
    if (response.statusCode != 409) return;
    final data = jsonDecode(response.body);
    if (data is Map && data['error_code'] == 'TRACE_SYNC_CONFLICT') {
      final row = data['current_entry'];
      final state = data['remote_state'];
      // An older server's null could mean ambiguous identity. Only an
      // explicit, verified absence may enter the server_missing path.
      final present = row is Map &&
          (row['client_entry_id'] == clientEntryId ||
              (row.containsKey('client_entry_id') &&
                  row['client_entry_id'] == null && row['id'] == clientEntryId)) &&
          (state == 'present' || !data.containsKey('remote_state'));
      final missing = data.containsKey('current_entry') && row == null && state == 'missing';
      if (!present && !missing) {
        throw StateError('Invalid conflict response');
      }
      throw TraceSyncConflict(
        row == null ? null : Map<String, dynamic>.from(row),
      );
    }
  }

  Future<List<Map<String, dynamic>>> listUserEntries({
    String? bookId,
    String? source,
    String? tag,
    String? createdAt,
    String? createdAtFrom,
    String? createdAtTo,
    int? limit,
  }) async {
    final queryParams = <String, String>{};
    if (bookId != null && bookId.isNotEmpty) queryParams['book_id'] = bookId;
    if (source != null && source.isNotEmpty) queryParams['source'] = source;
    if (tag != null && tag.isNotEmpty) queryParams['tag'] = tag;
    if (createdAt != null && createdAt.isNotEmpty) {
      queryParams['created_at'] = createdAt;
    }
    if (createdAtFrom != null && createdAtFrom.isNotEmpty) {
      queryParams['created_at_from'] = createdAtFrom;
    }
    if (createdAtTo != null && createdAtTo.isNotEmpty) {
      queryParams['created_at_to'] = createdAtTo;
    }
    if (limit != null) queryParams['limit'] = limit.toString();

    final uri = Uri.parse(
      '${AppConstants.apiBaseUrl}/api/entries',
    ).replace(queryParameters: queryParams.isNotEmpty ? queryParams : null);

    final res = await AppHttp.client
        .get(uri, headers: _authHeaders())
        .timeout(const Duration(seconds: 10));
    if (res.statusCode == 200) {
      final data = jsonDecode(res.body) as Map<String, dynamic>;
      return List<Map<String, dynamic>>.from(data['entries'] ?? []);
    }
    throw ApiRequestException(res.statusCode);
  }

  Future<bool> deleteUserEntry(String id) async {
    try {
      final res = await AppHttp.client
          .delete(
            Uri.parse('${AppConstants.apiBaseUrl}/api/entries/$id'),
            headers: _authHeaders(),
          )
          .timeout(const Duration(seconds: 6));

      if (res.statusCode == 204) return true;
      if (res.statusCode == 404) return false;
      throw Exception('删除 user_entry 失败 (HTTP ${res.statusCode}): ${res.body}');
    } on TimeoutException {
      throw Exception('删除接口超时：请确认线上后端已部署 DELETE /api/entries/:id');
    }
  }

  Future<Map<String, dynamic>> updateUserEntryImportance(
    String id, {
    required bool isImportant,
  }) async {
    final safeId = Uri.encodeComponent(id);
    final res = await AppHttp.client
        .patch(
          Uri.parse(
            '${AppConstants.apiBaseUrl}/api/entries/$safeId/importance',
          ),
          headers: _authHeaders(),
          body: jsonEncode({'is_important': isImportant}),
        )
        .timeout(const Duration(seconds: 10));
    if (res.statusCode == 200) {
      final data = jsonDecode(res.body) as Map<String, dynamic>;
      return Map<String, dynamic>.from(data['entry'] as Map? ?? const {});
    }
    throw Exception('更新重要标记失败 (HTTP ${res.statusCode}): ${res.body}');
  }

  Future<List<Map<String, dynamic>>> listUserEntryFollowUps(
    String entryId,
  ) async {
    final safeId = Uri.encodeComponent(entryId);
    final res = await AppHttp.client
        .get(
          Uri.parse(
            '${AppConstants.apiBaseUrl}/api/entries/$safeId/follow-ups',
          ),
          headers: _authHeaders(),
        )
        .timeout(const Duration(seconds: 15));
    if (res.statusCode == 200) {
      final data = jsonDecode(res.body) as Map<String, dynamic>;
      return List<Map<String, dynamic>>.from(data['follow_ups'] ?? const []);
    }
    throw Exception('读取追问记录失败 (HTTP ${res.statusCode}): ${res.body}');
  }

  Future<Map<String, dynamic>> createUserEntryFollowUp({
    required String entryId,
    required String question,
    required String answer,
  }) async {
    final safeId = Uri.encodeComponent(entryId);
    final res = await AppHttp.client
        .post(
          Uri.parse(
            '${AppConstants.apiBaseUrl}/api/entries/$safeId/follow-ups',
          ),
          headers: _authHeaders(),
          body: jsonEncode({'question': question, 'answer': answer}),
        )
        .timeout(const Duration(seconds: 15));
    if (res.statusCode == 201) {
      final data = jsonDecode(res.body) as Map<String, dynamic>;
      return Map<String, dynamic>.from(data['follow_up'] as Map? ?? const {});
    }
    throw Exception('保存追问记录失败 (HTTP ${res.statusCode}): ${res.body}');
  }

  Future<List<Map<String, dynamic>>> listFreeNotes({
    String? query,
    int limit = 500,
  }) async {
    final queryParams = <String, String>{'limit': limit.toString()};
    final q = query?.trim() ?? '';
    if (q.isNotEmpty) queryParams['query'] = q;

    final uri = Uri.parse(
      '${AppConstants.apiBaseUrl}/api/free-notes',
    ).replace(queryParameters: queryParams);
    final res = await AppHttp.client
        .get(uri, headers: _authHeaders())
        .timeout(const Duration(seconds: 15));
    if (res.statusCode == 200) {
      final data = jsonDecode(res.body) as Map<String, dynamic>;
      return List<Map<String, dynamic>>.from(data['notes'] ?? []);
    }
    throw Exception('查询随心记失败 (HTTP ${res.statusCode}): ${res.body}');
  }

  Future<Map<String, dynamic>?> upsertFreeNote({
    required String id,
    required String title,
    required String content,
    required String createdAt,
    required String updatedAt,
  }) async {
    final res = await AppHttp.client
        .post(
          Uri.parse('${AppConstants.apiBaseUrl}/api/free-notes'),
          headers: _authHeaders(),
          body: jsonEncode({
            'id': id,
            'title': title,
            'content': content,
            'created_at': createdAt,
            'updated_at': updatedAt,
          }),
        )
        .timeout(const Duration(seconds: 15));
    if (res.statusCode == 200) {
      final data = jsonDecode(res.body) as Map<String, dynamic>;
      return data['note'] as Map<String, dynamic>?;
    }
    throw Exception('保存随心记失败 (HTTP ${res.statusCode}): ${res.body}');
  }

  Future<bool> deleteFreeNote(String id) async {
    final safeId = Uri.encodeComponent(id);
    final res = await AppHttp.client
        .delete(
          Uri.parse('${AppConstants.apiBaseUrl}/api/free-notes/$safeId'),
          headers: _authHeaders(),
        )
        .timeout(const Duration(seconds: 15));
    if (res.statusCode == 204) return true;
    if (res.statusCode == 404) return false;
    throw Exception('删除随心记失败 (HTTP ${res.statusCode}): ${res.body}');
  }

  Future<void> setFreeNoteXiaouAuthorization(
    String id, {
    required bool authorized,
  }) async {
    final safeId = Uri.encodeComponent(id);
    final uri = Uri.parse(
      '${AppConstants.apiBaseUrl}/api/free-notes/$safeId/xiaou-authorization',
    );
    final res = authorized
        ? await AppHttp.client
              .post(uri, headers: _authHeaders())
              .timeout(const Duration(seconds: 15))
        : await AppHttp.client
              .delete(uri, headers: _authHeaders())
              .timeout(const Duration(seconds: 15));
    if (authorized && res.statusCode == 200) return;
    if (!authorized && res.statusCode == 204) return;
    throw Exception(
      '${authorized ? '授权' : '撤回授权'}失败 '
      '(HTTP ${res.statusCode}): ${res.body}',
    );
  }

  Future<Map<String, dynamic>> getXiaouHomeInsight() async {
    final res = await AppHttp.client
        .get(
          Uri.parse('${AppConstants.apiBaseUrl}/api/insights/home'),
          headers: _authHeaders(),
        )
        .timeout(const Duration(seconds: 5));
    if (res.statusCode == 200) {
      final data = jsonDecode(res.body) as Map<String, dynamic>;
      return Map<String, dynamic>.from(data['insight'] ?? {});
    }
    throw ApiRequestException(res.statusCode);
  }

  Future<Map<String, dynamic>> publishMingtaiBook({
    required String sourceBookId,
    required String title,
    required String copyrightStatus,
    required String filePath,
    required String fileType,
    String? author,
    String? coverPath,
    String? description,
    List<String> entryIds = const [],
  }) async {
    await init();
    final token = _token?.trim() ?? '';
    debugPrint('[MingtaiPublishBook] hasToken=${token.isNotEmpty}');
    if (token.isEmpty) {
      throw Exception('请先登录后再发布到明台');
    }
    _token = token;

    final file = File(filePath);
    debugPrint('[MingtaiPublishBook] file.path=${file.path}');
    debugPrint('[MingtaiPublishBook] file.existsSync=${file.existsSync()}');
    if (!await file.exists()) {
      throw Exception('发布失败：找不到本地书籍文件');
    }
    final fileLen = await file.length();
    final ext = p.extension(filePath).toLowerCase();
    // Check file header (EPUB is ZIP, should start with PK)
    final header = await file
        .openRead(0, 2)
        .toList()
        .then((l) => l.isNotEmpty ? String.fromCharCodes(l[0]) : '');
    final isZip = header.startsWith('PK');
    debugPrint(
      '[MingtaiPublishBook] file.length=$fileLen extension=$ext isZip=$isZip',
    );

    final resolvedSourceBookId = sourceBookId.trim().isNotEmpty
        ? sourceBookId.trim()
        : _fallbackSourceBookId(filePath: filePath, title: title);
    final localCoverPath = coverPath?.trim() ?? '';
    final localCover = localCoverPath.isNotEmpty ? File(localCoverPath) : null;
    final hasLocalCover = localCover != null && await localCover.exists();
    final fields = <String, String>{
      'source_book_id': resolvedSourceBookId,
      'title': title,
      'author': author ?? '',
      'cover_url': _publicUrlOrEmpty(coverPath),
      'description': description ?? '',
      'copyright_status': copyrightStatus,
      'file_type': fileType,
      'file_name': p.basename(filePath),
      'file_size': (await file.length()).toString(),
      if (entryIds.isNotEmpty) 'entry_ids': entryIds.join(','),
    };
    final uri = Uri.parse('${AppConstants.apiBaseUrl}/api/mingtai/books');

    debugPrint('[MingtaiPublishBook] POST $uri');
    debugPrint(
      '[MingtaiPublishBook] request.body=${jsonEncode({...fields, 'cover_file': hasLocalCover ? p.basename(localCoverPath) : ''})}',
    );
    debugPrint('[MingtaiPublishBook] source_book_id=$resolvedSourceBookId');

    final request = http.MultipartRequest('POST', uri)
      ..headers.addAll(_authHeaders(contentType: ''))
      ..headers.addAll({
        'x-source-book-id': resolvedSourceBookId,
        'x-file-type': fileType,
        'x-copyright-status': copyrightStatus,
      })
      ..fields.addAll(fields)
      ..files.add(
        await http.MultipartFile.fromPath(
          'file',
          filePath,
          filename: p.basename(filePath),
        ),
      );
    debugPrint(
      '[MingtaiPublishBook] multipart file field=file filename=${p.basename(filePath)} path=$filePath size=$fileLen extension=$ext',
    );
    if (hasLocalCover) {
      request.files.add(
        await http.MultipartFile.fromPath(
          'cover',
          localCoverPath,
          filename: p.basename(localCoverPath),
        ),
      );
    }
    final streamed = await AppHttp.client
        .send(request)
        .timeout(const Duration(minutes: 3));
    final res = await http.Response.fromStream(
      streamed,
    ).timeout(const Duration(minutes: 3));

    debugPrint('[MingtaiPublishBook] statusCode=${res.statusCode}');
    debugPrint('[MingtaiPublishBook] response.body=${res.body}');

    if (res.statusCode == 201) {
      final data = jsonDecode(res.body) as Map<String, dynamic>;
      _assertPublishedBookReadable(data);
      return data;
    }
    if (res.statusCode == 401) {
      await signOut();
      throw Exception('登录已过期，请重新登录后再发布到明台');
    }
    throw Exception('发布书籍到明台失败 (HTTP ${res.statusCode}): ${res.body}');
  }

  Future<Map<String, dynamic>> deleteMyMingtaiBooks() async {
    await init();
    final res = await AppHttp.client
        .delete(
          Uri.parse('${AppConstants.apiBaseUrl}/api/mingtai/books'),
          headers: _authHeaders(),
        )
        .timeout(_mingtaiTimeout);

    if (res.statusCode == 200) {
      return jsonDecode(res.body) as Map<String, dynamic>;
    }
    throw Exception('清理明台书籍失败 (HTTP ${res.statusCode}): ${res.body}');
  }

  Future<void> deleteMyMingtaiBook(String bookId) async {
    await init();
    final res = await AppHttp.client
        .delete(
          Uri.parse('${AppConstants.apiBaseUrl}/api/mingtai/books/$bookId'),
          headers: _authHeaders(),
        )
        .timeout(_mingtaiTimeout);

    if (res.statusCode == 200) return;
    if (res.statusCode == 401) {
      throw Exception('登录已过期，请重新登录');
    }
    if (res.statusCode == 404) {
      throw Exception('没有找到这本书，或你不是这本书的上传者');
    }
    throw Exception('删除明台书籍失败 (HTTP ${res.statusCode}): ${res.body}');
  }

  void _assertPublishedBookReadable(Map<String, dynamic> data) {
    final rawBook = data['book'];
    final book = rawBook is Map ? Map<String, dynamic>.from(rawBook) : data;
    final fileUrl = book['file_url']?.toString().trim() ?? '';
    if (fileUrl.isEmpty) {
      throw Exception('服务器没有保存书籍文件：public_books.file_url 为空。请先部署最新后端后重新发布。');
    }
    final fileType = book['file_type']?.toString().trim().toLowerCase() ?? '';
    final chapterCount =
        int.tryParse(book['chapter_count']?.toString() ?? '') ?? 0;
    if ((fileType == 'epub' || fileType == 'txt') && chapterCount <= 0) {
      throw Exception('服务器没有生成章节缓存，请先部署最新后端后重新发布。');
    }
  }

  Future<List<Map<String, dynamic>>> listMingtaiBooks({
    int limit = 50,
    String search = '',
  }) async {
    final queryParameters = <String, String>{'limit': limit.toString()};
    final q = search.trim();
    if (q.isNotEmpty) queryParameters['q'] = q;
    final uri = Uri.parse(
      '${AppConstants.apiBaseUrl}/api/mingtai/books',
    ).replace(queryParameters: queryParameters);

    debugPrint('[MingtaiBooks] GET $uri');
    try {
      final res = await AppHttp.client
          .get(uri, headers: _authHeaders())
          .timeout(_mingtaiTimeout);

      debugPrint('[MingtaiBooks] statusCode=${res.statusCode}');

      Map<String, dynamic> data;
      try {
        data = jsonDecode(res.body) as Map<String, dynamic>;
      } catch (e) {
        debugPrint('[MingtaiBooks] parsed json error=$e');
        throw Exception('明台书库返回不是 JSON (HTTP ${res.statusCode})');
      }

      if (res.statusCode == 200) {
        final books = data['books'];
        if (books is List) {
          debugPrint('[MingtaiBooks] books.length=${books.length}');
          return List<Map<String, dynamic>>.from(books);
        }
        debugPrint('[MingtaiBooks] books missing or not list, fallback=[]');
        return [];
      }

      throw Exception(
        data['error']?.toString() ??
            '读取明台书库失败 (HTTP ${res.statusCode}): ${res.body}',
      );
    } on TimeoutException catch (e) {
      debugPrint('[MingtaiBooks] timeout=$e');
      throw Exception('明台连接有点慢，请稍后重试');
    }
  }

  Future<Map<String, dynamic>> getMingtaiHome() async {
    Object? homeError;
    try {
      final res = await AppHttp.client
          .get(
            Uri.parse('${AppConstants.apiBaseUrl}/api/mingtai/home'),
            headers: _authHeaders(),
          )
          .timeout(_mingtaiTimeout);
      if (res.statusCode == 200) {
        return jsonDecode(res.body) as Map<String, dynamic>;
      }
      homeError = Exception('读取明台首页失败 (HTTP ${res.statusCode}): ${res.body}');
    } catch (error) {
      homeError = error;
    }

    // The home endpoint is an aggregate view. If one optional aggregate is
    // temporarily slow, keep the public shelf usable through the books API.
    try {
      final books = await listMingtaiBooks(limit: 50);
      return {
        'today_page': null,
        'encounter_pool': const <Map<String, dynamic>>[],
        'recent_thoughts': const <Map<String, dynamic>>[],
        'recent_discussions': const <Map<String, dynamic>>[],
        'reading_now': const <Map<String, dynamic>>[],
        'latest_books': books,
      };
    } catch (_) {
      if (homeError is TimeoutException) {
        throw Exception('明台连接有点慢，请稍后重试');
      }
      throw homeError;
    }
  }

  Future<Map<String, dynamic>> getMingtaiBook(String bookId) async {
    late final http.Response res;
    try {
      res = await AppHttp.client
          .get(
            Uri.parse('${AppConstants.apiBaseUrl}/api/mingtai/books/$bookId'),
            headers: _authHeaders(),
          )
          .timeout(_mingtaiTimeout);
    } on TimeoutException {
      throw Exception('明台书籍加载超时，请稍后重试');
    }

    if (res.statusCode == 200) {
      return jsonDecode(res.body) as Map<String, dynamic>;
    }
    throw Exception('读取明台书籍失败 (HTTP ${res.statusCode}): ${res.body}');
  }

  Future<List<Map<String, dynamic>>> listMingtaiBookReviews(
    String bookId,
  ) async {
    late final http.Response res;
    try {
      res = await AppHttp.client
          .get(
            Uri.parse(
              '${AppConstants.apiBaseUrl}/api/mingtai/books/$bookId/reviews',
            ),
            headers: _authHeaders(),
          )
          .timeout(_mingtaiTimeout);
    } on TimeoutException {
      throw Exception('读者短评加载超时，请稍后重试');
    }

    if (res.statusCode == 200) {
      final data = jsonDecode(res.body) as Map<String, dynamic>;
      return List<Map<String, dynamic>>.from(data['reviews'] ?? []);
    }
    throw Exception('读取读者短评失败 (HTTP ${res.statusCode}): ${res.body}');
  }

  Future<Map<String, dynamic>> createMingtaiBookReview({
    required String bookId,
    required String content,
    required String clientRequestId,
  }) async {
    late final http.Response res;
    try {
      res = await _postAuthorizedJsonWithRetry(
        Uri.parse(
          '${AppConstants.apiBaseUrl}/api/mingtai/books/$bookId/reviews',
        ),
        {'content': content, 'client_request_id': clientRequestId},
      );
    } on TimeoutException {
      throw Exception('发布短评超时，请稍后重试');
    } on SocketException catch (e) {
      throw Exception(_friendlyError(e));
    } on http.ClientException catch (e) {
      throw Exception(_friendlyError(e));
    }

    if (res.statusCode == 201) {
      return jsonDecode(res.body) as Map<String, dynamic>;
    }
    throw Exception('发布短评失败 (HTTP ${res.statusCode}): ${res.body}');
  }

  Future<List<Map<String, dynamic>>> listMingtaiComments({
    required String targetType,
    required String targetId,
  }) async {
    final segment = targetType == 'review' ? 'reviews' : 'annotations';
    final res = await AppHttp.client
        .get(
          Uri.parse(
            '${AppConstants.apiBaseUrl}/api/mingtai/$segment/$targetId/comments',
          ),
          headers: _authHeaders(),
        )
        .timeout(_mingtaiTimeout);
    if (res.statusCode == 200) {
      final data = jsonDecode(res.body) as Map<String, dynamic>;
      return List<Map<String, dynamic>>.from(data['comments'] ?? []);
    }
    throw Exception('读取回应失败 (HTTP ${res.statusCode}): ${res.body}');
  }

  Future<Map<String, dynamic>> createMingtaiComment({
    required String targetType,
    required String targetId,
    required String content,
  }) async {
    final segment = targetType == 'review' ? 'reviews' : 'annotations';
    late final http.Response res;
    try {
      res = await _postAuthorizedJsonWithRetry(
        Uri.parse(
          '${AppConstants.apiBaseUrl}/api/mingtai/$segment/$targetId/comments',
        ),
        {'content': content},
        retries: 0,
      );
    } on TimeoutException catch (e) {
      throw Exception(_friendlyError(e));
    } on SocketException catch (e) {
      throw Exception(_friendlyError(e));
    } on http.ClientException catch (e) {
      throw Exception(_friendlyError(e));
    }
    if (res.statusCode == 201) {
      return jsonDecode(res.body) as Map<String, dynamic>;
    }
    throw Exception('发送回应失败 (HTTP ${res.statusCode}): ${res.body}');
  }

  Future<Map<String, dynamic>> createMingtaiTargetResonance({
    required String targetType,
    required String targetId,
  }) async {
    final segment = targetType == 'review' ? 'reviews' : 'annotations';
    late final http.Response res;
    try {
      res = await _postAuthorizedJsonWithRetry(
        Uri.parse(
          '${AppConstants.apiBaseUrl}/api/mingtai/$segment/$targetId/resonance',
        ),
        const {},
        retries: 0,
      );
    } on TimeoutException catch (e) {
      throw Exception(_friendlyError(e));
    } on SocketException catch (e) {
      throw Exception(_friendlyError(e));
    } on http.ClientException catch (e) {
      throw Exception(_friendlyError(e));
    }
    if (res.statusCode == 201) {
      return jsonDecode(res.body) as Map<String, dynamic>;
    }
    throw Exception('发送共鸣失败 (HTTP ${res.statusCode}): ${res.body}');
  }

  Future<Map<String, dynamic>> listMingtaiNotifications() async {
    final res = await AppHttp.client
        .get(
          Uri.parse('${AppConstants.apiBaseUrl}/api/mingtai/notifications'),
          headers: _authHeaders(),
        )
        .timeout(_mingtaiTimeout);
    if (res.statusCode == 200) {
      return jsonDecode(res.body) as Map<String, dynamic>;
    }
    throw Exception('读取回声失败 (HTTP ${res.statusCode}): ${res.body}');
  }

  Future<int> getMingtaiUnreadNotificationCount() async {
    final res = await AppHttp.client
        .get(
          Uri.parse(
            '${AppConstants.apiBaseUrl}/api/mingtai/notifications/unread-count',
          ),
          headers: _authHeaders(),
        )
        .timeout(_mingtaiTimeout);
    if (res.statusCode == 200) {
      final data = jsonDecode(res.body) as Map<String, dynamic>;
      return int.tryParse(data['unread_count']?.toString() ?? '') ?? 0;
    }
    return 0;
  }

  Future<void> markMingtaiNotificationRead(String notificationId) async {
    final res = await AppHttp.client
        .patch(
          Uri.parse(
            '${AppConstants.apiBaseUrl}/api/mingtai/notifications/$notificationId/read',
          ),
          headers: _authHeaders(),
        )
        .timeout(_mingtaiTimeout);
    if (res.statusCode != 200) {
      throw Exception('更新回声失败 (HTTP ${res.statusCode}): ${res.body}');
    }
  }

  Future<void> markAllMingtaiNotificationsRead() async {
    final res = await AppHttp.client
        .patch(
          Uri.parse(
            '${AppConstants.apiBaseUrl}/api/mingtai/notifications/read-all',
          ),
          headers: _authHeaders(),
        )
        .timeout(_mingtaiTimeout);
    if (res.statusCode != 200) {
      throw Exception('更新回声失败 (HTTP ${res.statusCode}): ${res.body}');
    }
  }

  Future<Map<String, dynamic>> updateMingtaiBookReview({
    required String reviewId,
    required String content,
  }) async {
    late final http.Response res;
    try {
      res = await AppHttp.client
          .patch(
            Uri.parse(
              '${AppConstants.apiBaseUrl}/api/mingtai/reviews/$reviewId',
            ),
            headers: _authHeaders(),
            body: jsonEncode({'content': content}),
          )
          .timeout(_mingtaiTimeout);
    } on TimeoutException {
      throw Exception('修改短评超时，请稍后重试');
    }

    if (res.statusCode == 200) {
      return jsonDecode(res.body) as Map<String, dynamic>;
    }
    throw Exception('修改短评失败 (HTTP ${res.statusCode}): ${res.body}');
  }

  Future<void> deleteMingtaiBookReview(String reviewId) async {
    late final http.Response res;
    try {
      res = await AppHttp.client
          .delete(
            Uri.parse(
              '${AppConstants.apiBaseUrl}/api/mingtai/reviews/$reviewId',
            ),
            headers: _authHeaders(),
          )
          .timeout(_mingtaiTimeout);
    } on TimeoutException {
      throw Exception('删除短评超时，请稍后重试');
    }

    if (res.statusCode == 200) return;
    throw Exception('删除短评失败 (HTTP ${res.statusCode}): ${res.body}');
  }

  Future<Map<String, dynamic>> getMingtaiMyProfile() async {
    late final http.Response res;
    try {
      res = await AppHttp.client
          .get(
            Uri.parse('${AppConstants.apiBaseUrl}/api/mingtai/profiles/me'),
            headers: _authHeaders(),
          )
          .timeout(_mingtaiTimeout);
    } on TimeoutException {
      throw Exception('阅读档案加载超时，请稍后重试');
    }

    if (res.statusCode == 200) {
      return jsonDecode(res.body) as Map<String, dynamic>;
    }
    if (res.statusCode == 404) {
      return _emptyMingtaiProfile(userId: _userId ?? '', email: _email ?? '');
    }
    throw Exception('读取阅读档案失败 (HTTP ${res.statusCode}): ${res.body}');
  }

  Future<Map<String, dynamic>> updateMingtaiMyProfile({
    required String nickname,
    required String avatarUrl,
    required String bio,
  }) async {
    late final http.Response res;
    try {
      res = await AppHttp.client
          .put(
            Uri.parse('${AppConstants.apiBaseUrl}/api/mingtai/profiles/me'),
            headers: _authHeaders(),
            body: jsonEncode({
              'nickname': nickname,
              'avatar_url': avatarUrl,
              'bio': bio,
            }),
          )
          .timeout(_mingtaiTimeout);
    } on TimeoutException {
      throw Exception('资料保存超时，请稍后重试');
    }

    if (res.statusCode == 200) {
      return jsonDecode(res.body) as Map<String, dynamic>;
    }
    throw Exception('保存阅读档案失败 (HTTP ${res.statusCode}): ${res.body}');
  }

  Future<Map<String, dynamic>> uploadMingtaiProfileAvatar({
    required List<int> bytes,
    required String fileName,
    required String mimeType,
    String nickname = '',
    String bio = '',
  }) async {
    late final http.Response res;
    try {
      res = await _postAuthorizedJsonWithRetry(
        Uri.parse('${AppConstants.apiBaseUrl}/api/mingtai/profiles/me/avatar'),
        {
          'file_name': fileName,
          'mime_type': mimeType,
          'image_base64': base64Encode(bytes),
          'nickname': nickname,
          'bio': bio,
        },
        retries: 2,
        timeout: _mingtaiUploadTimeout,
      );
    } on TimeoutException {
      throw Exception('头像上传有点慢，请换一张更小的图片或稍后重试');
    } on HandshakeException {
      throw Exception('安全连接暂时中断，请检查网络后重试');
    } on SocketException {
      throw Exception('网络连接暂时中断，请检查网络后重试');
    } on http.ClientException {
      throw Exception('服务器连接暂时中断，请稍后重试');
    }

    if (res.statusCode == 200 || res.statusCode == 201) {
      return jsonDecode(res.body) as Map<String, dynamic>;
    }
    throw Exception('头像上传失败 (HTTP ${res.statusCode}): ${res.body}');
  }

  Future<Map<String, dynamic>> getMingtaiPublicProfile(String userId) async {
    late final http.Response res;
    try {
      res = await AppHttp.client
          .get(
            Uri.parse(
              '${AppConstants.apiBaseUrl}/api/mingtai/profiles/$userId',
            ),
            headers: _authHeaders(),
          )
          .timeout(_mingtaiTimeout);
    } on TimeoutException {
      throw Exception('公开阅读档案加载超时，请稍后重试');
    }

    if (res.statusCode == 200) {
      return jsonDecode(res.body) as Map<String, dynamic>;
    }
    if (res.statusCode == 404) {
      return _emptyMingtaiProfile(userId: userId, email: '');
    }
    throw Exception('读取公开阅读档案失败 (HTTP ${res.statusCode}): ${res.body}');
  }

  Map<String, dynamic> _emptyMingtaiProfile({
    required String userId,
    required String email,
  }) {
    final nickname = email.trim().isEmpty
        ? '知读读者'
        : email.trim().split('@').first;
    return {
      'profile': {
        'user_id': userId,
        'nickname': nickname.isEmpty ? '知读读者' : nickname,
        'avatar_url': '',
        'bio': '',
      },
      'stats': {
        'public_books': 0,
        'public_thoughts': 0,
        'public_reviews': 0,
        'mingtai_stops': 0,
      },
      'recent_books': [],
      'reviews': [],
      'annotations': [],
    };
  }

  Future<List<Map<String, dynamic>>> listMingtaiBookChapters(
    String bookId,
  ) async {
    late final http.Response res;
    try {
      res = await AppHttp.client
          .get(
            Uri.parse(
              '${AppConstants.apiBaseUrl}/api/mingtai/books/$bookId/chapters',
            ),
            headers: _authHeaders(),
          )
          .timeout(_mingtaiTimeout);
    } on TimeoutException {
      throw Exception('明台章节目录加载超时，请稍后重试');
    }

    if (res.statusCode == 200) {
      final data = jsonDecode(res.body) as Map<String, dynamic>;
      return List<Map<String, dynamic>>.from(data['chapters'] ?? []);
    }
    throw Exception('读取明台章节目录失败 (HTTP ${res.statusCode}): ${res.body}');
  }

  Future<Map<String, dynamic>> getMingtaiBookChapter(
    String bookId,
    int chapterIndex,
  ) async {
    late final http.Response res;
    try {
      res = await AppHttp.client
          .get(
            Uri.parse(
              '${AppConstants.apiBaseUrl}/api/mingtai/books/$bookId/chapters/$chapterIndex',
            ),
            headers: _authHeaders(),
          )
          .timeout(_mingtaiTimeout);
    } on TimeoutException {
      throw Exception('明台章节内容加载超时，请稍后重试');
    }

    if (res.statusCode == 200) {
      final data = jsonDecode(res.body) as Map<String, dynamic>;
      return Map<String, dynamic>.from(data['chapter'] ?? {});
    }
    throw Exception('读取明台章节失败 (HTTP ${res.statusCode}): ${res.body}');
  }

  Future<Map<String, dynamic>> borrowMingtaiBook(String bookId) async {
    late final http.Response res;
    try {
      res = await AppHttp.client
          .post(
            Uri.parse(
              '${AppConstants.apiBaseUrl}/api/mingtai/books/$bookId/borrow',
            ),
            headers: _authHeaders(),
          )
          .timeout(_mingtaiTimeout);
    } on TimeoutException {
      throw Exception('借阅请求超时，请稍后重试');
    }

    if (res.statusCode == 200) {
      return jsonDecode(res.body) as Map<String, dynamic>;
    }
    throw Exception('借阅明台书籍失败 (HTTP ${res.statusCode}): ${res.body}');
  }

  Future<void> recordMingtaiBookRead(String bookId) async {
    try {
      final res = await AppHttp.client
          .post(
            Uri.parse(
              '${AppConstants.apiBaseUrl}/api/mingtai/books/$bookId/read',
            ),
            headers: _authHeaders(),
          )
          .timeout(_mingtaiTimeout);
      if (res.statusCode == 200) return;
      throw Exception('记录明台阅读失败 (HTTP ${res.statusCode}): ${res.body}');
    } on TimeoutException {
      throw Exception('记录明台阅读超时，请稍后重试');
    }
  }

  Future<Map<String, dynamic>> createMingtaiResonance({
    required String annotationId,
    String content = '',
  }) async {
    late final http.Response res;
    try {
      res = await AppHttp.client
          .post(
            Uri.parse(
              '${AppConstants.apiBaseUrl}/api/mingtai/annotations/$annotationId/resonance',
            ),
            headers: _authHeaders(),
            body: jsonEncode({'content': content}),
          )
          .timeout(_mingtaiTimeout);
    } on TimeoutException {
      throw Exception('共鸣发送超时，请稍后重试');
    }

    if (res.statusCode == 201) {
      return jsonDecode(res.body) as Map<String, dynamic>;
    }
    throw Exception('发送共鸣失败 (HTTP ${res.statusCode}): ${res.body}');
  }

  Future<Map<String, dynamic>> createMingtaiAnnotationComment({
    required String annotationId,
    required String content,
  }) async {
    late final http.Response res;
    try {
      res = await AppHttp.client
          .post(
            Uri.parse(
              '${AppConstants.apiBaseUrl}/api/mingtai/annotations/$annotationId/comments',
            ),
            headers: _authHeaders(),
            body: jsonEncode({'content': content}),
          )
          .timeout(_mingtaiTimeout);
    } on TimeoutException {
      throw Exception('评论发送超时，请稍后重试');
    }

    if (res.statusCode == 201) {
      return jsonDecode(res.body) as Map<String, dynamic>;
    }
    throw Exception('发送评论失败 (HTTP ${res.statusCode}): ${res.body}');
  }

  Future<Map<String, dynamic>?> saveReadingProgress({
    required String bookId,
    required double progress,
    required String chapterIndex,
    required double scrollOffset,
    required Map<String, dynamic> version,
    String? cfi,
  }) async {
    final res = await AppHttp.client
        .put(
          Uri.parse(
            '${AppConstants.apiBaseUrl}/api/reading-progress/versioned/${Uri.encodeComponent(bookId)}',
          ),
          headers: _authHeaders(),
          body: jsonEncode({
            'book_id': bookId,
            'progress': progress,
            'chapter_index': chapterIndex,
            'scroll_offset': scrollOffset,
            if (cfi != null && cfi.isNotEmpty) 'cfi': cfi,
            ...version,
          }),
        )
        .timeout(const Duration(seconds: 10));

    if (res.statusCode == 200) {
      final data = jsonDecode(res.body) as Map<String, dynamic>;
      return data['reading_progress'] as Map<String, dynamic>?;
    }
    throw Exception('保存阅读进度失败 (HTTP ${res.statusCode})');
  }

  Future<Map<String, dynamic>?> getReadingProgress(String bookId) async {
    final res = await AppHttp.client
        .get(
          Uri.parse(
            '${AppConstants.apiBaseUrl}/api/reading-progress/versioned/${Uri.encodeComponent(bookId)}',
          ),
          headers: _authHeaders(),
        )
        .timeout(const Duration(seconds: 10));

    if (res.statusCode == 200) {
      final data = jsonDecode(res.body) as Map<String, dynamic>;
      return data['reading_progress'] as Map<String, dynamic>?;
    }
    if (res.statusCode == 404) return null;
    throw Exception('查询阅读进度失败 (HTTP ${res.statusCode}): ${res.body}');
  }

  Future<void> deleteReadingProgress(
    String bookId,
    Map<String, dynamic> version,
  ) async {
    final safeBookId = Uri.encodeComponent(bookId);
    final res = await AppHttp.client
        .delete(
          Uri.parse(
            '${AppConstants.apiBaseUrl}/api/reading-progress/versioned/$safeBookId',
          ),
          headers: _authHeaders(),
          body: jsonEncode(version),
        )
        .timeout(const Duration(seconds: 10));
    if (res.statusCode != 204) {
      throw Exception('删除阅读进度失败 (HTTP ${res.statusCode})');
    }
  }

  // ---- Private library metadata for MCP ----

  Future<void> syncMcpLibraryBooks(
    List<Map<String, dynamic>> books, {
    bool replace = false,
  }) async {
    if (!isLoggedIn) return;
    final res = await AppHttp.client
        .post(
          Uri.parse('${AppConstants.apiBaseUrl}/api/library/books/sync'),
          headers: _authHeaders(),
          body: jsonEncode({'books': books, 'replace': replace}),
        )
        .timeout(const Duration(seconds: 12));
    if (res.statusCode != 200) {
      throw Exception('同步书架元数据失败 (HTTP ${res.statusCode}): ${res.body}');
    }
  }

  Future<void> deleteMcpLibraryBook(String bookId) async {
    if (!isLoggedIn || bookId.trim().isEmpty) return;
    final res = await AppHttp.client
        .delete(
          Uri.parse(
            '${AppConstants.apiBaseUrl}/api/library/books/${Uri.encodeComponent(bookId)}',
          ),
          headers: _authHeaders(),
        )
        .timeout(const Duration(seconds: 10));
    if (res.statusCode != 204 && res.statusCode != 404) {
      throw Exception('删除书架元数据失败 (HTTP ${res.statusCode}): ${res.body}');
    }
  }

  Future<Map<String, dynamic>> getMcpTokenStatus() async {
    final res = await AppHttp.client
        .get(
          Uri.parse('${AppConstants.apiBaseUrl}/api/mcp/token'),
          headers: _authHeaders(),
        )
        .timeout(const Duration(seconds: 10));
    if (res.statusCode == 200) {
      return Map<String, dynamic>.from(jsonDecode(res.body) as Map);
    }
    throw Exception('读取 MCP 状态失败 (HTTP ${res.statusCode}): ${res.body}');
  }

  Future<Map<String, dynamic>> generateMcpToken({String? label}) async {
    final res = await AppHttp.client
        .post(
          Uri.parse('${AppConstants.apiBaseUrl}/api/mcp/token'),
          headers: _authHeaders(),
          body: jsonEncode({
            if (label != null && label.trim().isNotEmpty) 'label': label.trim(),
          }),
        )
        .timeout(const Duration(seconds: 15));
    if (res.statusCode == 201) {
      return Map<String, dynamic>.from(jsonDecode(res.body) as Map);
    }
    throw Exception('生成 MCP token 失败 (HTTP ${res.statusCode}): ${res.body}');
  }

  Future<void> revokeMcpToken() async {
    final res = await AppHttp.client
        .delete(
          Uri.parse('${AppConstants.apiBaseUrl}/api/mcp/token'),
          headers: _authHeaders(),
        )
        .timeout(const Duration(seconds: 10));
    if (res.statusCode != 200) {
      throw Exception('撤销 MCP token 失败 (HTTP ${res.statusCode}): ${res.body}');
    }
  }

  // ---- Internal ----

  Future<void> _saveSession({
    required int operation,
    required String token,
    required String userId,
    required String email,
    bool hasPassword = true,
    bool appleLinked = false,
  }) async {
    await _writeSession(() async {
      _checkAuth(operation);
      final prefs = await SharedPreferences.getInstance();
      // One value is authoritative across process death; legacy keys remain
      // for diagnostics/compatibility but are never combined with this value.
      await _persistEnvelope(
        prefs,
        jsonEncode({
          'version': 2,
          'token': token,
          'user_id': userId,
          'email': email,
          'has_password': hasPassword,
          'apple_linked': appleLinked,
        }),
      );
      await prefs.setString(_tokenKey, token);
      await prefs.setString(_userIdKey, userId);
      await prefs.setString(_emailKey, email);
      await prefs.setBool(_hasPasswordKey, hasPassword);
      await prefs.setBool(_appleLinkedKey, appleLinked);
    });
    _checkAuth(operation);
    _token = token;
    _userId = userId;
    _email = email;
    _hasPassword = hasPassword;
    _appleLinked = appleLinked;
  }

  Future<http.Response> _postJsonOnce(
    Uri uri,
    Map<String, dynamic> body, {
    Map<String, String>? headers,
  }) {
    return AppHttp.client
        .post(
          uri,
          headers: {
            'Content-Type': 'application/json',
            'Accept': 'application/json',
            ...?headers,
          },
          body: jsonEncode(body),
        )
        .timeout(_authTimeout);
  }

  Map<String, String> _authHeaders({String contentType = 'application/json'}) {
    final token = _token?.trim() ?? '';
    return {
      if (token.isNotEmpty) 'Authorization': 'Bearer $token',
      if (contentType.isNotEmpty) 'Content-Type': contentType,
    };
  }

  Future<http.Response> _postJsonWithRetry(
    Uri uri,
    Map<String, dynamic> body, {
    int retries = 2,
  }) async {
    Object? lastError;
    for (var attempt = 0; attempt <= retries; attempt += 1) {
      final client = AppHttp.createClient();
      try {
        final res = await client
            .post(
              uri,
              headers: const {
                'Content-Type': 'application/json',
                'Accept': 'application/json',
              },
              body: jsonEncode(body),
            )
            .timeout(_authTimeout);

        if (res.statusCode >= 500 && attempt < retries) {
          await Future<void>.delayed(
            Duration(milliseconds: 450 * (attempt + 1)),
          );
          continue;
        }
        return res;
      } on TimeoutException catch (e) {
        lastError = e;
      } on HandshakeException catch (e) {
        lastError = e;
      } on SocketException catch (e) {
        lastError = e;
      } on http.ClientException catch (e) {
        lastError = e;
      } finally {
        client.close();
      }

      if (attempt < retries) {
        await Future<void>.delayed(Duration(milliseconds: 400 * (attempt + 1)));
      }
    }

    throw lastError ?? Exception('请求失败');
  }

  Future<http.Response> _postAuthorizedJsonWithRetry(
    Uri uri,
    Map<String, dynamic> body, {
    int retries = 1,
    Duration timeout = _mingtaiTimeout,
  }) async {
    Object? lastError;
    for (var attempt = 0; attempt <= retries; attempt += 1) {
      try {
        final res = await AppHttp.client
            .post(
              uri,
              headers: {
                ..._authHeaders(),
                'Accept': 'application/json',
                'Connection': 'close',
              },
              body: jsonEncode(body),
            )
            .timeout(timeout);
        if (res.statusCode >= 500 && attempt < retries) {
          await Future<void>.delayed(
            Duration(milliseconds: 500 * (attempt + 1)),
          );
          continue;
        }
        return res;
      } on TimeoutException catch (e) {
        lastError = e;
      } on HandshakeException catch (e) {
        lastError = e;
      } on SocketException catch (e) {
        lastError = e;
      } on http.ClientException catch (e) {
        lastError = e;
      }
      if (attempt < retries) {
        await Future<void>.delayed(Duration(milliseconds: 500 * (attempt + 1)));
      }
    }
    throw lastError ?? Exception('请求失败');
  }

  String _publicUrlOrEmpty(String? value) {
    final url = value?.trim() ?? '';
    if (url.startsWith('http://') || url.startsWith('https://')) {
      return url;
    }
    return '';
  }

  String _fallbackSourceBookId({
    required String filePath,
    required String title,
  }) {
    final seed = filePath.trim().isNotEmpty
        ? filePath.trim()
        : '${title.trim()}:${DateTime.now().millisecondsSinceEpoch}';
    return 'local_${md5.convert(utf8.encode(seed))}';
  }

  String _tryDecodeError(String body, int statusCode) {
    try {
      final err = jsonDecode(body);
      return err['error']?.toString() ?? '请求失败 (HTTP $statusCode)';
    } catch (_) {
      final preview = body.length > 150 ? '${body.substring(0, 150)}...' : body;
      return '服务器返回异常 (HTTP $statusCode): $preview';
    }
  }

  String _friendlyError(dynamic e) {
    final s = e.toString();
    if (s.contains('Connection closed before full header') ||
        s.contains('Software caused connection abort') ||
        s.contains('Connection reset by peer') ||
        s.contains('ClientException') ||
        s.contains('SocketException') ||
        s.contains('HandshakeException')) {
      return '安全连接被中断，请重新尝试；如果连续出现，请切换网络并完全重启 App。';
    }
    if (s.contains('TimeoutException')) {
      return '连接超时，请检查网络或稍后重试。';
    }
    return s.length > 100 ? s.substring(0, 100) : s;
  }
}
