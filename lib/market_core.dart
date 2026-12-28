/// The complete native feature vocabulary. Kept identical in the relay and kit.
/// A declaration has no executable content, parameters, callbacks or return channel.
const coreFormat = 'ghost-plugin/4';

enum CoreFeature {
  vault('Vault', '0.14.5'),
  drop('Drop', '0.14.6'),
  sharelocation('Share Location', '0.14.6'),
  torrents('Torrents', '0.17.2');

  const CoreFeature(this.title, this.minimum);
  final String title;
  final String minimum;

  static CoreFeature? named(Object? id) =>
      values.where((c) => c.name == id).firstOrNull;

  static CoreFeature parse(Map pack) {
    final feature = named(pack['id']);
    final rules = pack['rules'];
    final permissions = pack['permissions'];
    if (feature == null ||
        pack['format'] != coreFormat ||
        pack['name'] != feature.title ||
        (feature == torrents && pack['developer'] != 'matt') ||
        pack['minApp'] != feature.minimum ||
        rules is! Map ||
        rules.length != 1 ||
        rules['core'] != feature.name ||
        permissions is! List ||
        permissions.length != 1 ||
        permissions.single != 'core.${feature.name}' ||
        pack.containsKey('links') ||
        pack.containsKey('settings')) {
      throw const FormatException(
        'Use the exact core name, version and permission without extra rules, links or settings.',
      );
    }
    return feature;
  }
}
