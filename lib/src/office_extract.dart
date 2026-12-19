import 'dart:convert';
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:xml/xml.dart';

/// A raster image pulled out of an Office file (already a real PNG/JPEG/… — no
/// decoding needed, it's stored as-is inside the zip).
class OfficeImage {
  const OfficeImage(this.bytes, this.ext);
  final Uint8List bytes;
  final String ext;
}

/// The text and embedded images extracted from an Office document.
class OfficeContent {
  const OfficeContent(this.text, this.images);
  final String text;
  final List<OfficeImage> images;
}

/// Pulls text and embedded raster images out of a `.docx` / `.pptx` / `.xlsx`.
///
/// OOXML files are just ZIP archives of XML plus the embedded images sitting in
/// a `media/` folder, so this is pure Dart — no native libraries. Charts /
/// shapes / SmartArt (vector, not stored as images) are not captured; only
/// their text, and embedded raster photos, come through.
class OfficeExtract {
  OfficeExtract._();

  static const Set<String> _rasterExts = {
    'png',
    'jpg',
    'jpeg',
    'gif',
    'bmp',
    'webp',
  };

  /// Extracts from already-read [bytes]; [ext] is `docx`, `pptx` or `xlsx`.
  static OfficeContent extract(Uint8List bytes, String ext) {
    final archive = ZipDecoder().decodeBytes(bytes);

    final text = switch (ext) {
      'docx' => _docxText(archive),
      'pptx' => _pptxText(archive),
      'xlsx' => _xlsxText(archive),
      _ => '',
    };

    final images = <OfficeImage>[];
    for (final f in archive.files) {
      if (!f.isFile) continue;
      final name = f.name.toLowerCase();
      if (!name.contains('/media/')) continue;
      final e = name.split('.').last;
      if (!_rasterExts.contains(e)) continue; // skip emf/wmf/svg (vector)
      images.add(
        OfficeImage(
          Uint8List.fromList(f.content as List<int>),
          e == 'jpeg' ? 'jpg' : e,
        ),
      );
    }
    return OfficeContent(text.trim(), images);
  }

  static ArchiveFile? _file(Archive a, String name) {
    for (final f in a.files) {
      if (f.name == name) return f;
    }
    return null;
  }

  static String? _readXml(Archive a, String name) {
    final f = _file(a, name);
    return f == null
        ? null
        : utf8.decode(f.content as List<int>, allowMalformed: true);
  }

  // Word: one line per paragraph (<w:p>), joining its text runs (<w:t>).
  static String _docxText(Archive a) {
    final xml = _readXml(a, 'word/document.xml');
    if (xml == null) return '';
    final doc = XmlDocument.parse(xml);
    final sb = StringBuffer();
    for (final p in doc.findAllElements('p', namespace: '*')) {
      final line = p
          .findAllElements('t', namespace: '*')
          .map((t) => t.innerText)
          .join();
      if (line.trim().isNotEmpty) sb.writeln(line);
    }
    return sb.toString();
  }

  // PowerPoint: text of each slide (<a:t>), slides in numeric order.
  static String _pptxText(Archive a) {
    final slides =
        a.files
            .where(
              (f) =>
                  f.isFile &&
                  RegExp(r'ppt/slides/slide\d+\.xml$').hasMatch(f.name),
            )
            .toList()
          ..sort((x, y) => _slideNum(x.name).compareTo(_slideNum(y.name)));
    final sb = StringBuffer();
    for (final s in slides) {
      final doc = XmlDocument.parse(
        utf8.decode(s.content as List<int>, allowMalformed: true),
      );
      final txt = doc
          .findAllElements('t', namespace: '*')
          .map((t) => t.innerText)
          .join(' ');
      if (txt.trim().isNotEmpty) sb.writeln(txt.trim());
    }
    return sb.toString();
  }

  static int _slideNum(String name) =>
      int.tryParse(RegExp(r'(\d+)\.xml$').firstMatch(name)?.group(1) ?? '0') ??
      0;

  // Excel: shared strings (most cell text) plus any inline/numeric values.
  static String _xlsxText(Archive a) {
    final sb = StringBuffer();
    final shared = _readXml(a, 'xl/sharedStrings.xml');
    if (shared != null) {
      for (final t in XmlDocument.parse(
        shared,
      ).findAllElements('t', namespace: '*')) {
        final s = t.innerText.trim();
        if (s.isNotEmpty) sb.writeln(s);
      }
    }
    final sheets = a.files.where(
      (f) =>
          f.isFile && RegExp(r'xl/worksheets/sheet\d+\.xml$').hasMatch(f.name),
    );
    for (final sh in sheets) {
      final doc = XmlDocument.parse(
        utf8.decode(sh.content as List<int>, allowMalformed: true),
      );
      for (final c in doc.findAllElements('c', namespace: '*')) {
        if (c.getAttribute('t') == 's') continue;
        final v = c
            .findElements('v', namespace: '*')
            .map((e) => e.innerText)
            .join();
        if (v.trim().isNotEmpty) sb.writeln(v.trim());
      }
    }
    return sb.toString();
  }
}
