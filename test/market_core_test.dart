// The relay accepts a plugin for Vault, Drop, Share Location or Torrents only in its exact form. It also holds
// services/relay/lib/market_core.dart to the same text as packages/uplink_plugin_kit/lib/core_feature.dart: edit both.
import 'dart:convert';
import 'dart:io';
import 'package:ghost_relay/market_pack.dart';
import 'package:test/test.dart';

import 'market_fixtures.dart';

Map<String, Object?> declaration(String id) => (jsonDecode(billsPack) as Map).cast<String, Object?>()
  ..remove('settings')
  ..remove('links')
  ..['id'] = id
  ..['developer'] = 'matt'
  ..['version'] = '1.0.0'
  ..['format'] = coreFormat
  ..['minApp'] = id == 'vault' ? '0.14.5' : id == 'torrents' ? '0.17.2' : '0.14.6'
  ..['name'] = {'vault': 'Vault', 'drop': 'Drop', 'sharelocation': 'Share Location', 'torrents': 'Torrents'}[id]
  ..['permissions'] = ['core.$id']
  ..['rules'] = {'core': id};

void main() {
  for (final id in ['drop', 'sharelocation', 'torrents']) {
    test('only the exact $id core permission passes review', () {
      final pack = declaration(id);
      expect(checkPackTop(pack).top!.permissions, ['core.$id']);
      for (final change in [
        {
          'permissions': ['core.vault'],
        },
        {
          'rules': {'core': id, 'action': 'read'},
        },
        {'name': 'Vault'},
        if (id == 'torrents') {'developer': 'another'},
        {'links': []},
        {'minApp': '0.14.5'},
        {'format': 'ghost-plugin/1'},
      ]) {
        expect(checkPackTop({...pack, ...change}).issues, isNotEmpty);
      }
    });
  }
  final pack = declaration('vault');
  test('the author kit and relay agree on the native boundary', () {
    expect(File('lib/market_core.dart').readAsStringSync(), File('../../packages/uplink_plugin_kit/lib/core_feature.dart').readAsStringSync());
    final parsed = checkPackTop(pack);
    expect(parsed.issues, isEmpty);
    expect(parsed.top!.permissions, ['core.vault']);
    for (final change in [
      {
        'rules': {'core': 'vault', 'script': 'anything'},
      },
      {
        'rules': {'core': 'unknown'},
      },
      {'permissions': []},
      {'links': []},
      {'settings': []},
      {
        'permissions': ['core.vault', 'write'],
      },
      {'id': 'other'},
      {'format': 'ghost-plugin/1'},
    ]) {
      expect(checkPackTop({...pack, ...change}).issues, isNotEmpty);
    }
  });
}
