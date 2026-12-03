import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:scoped_file_access/scoped_file_access.dart';

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('listGrantedRoots completes without throwing', (tester) async {
    final roots = await ScopedFileAccess.listGrantedRoots();
    expect(roots, isA<List<String>>());
  });
}
