import 'package:flutter/material.dart';

import 'features/timetable/screens/timetable_upload_screen.dart';

void main() {
  runApp(const TimetableExtractorApp());
}

class TimetableExtractorApp extends StatelessWidget {
  const TimetableExtractorApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'Timetable Extractor',
      debugShowCheckedModeBanner: false,
      theme: ThemeData(
        useMaterial3: true,
        colorScheme: ColorScheme.fromSeed(seedColor: const Color(0xFF2F5D62)),
      ),
      home: const TimetableUploadScreen(),
    );
  }
}
