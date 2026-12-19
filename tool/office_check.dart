// Quick self-check for OfficeExtract. Run:
//   dart run tool/office_check.dart <dir-with test.docx/pptx/xlsx>
import 'dart:io';
import 'package:free_gpt/src/office_extract.dart';
import 'package:free_gpt/src/image_grid.dart';
import 'package:image/image.dart' as img;

void main(List<String> args) {
  final dir = args.isNotEmpty ? args[0] : '.';

  final docx = OfficeExtract.extract(
    File('$dir/test.docx').readAsBytesSync(),
    'docx',
  );
  print('docx text: ${docx.text.replaceAll("\n", " | ")}');
  print(
    'docx images: ${docx.images.length} (${docx.images.map((i) => i.ext).toList()})',
  );
  assert(docx.text.contains('Hello from the docx'));
  assert(docx.text.contains('symbols')); // entity &amp; decoded
  assert(docx.images.length == 2);
  assert(docx.images.every((i) => i.ext == 'png' || i.ext == 'jpg'));

  final pptx = OfficeExtract.extract(
    File('$dir/test.pptx').readAsBytesSync(),
    'pptx',
  );
  print('pptx text: ${pptx.text.replaceAll("\n", " | ")}');
  print('pptx images: ${pptx.images.length}');
  assert(pptx.text.contains('Slide 1 title'));
  assert(pptx.text.contains('body of slide 2'));
  assert(pptx.images.length == 1);

  final xlsx = OfficeExtract.extract(
    File('$dir/test.xlsx').readAsBytesSync(),
    'xlsx',
  );
  print('xlsx text: ${xlsx.text.replaceAll("\n", " | ")}');
  assert(xlsx.text.contains('Header A'));
  assert(xlsx.text.contains('42')); // numeric cell value

  // --- montage grid ---
  final one = docx.images.first.bytes;
  final s2 = buildMontageSheets(List.filled(2, one));
  final s10 = buildMontageSheets(List.filled(10, one));
  final s40 = buildMontageSheets(List.filled(40, one));
  print(
    'montage sheets: 2 imgs→${s2.length}, 10→${s10.length}, 40→${s40.length}',
  );
  assert(s2.length == 1);
  assert(s10.length == 2); // 9 + 1
  assert(s40.length == 3); // capped at 3 sheets (27 images)
  for (final sheet in s10) {
    assert(img.decodeImage(sheet) != null); // each sheet is a valid image
  }

  print('\nALL ASSERTS PASSED');
}
