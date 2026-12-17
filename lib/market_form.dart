/// The form-only dialect. Shared verbatim by the author kit and the relay.
/// The host owns rendering, substitution, destination choice and insertion.
library;

const formFormat = 'ghost-plugin/2';

enum FormFieldKind { text, number, choice }

class PackField {
  const PackField(this.id, this.label, this.kind, this.required, this.choices);
  final String id;
  final String label;
  final FormFieldKind kind;
  final bool required;
  final List<String> choices;

  String? issue(String value) {
    final v = value.trim();
    if (v.isEmpty) return required ? 'Required' : null;
    if (!_plain(v, 240)) return 'Use one line of at most 240 characters';
    if (kind == FormFieldKind.number && !RegExp(r'^[0-9]{1,16}$').hasMatch(v)) return 'Enter up to 16 digits';
    if (kind == FormFieldKind.choice && !choices.contains(v)) return 'Choose a listed value';
    return null;
  }
}

final _control = RegExp(r'[\p{Cc}\p{Cf}\p{Zl}\p{Zp}]', unicode: true);
final _hole = RegExp(r'\{([a-z][a-z0-9_]{0,23})\}');
bool _plain(Object? v, int max) => v is String && v.trim().isNotEmpty && v.length <= max && !_control.hasMatch(v);

class PackForm {
  const PackForm._(this.fields, this.template);
  final List<PackField> fields;
  final String template;

  /// Never accept a mixture of SMS rules and workspace actions.
  static PackForm parse(Map pack) {
    Never bad(String reason) => throw FormatException(reason);
    final permissions = pack['permissions'];
    if (pack['format'] != formFormat || permissions is! List || permissions.length != 1 || permissions.single != 'write') {
      bad('A form requires only the write permission.');
    }
    if (pack.containsKey('settings') || pack.containsKey('links')) bad('Forms cannot add settings or links.');
    final rules = pack['rules'];
    if (rules is! Map || rules.length != 1 || rules['form'] is! Map) bad('Provide rules.form alone.');
    final form = rules['form'] as Map;
    final raw = form['fields'];
    final template = form['template'];
    if (form.length != 2 || raw is! List || raw.isEmpty || raw.length > 8) bad('Provide a template and one to eight fields.');
    if (template is! String || template.length > 600 || !_plain(template.replaceAll('\n', ' '), 600)) {
      bad('Use up to 600 printable characters in the template.');
    }
    final ids = <String>{};
    final fields = <PackField>[];
    for (final f in raw) {
      if (f is! Map || f.keys.any((k) => !const {'id', 'label', 'kind', 'required', 'choices'}.contains(k)))
        bad('Unknown form field or option.');
      final id = f['id'];
      if (id is! String || !RegExp(r'^[a-z][a-z0-9_]{0,23}$').hasMatch(id) || !ids.add(id)) bad('Use unique lowercase field IDs.');
      final kind = FormFieldKind.values.where((k) => k.name == f['kind']).firstOrNull;
      if (kind == null || !_plain(f['label'], 40) || (f.containsKey('required') && f['required'] is! bool))
        bad('Check the label, kind and required option for $id.');
      final values = f['choices'];
      if (kind == FormFieldKind.choice) {
        if (values is! List ||
            values.length < 2 ||
            values.length > 12 ||
            values.any((s) => !_plain(s, 48)) ||
            values.toSet().length != values.length)
          bad('Give $id two to twelve distinct choices.');
      } else if (f.containsKey('choices')) {
        bad('Only choice fields have choices.');
      }
      fields.add(
        PackField(
          id,
          f['label'] as String,
          kind,
          f['required'] != false,
          values == null ? const [] : List<String>.unmodifiable(values as List),
        ),
      );
    }
    final used = _hole.allMatches(template).map((m) => m[1]!).toList();
    if (used.length != ids.length ||
        !ids.containsAll(used) ||
        !used.toSet().containsAll(ids) ||
        template.replaceAll(_hole, '').contains(RegExp(r'[{}]')))
      bad('Use each field exactly once. Only field IDs may appear in braces.');
    return PackForm._(List.unmodifiable(fields), template);
  }

  /// A literal draft. No second substitution pass, provider mentions, slash
  /// commands, rich formatting or extra input from the surrounding chat.
  String render(Map<String, String> answers) {
    for (final field in fields) {
      final issue = field.issue(answers[field.id] ?? '');
      if (issue != null) throw FormatException(field.label + ' — ' + issue);
    }
    final draft = template.replaceAllMapped(_hole, (m) => (answers[m[1]] ?? '').trim()).trim();
    if (draft.isEmpty || draft.length > 1800) throw const FormatException('Draft must contain 1 to 1,800 characters.');
    const literal = {'@': '＠', '<': '‹', '>': '›', '*': '＊', '_': '＿', '`': 'ˋ', '~': '～', '|': '｜'};
    return draft
        .replaceAllMapped(RegExp(r'[@<>*_`~|]'), (m) => literal[m[0]]!)
        .replaceAllMapped(RegExp(r'^/', multiLine: true), (_) => '／');
  }
}
