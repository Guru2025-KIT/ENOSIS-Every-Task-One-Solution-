import 'dart:convert';

import 'package:flutter/material.dart';

import '../../../../core/theme/app_colors.dart';

/// Draws a letter the server described (header + blocks) like a sheet of paper.
class LetterPaper extends StatelessWidget {
  final Map<String, dynamic> letter;
  const LetterPaper({super.key, required this.letter});

  static const TextStyle _base =
      TextStyle(fontSize: 12.5, height: 1.45, color: Colors.black87);

  List<Map<String, dynamic>> _list(dynamic v) =>
      (v is List ? v : const []).map((e) => Map<String, dynamic>.from(e as Map)).toList();

  TextAlign _align(String? a) {
    switch (a) {
      case 'center':
        return TextAlign.center;
      case 'right':
        return TextAlign.right;
      case 'justify':
        return TextAlign.justify;
      default:
        return TextAlign.left;
    }
  }

  Widget _paragraph(Map<String, dynamic> p) {
    final runs = _list(p['runs']);
    final images = (p['images'] is List) ? (p['images'] as List) : const [];
    final children = <Widget>[];
    for (final img in images) {
      try {
        children.add(Padding(
          padding: const EdgeInsets.only(bottom: 4),
          child: Align(
            alignment: Alignment.centerLeft,
            child: Image.memory(base64Decode(img.toString()), height: 56, fit: BoxFit.contain),
          ),
        ));
      } catch (_) {}
    }
    if (runs.isEmpty) {
      if (children.isEmpty) children.add(const SizedBox(height: 8));
    } else {
      children.add(Text.rich(
        TextSpan(
          style: _base,
          children: [
            for (final r in runs)
              TextSpan(
                text: (r['text'] ?? '').toString(),
                style: TextStyle(
                    fontSize: (r['size'] as num?)?.toDouble(),
                    fontWeight: r['bold'] == true ? FontWeight.bold : FontWeight.normal),
              ),
          ],
        ),
        textAlign: _align(p['align']?.toString()),
      ));
    }
    return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: children);
  }

  Widget _block(Map<String, dynamic> b) {
    if (b['type'] == 'table') {
      final rows = (b['rows'] is List) ? (b['rows'] as List) : const [];
      return Padding(
        padding: const EdgeInsets.symmetric(vertical: 6),
        child: Column(children: [
          for (final row in rows)
            Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
              for (final cell in (row as List))
                Expanded(
                  child: Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 4),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        for (final p in (cell as List))
                          _paragraph(Map<String, dynamic>.from(p as Map)),
                      ],
                    ),
                  ),
                ),
            ]),
        ]),
      );
    }
    return Padding(padding: const EdgeInsets.symmetric(vertical: 2), child: _paragraph(b));
  }

  @override
  Widget build(BuildContext context) {
    final header = _list(letter['header']);
    final blocks = _list(letter['blocks']);
    return Container(
      width: double.infinity,
      constraints: const BoxConstraints(maxWidth: 620),
      padding: const EdgeInsets.fromLTRB(26, 22, 26, 26),
      decoration: BoxDecoration(
        color: Colors.white,
        border: Border.all(color: AppColors.border),
        boxShadow: const [BoxShadow(color: Color(0x14000000), blurRadius: 6, offset: Offset(0, 2))],
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          for (final b in header) _block(b),
          if (header.isNotEmpty) const Divider(color: Colors.black87, thickness: 1.2, height: 18),
          for (final b in blocks) _block(b),
        ],
      ),
    );
  }
}
