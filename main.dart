import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:webview_flutter/webview_flutter.dart';

const String alamatMobil = 'http://192.168.4.1';
// Harus sama dengan SOIL_CLOUD_URL di include/soil_monitor_config.h
const String alamatInternet = 'https://ntfy.sh/mobil-penyiram-dde1aa2f5691';
// Data internet yang lebih lama dari ini dianggap tidak berlaku
const Duration batasDataLama = Duration(minutes: 30);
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
  Map<String, dynamic>? mobil; // null = tidak di WiFi mobil
  Map<String, dynamic>? tanahInternet; // data terakhir dari alat tanah
  DateTime? waktuTanah;
  bool internetAktif = false;
  bool sedangMemeriksaInternet = false;
  bool sedangMemeriksa = false;
  bool sudahNotifKering = false;
  bool sudahNotifRisiko = false;

  late final WebViewController remote;
  bool remoteGagal = false;
  Timer? timerMobil;
  Timer? timerInternet;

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
    periksaInternet();
    timerMobil =
        Timer.periodic(const Duration(seconds: 3), (_) => periksaMobil());
    timerInternet =
        Timer.periodic(const Duration(seconds: 30), (_) => periksaInternet());
  }

  @override
  void dispose() {
    timerMobil?.cancel();
    timerInternet?.cancel();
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

  // ================== AMBIL DATA ==================

  Future<String> ambilTeks(String alamat) async {
    final client = HttpClient()..connectionTimeout = const Duration(seconds: 12);
    try {
      final request = await client.getUrl(Uri.parse(alamat));
      final response = await request.close();
      final isi = await response.transform(utf8.decoder).join();
      if (response.statusCode != 200) {
        throw HttpException('HTTP ${response.statusCode}');
      }
      return isi;
    } finally {
      client.close(force: true);
    }
  }

  Future<void> periksaMobil() async {
    if (sedangMemeriksa) return;
    sedangMemeriksa = true;
    Map<String, dynamic>? baru;
    try {
      final isi = await ambilTeks('$alamatMobil/status')
          .timeout(const Duration(seconds: 5));
      baru = jsonDecode(isi) as Map<String, dynamic>;
    } catch (_) {
      baru = null; // wajar: HP sedang tidak memakai WiFi mobil
    }
    sedangMemeriksa = false;
    if (!mounted) return;

    setState(() => mobil = baru);
    if (baru != null && remoteGagal) muatUlangRemote();
    periksaPeringatan();
  }

  /// Membaca kiriman terakhir alat tanah lewat internet.
  Future<void> periksaInternet() async {
    if (sedangMemeriksaInternet) return;
    sedangMemeriksaInternet = true;
    bool aktif = false;
    Map<String, dynamic>? tanah;
    DateTime? waktu;
    try {
      final isi = await ambilTeks('$alamatInternet/json?poll=1&since=12h')
          .timeout(const Duration(seconds: 25));
      aktif = true;
      for (final baris in const LineSplitter().convert(isi)) {
        try {
          final pesan = jsonDecode(baris) as Map<String, dynamic>;
          if (pesan['event'] != 'message') continue;
          final nilai =
              jsonDecode(pesan['message'] as String) as Map<String, dynamic>;
          if (nilai['soil'] is! num) continue;
          tanah = nilai;
          waktu = DateTime.fromMillisecondsSinceEpoch(
              (pesan['time'] as int) * 1000);
        } catch (_) {
          continue; // bukan kiriman alat tanah
        }
      }
    } catch (e) {
      debugPrint('Internet gagal: $e');
    }
    sedangMemeriksaInternet = false;
    if (!mounted) return;

    setState(() {
      internetAktif = aktif;
      if (tanah != null) {
        tanahInternet = tanah;
        waktuTanah = waktu;
      }
    });
    periksaPeringatan();
  }

  bool get dataInternetBaru {
    final waktu = waktuTanah;
    return waktu != null && DateTime.now().difference(waktu) < batasDataLama;
  }

  /// Kelembapan tanah: utamakan alat tanah lewat internet, lalu dari mobil.
  num? get persenTanah => dataInternetBaru
      ? tanahInternet!['soil'] as num
      : mobil?['soil'] as num?;

  bool get tanahKering => dataInternetBaru
      ? tanahInternet!['dry'] == true
      : mobil?['soilDry'] == true;

  /// Notifikasi dikirim sekali setiap kali kondisi berubah menjadi bahaya.
  void periksaPeringatan() {
    final persen = persenTanah;
    if (persen != null) {
      final kering = tanahKering;
      if (kering && !sudahNotifKering) {
        kirimNotif(1, 'Tanah kering $persen%',
            'Tanaman perlu disiram. Sambungkan ke WiFi mobil untuk menyiram.');
      }
      sudahNotifKering = kering;
    }

    final m = mobil;
    if (m == null) return;
    final risiko = m['riskAlert'] == true;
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
            'Untuk menyiram, sambungkan HP\n'
            'ke WiFi Mobil-Pemupuk.',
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
    final nilai = mobil?[kunci];
    return nilai == null ? '--' : '$nilai$satuan';
  }

  String keteranganWaktu() {
    final waktu = waktuTanah;
    if (waktu == null) return 'Belum ada kiriman dari alat tanah';
    final menit = DateTime.now().difference(waktu).inMinutes;
    if (menit < 1) return 'Data tanah: baru saja';
    if (menit < 60) return 'Data tanah: $menit menit lalu';
    return 'Data tanah: ${menit ~/ 60} jam lalu';
  }

  Widget halamanPantau() {
    final m = mobil;
    final persen = persenTanah;

    String status;
    Color warna;
    if (persen == null) {
      status = internetAktif || m != null
          ? 'Belum ada data dari alat tanah'
          : 'Tidak ada internet';
      warna = Colors.blueGrey;
    } else if (tanahKering) {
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
                persen == null ? '--' : '$persen%',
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
        Card(
          child: Column(
            children: [
              ListTile(
                leading: const Icon(Icons.public),
                title: const Text('Internet'),
                subtitle: Text(keteranganWaktu()),
                trailing: Text(internetAktif ? 'Terhubung' : 'Terputus'),
              ),
              ListTile(
                leading: const Icon(Icons.directions_car),
                title: const Text('Mobil'),
                subtitle: const Text('Hanya perlu saat menyiram'),
                trailing: Text(m != null ? 'Terhubung' : 'Tidak terhubung'),
              ),
            ],
          ),
        ),
        const SizedBox(height: 12),
        if (m != null)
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
                  m['temp'] == null
                      ? '--'
                      : m['riskAlert'] == true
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
