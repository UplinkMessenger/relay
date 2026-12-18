/// Shared by the kit and the standalone relay. Keep both copies identical.
const effectFormat = 'ghost-plugin/3';

enum EffectPermission {
  typing('perm.composer.typing'),
  render('perm.renderer.write'),
  accent('perm.theme.read');

  const EffectPermission(this.wire);
  final String wire;
}

enum EffectOperation { particles, shake }

/// All references resolve to the pack's own validated settings. No callbacks,
/// scripts, text, paths, coordinates or arbitrary Flutter objects cross this API.
typedef TypingEffect = ({
  EffectOperation operation,
  String? enabledBy,
  String? intensity,
  String? palette,
  int durationMs,
  int count,
  int gravity,
  int amplitudeX,
  int amplitudeY,
});

class EffectPlan {
  EffectPlan._(this.permissions, this.effects);
  final Set<EffectPermission> permissions;
  final List<TypingEffect> effects;
  bool get accent => permissions.contains(EffectPermission.accent);
  bool has(EffectOperation op) => effects.any((e) => e.operation == op);

  /// The compiler requires exact agreement between scopes and operations.
  /// Only shrinkage can reuse a previous local grant.
  bool coveredBy(EffectPlan? old) =>
      old != null &&
      old.permissions.containsAll(permissions) &&
      effects.every((e) => old.has(e.operation));

  static EffectPlan parse(Map pack) {
    Never bad(String message) => throw FormatException(message);
    void check(bool valid, String message) {
      if (!valid) bad(message);
    }

    Map fields(Object? value, Set<String> allowed) {
      if (value is! Map || value.keys.any((key) => !allowed.contains(key)))
        bad('Invalid or unknown effect field.');
      return value;
    }

    List array(Object? value, int max) {
      if (value is! List || value.isEmpty || value.length > max)
        bad('Expected 1 to $max entries.');
      return value;
    }

    int number(Object? value, int min, int max) {
      if (value is! int || value < min || value > max)
        bad('Expected integer in $min..$max.');
      return value;
    }

    check(pack['format'] == effectFormat, 'Unsupported format.');
    check(!pack.containsKey('links'), 'Effects cannot open links.');
    final permissions = <EffectPermission>{};
    final allowed = <EffectOperation>{};
    for (final item in array(pack['permissions'], 3)) {
      final p = fields(item, {'permission', 'scope'});
      final id = EffectPermission.values
          .where((e) => e.wire == p['permission'])
          .firstOrNull;
      if (id == null || !permissions.add(id))
        bad('Unknown or duplicate permission.');
      switch (id) {
        case EffectPermission.typing:
          check(!p.containsKey('scope'), 'Typing accepts no additional scope.');
        case EffectPermission.accent:
          final scope = fields(p['scope'], {'tokens'});
          check(
            array(scope['tokens'], 1).single == 'accent',
            'Only the accent token is available.',
          );
        case EffectPermission.render:
          final scope = fields(p['scope'], {'surfaces', 'operations'});
          check(
            array(scope['surfaces'], 1).single == 'window.content',
            'Only window.content is available.',
          );
          for (final word in array(scope['operations'], 2)) {
            final op = EffectOperation.values
                .where((e) => e.name == word)
                .firstOrNull;
            if (op == null || !allowed.add(op))
              bad('Unknown or duplicate renderer operation.');
          }
      }
    }
    check(
      permissions.containsAll({
        EffectPermission.typing,
        EffectPermission.render,
      }),
      'Typing and scoped renderer access are required.',
    );

    final settings = <String, Map>{};
    if (pack.containsKey('settings')) {
      for (final s in array(pack['settings'], 12)) {
        if (s is! Map ||
            s['key'] is! String ||
            !const {'toggle', 'choice'}.contains(s['type']) ||
            settings.containsKey(s['key']))
          bad('Invalid effect setting.');
        settings[s['key'] as String] = s;
      }
    }
    String? binding(Map e, String key, [Set<String>? choices]) {
      if (!e.containsKey(key)) return null;
      final name = e[key];
      final setting = settings[name];
      if (name is! String ||
          setting == null ||
          setting['type'] != (choices == null ? 'toggle' : 'choice'))
        bad('Invalid $key binding.');
      if (choices != null) {
        final options = array(setting['options'], choices.length);
        check(
          options.length == choices.length &&
              options.every((o) => o is Map && choices.contains(o['value'])),
          'Invalid $key choices.',
        );
      }
      return name;
    }

    final rules = fields(pack['rules'], {'effects'});
    final effects = <TypingEffect>[];
    var usesAccent = false;
    for (final item in array(rules['effects'], 2)) {
      final particles = item is Map && item['operation'] == 'particles';
      final e = fields(item, {
        'on',
        'operation',
        'surface',
        'enabledBy',
        'intensity',
        'durationMs',
        if (particles) ...{
          'origin',
          'count',
          'gravity',
          'palette',
        } else ...{
          'amplitudeX',
          'amplitudeY',
        },
      });
      check(
        e['on'] == 'composer.typed' && e['surface'] == 'window.content',
        'Invalid event or surface.',
      );
      final op = EffectOperation.values
          .where((o) => o.name == e['operation'])
          .firstOrNull;
      if (op == null || !allowed.remove(op))
        bad('Undeclared or duplicate operation.');
      if (particles)
        check(e['origin'] == 'composer.caret', 'Invalid particle anchor.');
      final palette = binding(e, 'palette', {'rainbow', 'accent'});
      usesAccent |= palette != null;
      effects.add((
        operation: op,
        enabledBy: binding(e, 'enabledBy'),
        intensity: binding(e, 'intensity', {'subtle', 'normal', 'extreme'}),
        palette: palette,
        durationMs: number(
          e['durationMs'],
          particles ? 100 : 60,
          particles ? 800 : 150,
        ),
        count: particles ? number(e['count'], 1, 12) : 0,
        gravity: particles ? number(e['gravity'], 0, 1200) : 0,
        amplitudeX: particles ? 0 : number(e['amplitudeX'], 0, 3),
        amplitudeY: particles ? 0 : number(e['amplitudeY'], 0, 3),
      ));
    }
    check(
      allowed.isEmpty &&
          usesAccent == permissions.contains(EffectPermission.accent),
      'Unused permission or missing theme scope.',
    );
    return EffectPlan._(
      Set.unmodifiable(permissions),
      List.unmodifiable(effects),
    );
  }
}
