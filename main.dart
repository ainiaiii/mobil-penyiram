import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:webview_flutter/webview_flutter.dart';

const String alamatMobil = 'http://192.168.4.1';
const MethodChannel kanalNotif = MethodChannel('mobil_penyiram/notif');

void main() {
  runApp(MaterialApp(
    title: 'Mobil Penyiram',
    debugShowCheckedModeBanner: false,
    theme: ThemeData(
      colorScheme: ColorScheme.fromSeed(seedColor: const Color(0xFF0F9D8F)),
      useMaterial3: true,
    ),
    home: const HalamanUtama(),
  ));
}

class HalamanUtama extends StatefulWidget {
  const HalamanUtama({super.key});

  @override
  State<HalamanUtama> createState() => _HalamanUtamaState();
}

class _HalamanUtamaState extends State<HalamanUtama> {
  int halaman = 0; // 0 = Pantau, 1 = Remote
  Map<String, dynamic>? data; // null = mobil tidak terhubung
  bool sedangMemeriksa = false;
  bool sudahNotifKering = false;
  bool sudahNotifRisiko = false;

  late final WebViewController remote;
  bool remoteGagal = false;
  Timer? timer;

  @override
  void initState() {
    super.initState();
    remote = WebViewController()
      ..setJavaScriptMode(JavaScriptMode.unrestricted)
      ..setNavigationDelegate(NavigationDelegate(
        onWebResourceError: (error) {
          if (error.isForMainFrame == true && mounted) {
            setState(() => remoteGagal = true);
          }
        },
      ))
      ..loadRequest(Uri.parse(alamatMobil));

    mintaIzin();
    periksaMobil();
    timer = Timer.periodic(const Duration(seconds: 3), (_) => periksaMobil());
  }

  @override
  void dispose() {
    timer?.cancel();
    super.dispose();
  }

  // ================== NOTIFIKASI ==================

  Future<void> mintaIzin() async {
    try {
      await kanalNotif.invokeMethod<void>('izin');
    } on PlatformException catch (e) {
      debugPrint('Izin notifikasi gagal: $e');
    }
  }

  Future<bool> kirimNotif(int id, String judul, String isi) async {
    try {
      final berhasil = await kanalNotif.invokeMethod<bool>(
        'kirim',
        {'id': id, 'judul': judul, 'isi': isi},
      );
      return berhasil ?? false;
    } on PlatformException catch (e) {
      debugPrint('Notifikasi gagal: $e');
      return false;
    }
  }

  Future<void> tesNotifikasi() async {
    final berhasil = await kirimNotif(
      99,
      'Tes: tanah kering 25%',
      'Ini hanya contoh. Tanaman perlu disiram.',
    );
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(
      content: Text(berhasil
          ? 'Notifikasi contoh dikirim.'
          : 'Izin notifikasi mati. Aktifkan di Pengaturan HP.'),
    ));
  }

  // ================== DATA DARI MOBIL ==================

  Future<Map<String, dynamic>> ambilStatus() async {
    final client = HttpClient()..connectionTimeout = const Duration(seconds: 2);
    try {
      final request = await client.getUrl(Uri.parse('$alamatMobil/status'));
      final response = await request.close();
      final isi = await response.transform(utf8.decoder).join();
      return jsonDecode(isi) as Map<String, dynamic>;
    } finally {
      client.close(force: true);
    }
  }

  Future<void> periksaMobil() async {
    if (sedangMemeriksa) return;
    sedangMemeriksa = true;
    Map<String, dynamic>? baru;
    try {
      baru = await ambilStatus().timeout(const Duration(seconds: 5));
    } catch (_) {
      baru = null; // mobil mati atau HP belum di WiFi mobil
    }
    sedangMemeriksa = false;
    if (!mounted) return;

    setState(() => data = baru);
    if (baru == null) return;
    if (remoteGagal) muatUlangRemote();
    periksaPeringatan(baru);
  }

  /// Notifikasi dikirim sekali setiap kali kondisi berubah menjadi bahaya.
  void periksaPeringatan(Map<String, dynamic> d) {
    final tanah = d['soil'];
    if (tanah != null) {
      final kering = d['soilDry'] == true;
      if (kering && !sudahNotifKering) {
        kirimNotif(1, 'Tanah kering $tanah%',
            'Tanaman perlu disiram. Buka aplikasi untuk menjalankan mobil.');
      }
      sudahNotifKering = kering;
    }

    final risiko = d['riskAlert'] == true;
    if (risiko && !sudahNotifRisiko) {
      kirimNotif(2, 'Risiko jamur/hama tinggi',
          'Udara lembap dan hangat sudah bertahan lama. Periksa daun tanaman.');
    }
    sudahNotifRisiko = risiko;
  }

  void muatUlangRemote() {
    setState(() => remoteGagal = false);
    remote.loadRequest(Uri.parse(alamatMobil));
  }

  // ================== TAMPILAN ==================

  @override
  Widget build(BuildContext context) {
    final miring =
        MediaQuery.of(context).orientation == Orientation.landscape;
    return Scaffold(
      backgroundColor: const Color(0xFFEAF7F4),
      body: SafeArea(
        child: IndexedStack(
          index: halaman,
          children: [halamanPantau(), halamanRemote()],
        ),
      ),
      // Saat remote dimiringkan, menu disembunyikan agar remote memenuhi layar.
      bottomNavigationBar: miring && halaman == 1
          ? null
          : NavigationBar(
              height: 64,
              selectedIndex: halaman,
              onDestinationSelected: (i) => setState(() => halaman = i),
              destinations: const [
                NavigationDestination(icon: Icon(Icons.eco), label: 'Pantau'),
                NavigationDestination(
                    icon: Icon(Icons.sports_esports), label: 'Remote'),
              ],
            ),
    );
  }

  Widget halamanRemote() {
    if (!remoteGagal) return WebViewWidget(controller: remote);
    return Center(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          const Icon(Icons.wifi_off, size: 56, color: Colors.grey),
          const SizedBox(height: 12),
          const Text(
            'Mobil tidak terhubung.\n'
            'Sambungkan HP ke WiFi Mobil-Pemupuk.',
            textAlign: TextAlign.center,
          ),
          const SizedBox(height: 16),
          FilledButton(
            onPressed: muatUlangRemote,
            child: const Text('Muat Ulang'),
          ),
        ],
      ),
    );
  }

  String angka(String kunci, String satuan) {
    final nilai = data?[kunci];
    return nilai == null ? '--' : '$nilai$satuan';
  }

  Widget halamanPantau() {
    final d = data;
    final kering = d?['soilDry'] == true;

    String status;
    Color warna;
    if (d == null) {
      status = 'Mobil tidak terhubung';
      warna = Colors.blueGrey;
    } else if (d['soil'] == null) {
      status = 'Sensor tanah tidak terbaca';
      warna = Colors.blueGrey;
    } else if (kering) {
      status = 'KERING - perlu disiram';
      warna = const Color(0xFFC62828);
    } else {
      status = 'Tanah aman';
      warna = const Color(0xFF0B7F73);
    }

    return ListView(
      padding: const EdgeInsets.all(16),
      children: [
        const Text(
          'Mobil Penyiram',
          style: TextStyle(fontSize: 24, fontWeight: FontWeight.bold),
        ),
        const SizedBox(height: 16),
        Container(
          padding: const EdgeInsets.all(24),
          decoration: BoxDecoration(
            color: warna,
            borderRadius: BorderRadius.circular(20),
          ),
          child: Column(
            children: [
              const Text('Kelembapan tanah',
                  style: TextStyle(color: Colors.white, fontSize: 16)),
              Text(
                angka('soil', '%'),
                style: const TextStyle(
                    color: Colors.white,
                    fontSize: 64,
                    fontWeight: FontWeight.bold),
              ),
              Text(
                status,
                textAlign: TextAlign.center,
                style: const TextStyle(
                    color: Colors.white,
                    fontSize: 18,
                    fontWeight: FontWeight.bold),
              ),
            ],
          ),
        ),
        const SizedBox(height: 12),
        if (d == null)
          const Padding(
            padding: EdgeInsets.only(bottom: 12),
            child: Text(
              'Nyalakan mobil, lalu sambungkan HP ke WiFi Mobil-Pemupuk.',
              textAlign: TextAlign.center,
            ),
          ),
        Card(
          child: Column(
            children: [
              ListTile(
                leading: const Icon(Icons.thermostat),
                title: const Text('Suhu udara'),
                trailing: Text(angka('temp', ' °C'), style: gayaNilai),
              ),
              ListTile(
                leading: const Icon(Icons.water_drop),
                title: const Text('Kelembapan udara'),
                trailing: Text(angka('hum', ' %'), style: gayaNilai),
              ),
              ListTile(
                leading: const Icon(Icons.bug_report),
                title: const Text('Risiko jamur/hama'),
                trailing: Text(
                  d == null || d['temp'] == null
                      ? '--'
                      : d['riskAlert'] == true
                          ? 'TINGGI'
                          : 'Aman',
                  style: gayaNilai,
                ),
              ),
            ],
          ),
        ),
        const SizedBox(height: 12),
        FilledButton.icon(
          onPressed: () => setState(() => halaman = 1),
          icon: const Icon(Icons.sports_esports),
          label: const Padding(
            padding: EdgeInsets.all(12),
            child: Text('Kendalikan Mobil', style: TextStyle(fontSize: 18)),
          ),
        ),
        const SizedBox(height: 8),
        OutlinedButton.icon(
          onPressed: tesNotifikasi,
          icon: const Icon(Icons.notifications_active),
          label: const Text('Tes Notifikasi'),
        ),
      ],
    );
  }
}

const TextStyle gayaNilai =
    TextStyle(fontSize: 18, fontWeight: FontWeight.bold);
