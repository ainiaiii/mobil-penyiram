import 'package:flutter/material.dart';
import 'package:webview_flutter/webview_flutter.dart';

void main() {
  runApp(const MaterialApp(
    title: 'Mobil Penyiram',
    debugShowCheckedModeBanner: false,
    home: RemotePage(),
  ));
}

class RemotePage extends StatefulWidget {
  const RemotePage({super.key});

  @override
  State<RemotePage> createState() => _RemotePageState();
}

class _RemotePageState extends State<RemotePage> {
  final Uri alamat = Uri.parse('http://192.168.4.1');
  late final WebViewController controller;
  bool gagal = false;

  @override
  void initState() {
    super.initState();
    controller = WebViewController()
      ..setJavaScriptMode(JavaScriptMode.unrestricted)
      ..setNavigationDelegate(NavigationDelegate(
        onWebResourceError: (error) {
          if (error.isForMainFrame == true && mounted) {
            setState(() => gagal = true);
          }
        },
      ))
      ..loadRequest(alamat);
  }

  void muatUlang() {
    setState(() => gagal = false);
    controller.loadRequest(alamat);
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: const Text('Mobil Penyiram'),
        backgroundColor: Colors.green,
        foregroundColor: Colors.white,
        actions: [
          IconButton(icon: const Icon(Icons.refresh), onPressed: muatUlang),
        ],
      ),
      body: SafeArea(
        child: gagal
            ? const Center(
                child: Text(
                  'Mobil tidak terhubung.\n'
                  'Sambungkan HP ke WiFi Mobil-Pemupuk,\n'
                  'lalu tekan tombol muat ulang di atas.',
                  textAlign: TextAlign.center,
                ),
              )
            : WebViewWidget(controller: controller),
      ),
    );
  }
}
