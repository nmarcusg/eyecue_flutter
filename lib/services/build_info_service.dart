import 'dart:io';

import 'package:flutter/services.dart';

/// Reads the installed iOS bundle version through the app-owned native bridge.
/// Android keeps the existing compile-time value and does not call the bridge.
abstract final class BuildInfoService {
  static const _channel = MethodChannel('eyecue/build_info');
  static const _fallbackVersion = String.fromEnvironment(
    'EYECUE_APP_VERSION',
    defaultValue: '1.0.0+1',
  );

  static Future<String> appVersion() async {
    if (!Platform.isIOS) return _fallbackVersion;
    try {
      final value = await _channel.invokeMapMethod<String, dynamic>(
        'getBuildInfo',
      );
      return formatVersion(value) ?? _fallbackVersion;
    } on PlatformException {
      return _fallbackVersion;
    } on MissingPluginException {
      return _fallbackVersion;
    }
  }

  /// Formats the native bridge response into the existing telemetry version
  /// field. A malformed response safely falls back to the compile-time value.
  static String? formatVersion(Map<String, dynamic>? value) {
    final name = value?['versionName'];
    final code = value?['versionCode'];
    if (name is! String || name.isEmpty || code == null) return null;
    return '$name+$code';
  }
}
