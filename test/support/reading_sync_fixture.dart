part of '../services/reading_sync_boundaries_test.dart';

const owner = '11111111-1111-4111-8111-111111111111';
const remoteId = '22222222-2222-4222-8222-222222222222';
const followId = '33333333-3333-4333-8333-333333333333';
const other = '44444444-4444-4444-8444-444444444444';

class _RealHttp extends HttpOverrides {}

class _LocalHttp implements HttpClient {
  final HttpClient client;
  final int port;
  _LocalHttp(this.client, this.port);
  @override
  Future<HttpClientRequest> openUrl(String method, Uri url) => client.openUrl(
    method,
    url.replace(scheme: 'http', host: '127.0.0.1', port: _overridePort ?? port),
  );
  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}

late Database db;
late Directory dir;
late HttpServer server;
late HttpClient client;
late Future<void> Function(HttpRequest) handler;
final releases = <Completer<void>>[];
int? _overridePort;
Future<void> Function()? capabilityHook;
bool conditionalSupport = true;

Future<T> online<T>(Future<T> Function() run, {int? port}) async {
  _overridePort = port;
  try {
    return await HttpOverrides.runZoned(
      run,
      createHttpClient: (_) => _LocalHttp(client, server.port),
    );
  } finally {
    _overridePort = null;
  }
}

Future<void> account(String id) async {
  final prefs = await SharedPreferences.getInstance();
  await prefs.setString('auth_user_id', id);
  await prefs.setString('auth_token', 'synthetic-$id');
  await BmobApi.instance.init();
}

Map<String, dynamic> withProof(
  Map<String, dynamic> row, {
  int version = 2,
  String? writer,
  int? revision,
}) => {
  ...row,
  'sync_confirmation': {
    'protocol': 1,
    'server_version': '$version',
    'content_hash': TraceServerContentHash.hash(row),
    'writer_id': writer,
    'client_revision': revision,
  },
};

Map<String, dynamic> remote() => withProof({
  'id': remoteId,
  'user_id': owner,
  'client_entry_id': 'trace',
  'book_id': 'book',
  'source': 'thought',
  'user_input': 'old cloud',
  'metadata_json': {'local_id': 'trace'},
  'created_at': '2026-01-01T00:00:00Z',
  'updated_at': '2026-01-01T00:00:00Z',
});

// A matching authenticated read establishes a read baseline, never an ACK.
Future<void> establishReadBaseline() async {
  final saved = handler;
  final local = (await db.query('user_entries')).single;
  handler = (request) async => request.response.write(
    jsonEncode({
      'entries': [
        withProof({...remote(), 'user_input': local['user_input']}, version: 1),
      ],
    }),
  );
  try {
    await BookService.getUserEntries(bookId: 'book');
  } finally {
    handler = saved;
  }
  expect(
    (await db.query('reading_sync_baselines')).single['confirmation_kind'],
    'read',
  );
}

Map<String, dynamic> mockAcknowledgement(Map sent) => withProof(
  {
    ...remote(),
    ...Map<String, dynamic>.from(sent),
    'id': remoteId,
    'user_id': owner,
    'client_entry_id': 'trace',
  },
  writer: sent['writer_id'],
  revision: sent['client_revision'],
);
Future<void> entry() => db
    .insert('user_entries', {
      'id': 'trace',
      'user_id': owner,
      'book_id': 'book',
      'source': 'thought',
      'user_input': 'local edit',
      'bmob_id': remoteId,
      'created_at': '2026-01-01T00:00:00Z',
      'updated_at': '2026-02-01T00:00:00Z',
    })
    .then((_) {});
Future<void> revision(String operation) => db
    .insert('upload_entity_revisions', {
      'user_id': owner,
      'entity_type': 'trace',
      'entity_id': 'trace',
      'last_revision': 2,
      'state_hash': uploadStateHash(operation, const {}),
      'book_id': 'book',
    })
    .then((_) {});
Future<void> follow(
  String id, {
  String? user = owner,
  int synced = 1,
  String remote = followId,
  String time = '2026-01-01T00:00:00Z',
  String answer = 'answer',
}) => db
    .insert('user_entry_follow_ups', {
      'id': id,
      'user_id': user,
      'entry_id': 'trace',
      'remote_id': remote,
      'remote_synced': synced,
      'question': 'question',
      'answer': answer,
      'created_at': time,
    })
    .then((_) {});
Future<RecapLocalProof> inspect({
  RecapFollowScope mode = RecapFollowScope.none,
  List<String> ids = const [],
}) => BookRecapLocalGuard(() async => db).inspect(
  AuthSessionScope.capture(),
  'book',
  [RecapLocalSelection('trace', followScope: mode, followUpIds: ids)],
);

void setupReadingSyncFixture() {
  TestWidgetsFlutterBinding.ensureInitialized();
  sqfliteFfiInit();
  databaseFactory = databaseFactoryFfi;
  setUpAll(() async {
    client = HttpOverrides.runWithHttpOverrides(
      () => HttpClient(),
      _RealHttp(),
    );
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((request) async {
      request.response.headers.contentType = ContentType.json;
      if (request.uri.queryParameters['sync_capabilities'] == '1') {
        await capabilityHook?.call();
        request.response.write(
          jsonEncode({
            'sync_capabilities': {
              'protocol': 1,
              'conditional_writes': conditionalSupport,
              'legacy_writes_blocked': true,
            },
          }),
        );
        await request.response.close();
        return;
      }
      await handler(request);
      await request.response.close();
    });
  });
  setUp(() async {
    capabilityHook = null;
    conditionalSupport = true;
    SharedPreferences.setMockInitialValues({});
    await account(owner);
    dir = await Directory.systemTemp.createTemp('zhidu-reading-boundary-');
    db = await DatabaseService.openForTesting('${dir.path}/synthetic.db');
    handler = (request) async {
      expect(request.uri.path, '/api/entries');
      request.response.write(
        jsonEncode({
          'entries': [remote()],
        }),
      );
    };
  });
  tearDown(() async {
    for (final release in releases) {
      if (!release.isCompleted) release.complete();
    }
    releases.clear();
    await db.close();
    await dir.delete(recursive: true);
  });
  tearDownAll(() async {
    client.close(force: true);
    await server.close(force: true);
  });
}
