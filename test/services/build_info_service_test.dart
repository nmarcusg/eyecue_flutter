import 'package:eyecue_flutter/services/build_info_service.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('BuildInfoService', () {
    test('formats native bundle version fields for research metadata', () {
      expect(
        BuildInfoService.formatVersion({
          'versionName': '1.4.2',
          'versionCode': 19,
          'platform': 'ios',
          'bundleId': 'com.example.eyecue',
        }),
        '1.4.2+19',
      );
    });

    test('rejects incomplete native build info', () {
      expect(BuildInfoService.formatVersion(null), isNull);
      expect(BuildInfoService.formatVersion({'versionName': '1.4.2'}), isNull);
      expect(
        BuildInfoService.formatVersion({'versionName': '', 'versionCode': 19}),
        isNull,
      );
    });
  });
}
