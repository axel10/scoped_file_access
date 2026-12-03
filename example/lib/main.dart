import 'package:material_ui/material_ui.dart';
import 'package:scoped_file_access/scoped_file_access.dart';

void main() {
  runApp(const MyApp());
}

class MyApp extends StatefulWidget {
  const MyApp({super.key});

  @override
  State<MyApp> createState() => _MyAppState();
}

class _MyAppState extends State<MyApp> {
  String _status = 'Ready';

  Future<void> _pickFolder() async {
    final result = await ScopedFileAccess.pickDirectory();
    if (!mounted) return;
    setState(() {
      if (result.accessDenied) {
        _status = 'Access denied';
      } else if (result.hasPath) {
        _status = 'Picked: ${result.path}';
      } else {
        _status = 'Cancelled';
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      home: Scaffold(
        appBar: AppBar(title: const Text('ScopedFileAccess Example')),
        body: Center(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(_status),
              const SizedBox(height: 16),
              ElevatedButton(
                onPressed: _pickFolder,
                child: const Text('Pick Directory'),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
