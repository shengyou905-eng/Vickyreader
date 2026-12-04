import 'package:flutter_test/flutter_test.dart';
import 'package:ai_reader/app.dart';
import 'package:ai_reader/providers/bookshelf_provider.dart';
import 'package:ai_reader/screens/bookshelf/bookshelf_screen.dart';
import 'package:ai_reader/services/database_service.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Database db;
  setUpAll(() async {
    sqfliteFfiInit();
    databaseFactory = databaseFactoryFfiNoIsolate;
    db = await DatabaseService.openForTesting(inMemoryDatabasePath);
  });
  tearDownAll(() => db.close());
  testWidgets('App can launch in English', (WidgetTester tester) async {
    SharedPreferences.setMockInitialValues({'locale_code': 'en'});
    await tester.pumpWidget(const AiReaderApp());
    await tester.pumpAndSettle();
    final shelf = tester
        .element(find.byType(BookshelfScreen))
        .read<BookshelfProvider>();
    expect(shelf.isEmpty, isTrue);
    expect(find.text('ReadU'), findsOneWidget);
    expect(find.text('Library'), findsOneWidget);
    expect(find.text('Xiaou'), findsOneWidget);
    expect(find.text('Free Notes'), findsOneWidget);
    expect(find.text('Mingtai'), findsOneWidget);
  });
}
