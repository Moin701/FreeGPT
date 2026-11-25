import 'package:flutter/material.dart';

import 'home_screen.dart';

void main() {
  runApp(const FreeGptExampleApp());
}

class FreeGptExampleApp extends StatelessWidget {
  const FreeGptExampleApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'FreeGPT',
      debugShowCheckedModeBanner: false,
      theme: ThemeData(
        useMaterial3: true,
        colorScheme: ColorScheme.fromSeed(seedColor: const Color(0xFF2F5D62)),
      ),
      home: const HomeScreen(),
    );
  }
}
