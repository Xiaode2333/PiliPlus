import 'package:flutter_test/flutter_test.dart';

import '../../tool/playback_transport_check.dart' as checks;

void main() {
  test(
    'playback transport handles Range, CDN scheduling and failures',
    checks.main,
    timeout: const Timeout(Duration(seconds: 30)),
  );
}
