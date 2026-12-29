import 'package:flutter/material.dart';
import 'package:mobile_scanner/mobile_scanner.dart';
import 'receive_screen.dart';
import '../i18n/i18n.dart';

/// Сканер QR-кода отправителя; после распознавания открывает приём.
class ScanScreen extends StatefulWidget {
  const ScanScreen({super.key});

  @override
  State<ScanScreen> createState() => _ScanScreenState();
}

class _ScanScreenState extends State<ScanScreen> {
  bool _done = false;

  void _onDetect(BarcodeCapture capture) {
    if (_done) return;
    for (final code in capture.barcodes) {
      final base = parseSenderUrl(code.rawValue);
      if (base == null) continue;
      _done = true;
      Navigator.pushReplacement(context, MaterialPageRoute(builder: (_) => ReceiveScreen(base: base)));
      return;
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: Text(tr('Сканировать QR-код'))),
      body: Column(children: [
        Expanded(child: MobileScanner(onDetect: _onDetect)),
        SafeArea(
          top: false,
          child: Padding(
            padding: const EdgeInsets.all(16),
            child: Text(tr('Наведите камеру на QR-код на телефоне отправителя'),
                textAlign: TextAlign.center),
          ),
        ),
      ]),
    );
  }
}
