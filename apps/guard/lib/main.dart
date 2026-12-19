import 'package:asap_core/asap_core.dart';
import 'package:material_ui/material_ui.dart';

void main() {
  runApp(const AsapGuardApp());
}

class AsapGuardApp extends StatelessWidget {
  const AsapGuardApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'ASAP Guard',
      debugShowCheckedModeBanner: false,
      theme: ThemeData.dark(useMaterial3: true).copyWith(
        scaffoldBackgroundColor: const Color(0xFF0D1117),
        colorScheme: const ColorScheme.dark(
          primary: Color(0xFFFF3B30),
          surface: Color(0xFF161B22),
        ),
      ),
      home: const GuardPlaceholderScreen(),
    );
  }
}

class GuardPlaceholderScreen extends StatelessWidget {
  const GuardPlaceholderScreen({super.key});

  @override
  Widget build(BuildContext context) {
    // Reference asap_core so the shared package dependency stays exercised at compile time.
    final defaultSanctuaryCount = LocalGeoMath.defaultSeedSanctuaries.length;

    return Scaffold(
      appBar: AppBar(
        backgroundColor: const Color(0xFF161B22),
        title: const Text(
          'ASAP Guard',
          style: TextStyle(fontWeight: FontWeight.bold, letterSpacing: 1.2),
        ),
      ),
      body: Center(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const Icon(Icons.shield_outlined, size: 56, color: Color(0xFF58A6FF)),
              const SizedBox(height: 16),
              const Text(
                'ASAP Guard',
                style: TextStyle(fontSize: 24, fontWeight: FontWeight.bold),
              ),
              const SizedBox(height: 8),
              Text(
                'Responder console app scaffold ($defaultSanctuaryCount campus havens configured).',
                textAlign: TextAlign.center,
                style: const TextStyle(color: Colors.white70),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
