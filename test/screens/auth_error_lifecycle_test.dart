import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:ai_reader/providers/auth_provider.dart';
import 'package:ai_reader/screens/auth/auth_screen.dart';
import 'package:ai_reader/services/auth_service.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _ViewAuth extends AuthProvider {
  String? message;
  int clears = 0;
  @override
  String? get error => message;
  @override
  void clearError() {
    clears++;
    message = null;
    super.clearError();
  }

  void fail() {
    message = 'synthetic previous login error';
    notifyListeners();
  }
}

class _RealHttp extends HttpOverrides {}

class _LoopbackClient implements HttpClient {
  final HttpClient client;
  final int port;
  _LoopbackClient(this.client, this.port);
  @override
  Future<HttpClientRequest> openUrl(String method, Uri url) => client.openUrl(
    method,
    url.replace(scheme: 'http', host: '127.0.0.1', port: port),
  );
  @override
  void close({bool force = false}) => client.close(force: force);
  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    await AuthService.init();
  });

  Widget page(_ViewAuth auth, {Key? key}) =>
      ChangeNotifierProvider<AuthProvider>.value(
        value: auth,
        child: MaterialApp(home: AuthScreen(key: key)),
      );

  testWidgets(
    'entry hides and clears previous errors without a first-frame flash',
    (tester) async {
      final auth = _ViewAuth()..fail();
      await tester.pumpWidget(page(auth));
      expect(find.text('synthetic previous login error'), findsNothing);
      await tester.pumpAndSettle();
      expect(auth.error, isNull);
      expect(auth.clears, 1);
      auth.fail();
      await tester.pump();
      expect(find.text('synthetic previous login error'), findsOneWidget);
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pumpWidget(page(auth, key: const ValueKey('reopen')));
      await tester.pumpAndSettle();
      expect(auth.error, isNull);
      expect(auth.clears, 2);
      await tester.pumpWidget(const SizedBox.shrink());
      auth.dispose();
    },
  );

  testWidgets(
    'both tab directions clear errors while new failures remain visible',
    (tester) async {
      final auth = _ViewAuth();
      await tester.pumpWidget(page(auth));
      await tester.pumpAndSettle();
      for (final index in [1, 0]) {
        auth.fail();
        await tester.pump();
        expect(find.text('synthetic previous login error'), findsOneWidget);
        await tester.tap(find.byType(Tab).at(index));
        await tester.pumpAndSettle();
        expect(auth.error, isNull);
        expect(find.text('synthetic previous login error'), findsNothing);
      }
      expect(auth.clears, 3);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox.shrink());
      auth.dispose();
    },
  );

  for (final clear in [false, true]) {
    test('real Apple provider late native failure: clear=$clear', () async {
      const channel = MethodChannel(
        'com.aboutyou.dart_packages.sign_in_with_apple',
      );
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      final received = Completer<void>();
      final release = Completer<void>();
      messenger.setMockMethodCallHandler(channel, (call) async {
        expect(call.method, 'isAvailable');
        received.complete();
        await release.future;
        throw PlatformException(
          code: 'synthetic',
          message: 'synthetic Apple rejected',
        );
      });
      final auth = AuthProvider();
      await Future<void>.delayed(Duration.zero);
      try {
        final pending = auth.signInWithApple();
        await received.future;
        if (clear) auth.clearError();
        release.complete();
        expect(await pending, isFalse);
        expect(
          auth.error,
          clear ? isNull : contains('synthetic Apple rejected'),
        );
        expect(auth.isLoading, isFalse);
        expect(AuthService.isLoggedIn, isFalse);
      } finally {
        if (!release.isCompleted) release.complete();
        messenger.setMockMethodCallHandler(channel, null);
        auth.dispose();
      }
    });
  }

  for (final register in [false, true]) {
    for (final clear in [false, true]) {
      test(
        'real provider ${register ? 'register' : 'login'} late failure: clear=$clear',
        () async {
          final received = Completer<void>();
          final release = Completer<void>();
          final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
          final clients = <HttpClient>[];
          server.listen((request) async {
            await utf8.decoder.bind(request).join();
            received.complete();
            await release.future;
            request.response.statusCode = 401;
            request.response.headers.contentType = ContentType.json;
            request.response.write('{"error":"synthetic rejected"}');
            await request.response.close();
          });
          // Use a real provider, not the UI-only override, for asynchronous fencing.
          final real = AuthProvider();
          await Future<void>.delayed(Duration.zero);
          try {
            await HttpOverrides.runZoned(
              () async {
                final pending = register
                    ? real.signUp('test@example.invalid', 'synthetic-password')
                    : real.signIn('test@example.invalid', 'synthetic-password');
                await received.future.timeout(const Duration(seconds: 5));
                if (clear) real.clearError();
                release.complete();
                expect(await pending, isFalse);
                expect(
                  real.error,
                  clear ? isNull : contains('synthetic rejected'),
                );
                expect(real.isLoading, isFalse);
                real.clearError();
                expect(real.error, isNull);
                expect(AuthService.isLoggedIn, isFalse);
              },
              createHttpClient: (_) {
                final client = HttpOverrides.runWithHttpOverrides(
                  () => HttpClient(),
                  _RealHttp(),
                );
                clients.add(client);
                return _LoopbackClient(client, server.port);
              },
            );
          } finally {
            if (!release.isCompleted) release.complete();
            for (final client in clients) {
              client.close(force: true);
            }
            await server.close(force: true);
            real.dispose();
          }
        },
      );
    }
  }
}
