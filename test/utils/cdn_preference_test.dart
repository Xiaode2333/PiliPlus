import 'dart:io';

import 'package:PiliPlus/models/common/video/cdn_type.dart';
import 'package:PiliPlus/utils/storage.dart';
import 'package:PiliPlus/utils/storage_key.dart';
import 'package:PiliPlus/utils/storage_pref.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive_ce/hive.dart';

void main() {
  late Directory directory;
  setUpAll(() async {
    directory = await Directory.systemTemp.createTemp('piliplus_cdn_pref_');
    Hive.init(directory.path);
    GStorage.setting = await Hive.openBox('cdn_preference_check');
  });
  setUp(() => GStorage.setting.clear());
  tearDownAll(() async {
    await Hive.close();
    await directory.delete(recursive: true);
  });

  test('new Windows settings default to automatic CDN selection', () {
    expect(
      Pref.defaultCDNService,
      Platform.isWindows || Platform.isAndroid
          ? CDNService.auto
          : CDNService.backupUrl,
    );
  });
  test('existing manual CDN choice is preserved', () async {
    await GStorage.setting.put(SettingBoxKey.CDNService, 'cos');
    expect(Pref.defaultCDNService, CDNService.cos);
  });
  test(
    'automatic mode leaves a preference readable by the previous version',
    () async {
      await GStorage.setting.put(SettingBoxKey.CDNService, 'cos');
      await GStorage.setting.put(SettingBoxKey.autoCDN, true);
      expect(Pref.defaultCDNService, CDNService.auto);
      expect(GStorage.setting.get(SettingBoxKey.CDNService), 'cos');
    },
  );
  test('turning off automatic mode restores the manual preference', () async {
    await GStorage.setting.put(SettingBoxKey.CDNService, 'cos');
    await GStorage.setting.put(SettingBoxKey.autoCDN, false);
    expect(Pref.defaultCDNService, CDNService.cos);
  });
}
