import 'dart:convert';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';

import '../../../../core/theme/app_colors.dart';
import '../../../../core/theme/app_typography.dart';
import '../../data/defaulter_repository.dart';

/// The letter designer: fixed text, logo, header, date and signatures are edited here.
/// Saving makes a Word template on the server; the same file can be downloaded and edited in Word.
class TemplateDesignerScreen extends StatefulWidget {
  /// Current form values (as sent by the server) and the starter values.
  final Map<String, dynamic> design;
  final Map<String, dynamic> defaults;
  const TemplateDesignerScreen({super.key, required this.design, required this.defaults});

  @override
  State<TemplateDesignerScreen> createState() => _TemplateDesignerScreenState();
}

class _TemplateDesignerScreenState extends State<TemplateDesignerScreen> {
  final Map<String, TextEditingController> _c = {};
  late TextEditingController _address;
  late TextEditingController _paragraphs;
  final List<Map<String, TextEditingController>> _sig = [];
  String _logo = '';
  bool _saving = false;
  String? _error;

  static const List<String> _simpleKeys = [
    'header_title', 'header_subtitle', 'reference_label', 'date_label', 'date_text',
    'title', 'to_label', 'greeting', 'latin_font', 'devanagari_font', 'font_size',
  ];

  @override
  void initState() {
    super.initState();
    _load(widget.design);
  }

  String _s(Map<String, dynamic> d, String k) => (d[k] ?? '').toString();

  List<String> _strings(dynamic v) =>
      (v is List ? v : const []).map((e) => e.toString()).toList();

  void _load(Map<String, dynamic> d) {
    for (final k in _simpleKeys) {
      _c[k] = TextEditingController(text: _s(d, k));
    }
    _address = TextEditingController(text: _strings(d['address_lines']).join('\n'));
    _paragraphs = TextEditingController(text: _strings(d['paragraphs']).join('\n\n'));
    _logo = _s(d, 'logo_b64');
    _sig.clear();
    final sigs = (d['signatories'] is List) ? (d['signatories'] as List) : const [];
    for (int i = 0; i < 3; i++) {
      final s = i < sigs.length ? Map<String, dynamic>.from(sigs[i] as Map) : <String, dynamic>{};
      _sig.add({
        'name': TextEditingController(text: _s(s, 'name')),
        'role': TextEditingController(text: _s(s, 'role')),
        'extra': TextEditingController(text: _s(s, 'extra')),
      });
    }
  }

  @override
  void dispose() {
    for (final c in _c.values) {
      c.dispose();
    }
    _address.dispose();
    _paragraphs.dispose();
    for (final s in _sig) {
      for (final c in s.values) {
        c.dispose();
      }
    }
    super.dispose();
  }

  Future<void> _pickLogo() async {
    final file = await FilePicker.pickFile(type: FileType.image);
    if (file == null) return;
    final bytes = await file.readAsBytes();
    if (bytes.length > 4 * 1024 * 1024) {
      setState(() => _error = 'The logo is larger than 4 MB. Choose a smaller image.');
      return;
    }
    setState(() {
      _logo = base64Encode(bytes);
      _error = null;
    });
  }

  Map<String, dynamic> _collect() {
    final out = <String, dynamic>{
      for (final k in _simpleKeys) k: _c[k]!.text.trim(),
      'logo_b64': _logo,
      'address_lines': _address.text.split('\n').map((e) => e.trim()).where((e) => e.isNotEmpty).toList(),
      'paragraphs': _paragraphs.text
          .split(RegExp(r'\n\s*\n'))
          .map((e) => e.replaceAll('\n', ' ').trim())
          .where((e) => e.isNotEmpty)
          .toList(),
      'signatories': [
        for (final s in _sig)
          {'name': s['name']!.text.trim(), 'role': s['role']!.text.trim(), 'extra': s['extra']!.text.trim()}
      ],
    };
    out['font_size'] = double.tryParse(_c['font_size']!.text.trim()) ?? 12.0;
    return out;
  }

  Future<void> _save() async {
    setState(() {
      _saving = true;
      _error = null;
    });
    try {
      await DefaulterRepository.saveDesign(_collect());
      if (mounted) Navigator.pop(context, true);
    } on DefaulterApiException catch (e) {
      if (mounted) setState(() => _error = e.message);
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  void _useStarter() {
    setState(() {
      _error = null;
      _load(widget.defaults);
    });
  }

  Widget _field(String key, String label, {String? hint, double? width}) {
    final f = TextField(
      controller: _c[key],
      decoration: InputDecoration(
          labelText: label, hintText: hint, isDense: true, border: const OutlineInputBorder()),
    );
    return width == null ? f : SizedBox(width: width, child: f);
  }

  Widget _card(String title, String? note, List<Widget> children) {
    return Card(
      margin: const EdgeInsets.only(bottom: 14),
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Text(title, style: AppTypography.h3.copyWith(fontWeight: FontWeight.bold)),
          if (note != null) ...[
            const SizedBox(height: 4),
            Text(note, style: const TextStyle(fontSize: 12.5, color: AppColors.textSecondary)),
          ],
          const SizedBox(height: 12),
          ...children,
        ]),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    Widget gap() => const SizedBox(height: 10);
    return Scaffold(
      backgroundColor: AppColors.background,
      appBar: AppBar(
        primary: Scaffold.maybeOf(context) == null,
        backgroundColor: AppColors.primary,
        foregroundColor: Colors.white,
        title: const Text('Letter template designer'),
        actions: [
          TextButton(
            onPressed: _saving ? null : _useStarter,
            child: const Text('Use starter text', style: TextStyle(color: Colors.white)),
          ),
        ],
      ),
      body: SafeArea(
        child: Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 820),
            child: ListView(
              padding: const EdgeInsets.all(18),
              children: [
                Container(
                  padding: const EdgeInsets.all(12),
                  margin: const EdgeInsets.only(bottom: 14),
                  decoration: BoxDecoration(
                      color: AppColors.primarySoft, borderRadius: BorderRadius.circular(10)),
                  child: const Text(
                    'Type the letter exactly as it should be printed (Marathi or English). Write **double stars** '
                    'around words that must be bold. These words are replaced by each student\'s details: '
                    '"Student Name", "Percentage%", "Parents Full Name", "Full Address(...)" and "Parents Mobile No.". '
                    'Replace anything in [square brackets] with your own text.',
                    style: TextStyle(fontSize: 12.5, height: 1.4),
                  ),
                ),
                _card('Header and logo', 'Shown at the top of every page. The logo is trimmed of empty margins and fitted automatically, so any PNG or JPG works.', [
                  Row(crossAxisAlignment: CrossAxisAlignment.center, children: [
                    Container(
                      width: 110,
                      height: 70,
                      alignment: Alignment.center,
                      decoration: BoxDecoration(
                          border: Border.all(color: AppColors.border),
                          borderRadius: BorderRadius.circular(8)),
                      child: _logo.isEmpty
                          ? const Text('No logo', style: TextStyle(color: AppColors.textSecondary))
                          : Image.memory(base64Decode(_logo), fit: BoxFit.contain),
                    ),
                    const SizedBox(width: 12),
                    Wrap(spacing: 8, runSpacing: 8, children: [
                      OutlinedButton.icon(
                        onPressed: _saving ? null : _pickLogo,
                        icon: const Icon(Icons.image_outlined, size: 16),
                        label: Text(_logo.isEmpty ? 'Choose logo' : 'Change logo'),
                      ),
                      if (_logo.isNotEmpty)
                        TextButton(
                          onPressed: () => setState(() => _logo = ''),
                          child: const Text('Remove'),
                        ),
                    ]),
                  ]),
                  gap(),
                  _field('header_title', 'Header line 1 (bold, e.g. the department)'),
                  gap(),
                  _field('header_subtitle', 'Header line 2 (e.g. the programme)'),
                ]),
                _card('Reference number, date and title', 'The date is printed once, on the reference line. Type only the date itself (or leave it empty for today).', [
                  Wrap(spacing: 12, runSpacing: 10, children: [
                    _field('reference_label', 'Reference label', width: 220),
                    _field('date_label', 'Date label', width: 140),
                    _field('date_text', 'Date (empty = the day you generate)', hint: 'dd-mm-yyyy', width: 260),
                  ]),
                  gap(),
                  _field('title', 'Title of the letter'),
                ]),
                _card('Address block', 'One line per row. Keep the bold labels - they are replaced by each parent\'s details.', [
                  _field('to_label', 'Line before the address (e.g. "प्रती,")'),
                  gap(),
                  TextField(
                    controller: _address,
                    minLines: 3,
                    maxLines: 6,
                    decoration: const InputDecoration(
                        labelText: 'Address lines', isDense: true, border: OutlineInputBorder()),
                  ),
                ]),
                _card('Letter text', 'Separate paragraphs with an empty line.', [
                  _field('greeting', 'Greeting (e.g. "प्रिय पालक,")'),
                  gap(),
                  TextField(
                    controller: _paragraphs,
                    minLines: 8,
                    maxLines: 20,
                    decoration: const InputDecoration(
                        labelText: 'Paragraphs', isDense: true, border: OutlineInputBorder()),
                  ),
                ]),
                _card('Signatures', 'Up to three people, printed side by side. Leave a box empty to skip it.', [
                  for (int i = 0; i < _sig.length; i++) ...[
                    Wrap(spacing: 10, runSpacing: 10, children: [
                      SizedBox(
                          width: 230,
                          child: TextField(
                              controller: _sig[i]['name'],
                              decoration: InputDecoration(
                                  labelText: 'Name ${i + 1}',
                                  isDense: true,
                                  border: const OutlineInputBorder()))),
                      SizedBox(
                          width: 190,
                          child: TextField(
                              controller: _sig[i]['role'],
                              decoration: const InputDecoration(
                                  labelText: 'Role (bold)', isDense: true, border: OutlineInputBorder()))),
                      SizedBox(
                          width: 190,
                          child: TextField(
                              controller: _sig[i]['extra'],
                              decoration: const InputDecoration(
                                  labelText: 'Extra line (e.g. Mob. No)',
                                  isDense: true,
                                  border: OutlineInputBorder()))),
                    ]),
                    gap(),
                  ],
                ]),
                _card('Fonts', 'Mangal is the standard Marathi font in Word. The size is the largest allowed; the letter is reduced automatically if needed so it always fits one page.', [
                  Wrap(spacing: 12, runSpacing: 10, children: [
                    _field('latin_font', 'English font', width: 200),
                    _field('devanagari_font', 'Marathi font', width: 200),
                    _field('font_size', 'Size (pt)', width: 110),
                  ]),
                ]),
                if (_error != null)
                  Padding(
                    padding: const EdgeInsets.only(bottom: 10),
                    child: Text(_error!,
                        style: const TextStyle(color: AppColors.error, fontWeight: FontWeight.w600)),
                  ),
                Align(
                  alignment: Alignment.centerRight,
                  child: ElevatedButton.icon(
                    style: ElevatedButton.styleFrom(
                        backgroundColor: AppColors.secondary,
                        foregroundColor: Colors.white,
                        padding: const EdgeInsets.symmetric(horizontal: 22, vertical: 14)),
                    onPressed: _saving ? null : _save,
                    icon: _saving
                        ? const SizedBox(
                            width: 16, height: 16, child: CircularProgressIndicator(strokeWidth: 2))
                        : const Icon(Icons.save_outlined),
                    label: const Text('Save template'),
                  ),
                ),
                const SizedBox(height: 30),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
