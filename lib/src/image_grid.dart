import 'dart:typed_data';

import 'package:image/image.dart' as img;

// Grid layout. 3 columns, up to 9 images per sheet, at most 3 sheets (27 images).
// Each cell is large (768px) so the combined images stay readable.
const int _cols = 3;
const int _perSheet = 9;
const int _maxSheets = 3;
const int _cell = 768;
const int _pad = 10;

/// Combines encoded [images] into up to 3 grid "contact sheets" (each a JPEG),
/// so ChatGPT fetches a few images instead of dozens — the logged-out mweb app
/// stalls rendering many separate images. The grid sizes itself to the count
/// (a short last sheet uses fewer columns/rows), and each cell is numbered.
///
/// Top-level so it can run in a background isolate via `compute`.
List<Uint8List> buildMontageSheets(List<Uint8List> images) {
  final sheets = <Uint8List>[];
  if (images.isEmpty) return sheets;
  var i = 0;
  for (var s = 0; s < _maxSheets && i < images.length; s++) {
    final end = (i + _perSheet) <= images.length
        ? i + _perSheet
        : images.length;
    sheets.add(_sheet(images.sublist(i, end), i));
    i = end;
  }
  return sheets;
}

Uint8List _sheet(List<Uint8List> group, int startIndex) {
  final cols = group.length < _cols ? group.length : _cols;
  final rows = (group.length + cols - 1) ~/ cols;
  final w = cols * _cell + (cols + 1) * _pad;
  final h = rows * _cell + (rows + 1) * _pad;

  final canvas = img.Image(width: w, height: h);
  img.fill(canvas, color: img.ColorRgb8(255, 255, 255));

  for (var k = 0; k < group.length; k++) {
    final decoded = img.decodeImage(group[k]);
    if (decoded == null) continue;
    final col = k % cols;
    final row = k ~/ cols;
    final cx = _pad + col * (_cell + _pad);
    final cy = _pad + row * (_cell + _pad);

    // Fit into the cell, preserving aspect ratio.
    final landscape = decoded.width >= decoded.height;
    final fitted = img.copyResize(
      decoded,
      width: landscape ? _cell : null,
      height: landscape ? null : _cell,
    );
    final ox = cx + ((_cell - fitted.width) ~/ 2);
    final oy = cy + ((_cell - fitted.height) ~/ 2);
    img.compositeImage(canvas, fitted, dstX: ox, dstY: oy);

    // Number the cell so the model can refer to each image.
    img.drawString(
      canvas,
      '${startIndex + k + 1}',
      font: img.arial24,
      x: cx + 6,
      y: cy + 6,
      color: img.ColorRgb8(220, 0, 0),
    );
  }
  return Uint8List.fromList(img.encodeJpg(canvas, quality: 82));
}
