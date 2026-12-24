import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:pdf/pdf.dart' as pdf;
import 'package:pdf/widgets.dart' as pw;
import 'package:webview_flutter/webview_flutter.dart';

// Alamat mobil lewat WiFi "Mobil-Pemupuk". Alamat lewat WiFi rumah diumumkan
// mobil ke alamatInternet (lihat announceTask di src/main.cpp).
const String alamatMobilAP = 'http://192.168.4.1';
// Harus sama dengan SOIL_CLOUD_URL di include/soil_monitor_config.h
const String alamatInternet = 'https://ntfy.sh/mobil-penyiram-dde1aa2f5691';
// Data internet yang lebih lama dari ini dianggap tidak berlaku
const Duration batasDataLama = Duration(minutes: 30);
const MethodChannel kanalNotif = MethodChannel('mobil_penyiram/notif');
// Kode wilayah desa/kelurahan (adm4) untuk prakiraan cuaca BMKG
const String kodeWilayahBmkg = '35.12.06.2007'; // Desa Duwet, Kec. Panarukan, Kab. Situbondo
const String alamatBmkg =
    'https://api.bmkg.go.id/publik/prakiraan-cuaca?adm4=$kodeWilayahBmkg';

// Warna BU TANI
const Color warnaHijau = Color(0xFF0F9D8F);
const Color warnaHijauTua = Color(0xFF0A4F49);
const Color warnaMerah = Color(0xFFE5484D);
const Color warnaKuning = Color(0xFFE08A00);
const Color warnaBiru = Color(0xFF1C8EE0);
const Color warnaAbu = Color(0xFF78909C);
const Color warnaLatar = Color(0xFFF2F6F5);
const Color warnaTeks2 = Color(0xFF5F6F6D);

void main() {
  runApp(MaterialApp(
    title: 'BU TANI',
    debugShowCheckedModeBanner: false,
    theme: ThemeData(
      colorScheme: ColorScheme.fromSeed(seedColor: warnaHijau),
      useMaterial3: true,
      scaffoldBackgroundColor: warnaLatar,
      snackBarTheme: const SnackBarThemeData(behavior: SnackBarBehavior.floating),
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
  Map<String, dynamic>? mobil; // null = mobil tidak terjangkau
  String alamatMobil = alamatMobilAP; // alamat yang sedang dipakai
  String? alamatRumah; // alamat mobil di WiFi rumah, dari internet
  List<TitikTanah> riwayat = []; // kiriman alat tanah 12 jam terakhir
  Map<String, dynamic>? tanahInternet; // data terakhir dari alat tanah
  DateTime? waktuTanah;
  bool internetAktif = false;
  bool sedangMemeriksaInternet = false;
  bool sedangMemeriksa = false;
  bool sudahNotifKering = false;
  bool sudahNotifBaterai = false;

  // Laporan air & baterai: langsung dari mobil, atau kiriman mobil lewat internet
  Map<String, dynamic>? laporanMobil;
  DateTime? waktuLaporanMobil;
  Map<String, dynamic>? laporanInternet;
  DateTime? waktuLaporanInternet;

  late final WebViewController remote;
  bool remoteGagal = false;

  // Mode Contoh: data tiruan untuk presentasi, tanpa alat dan tanpa mobil
  bool modeContoh = false;
  double persenContoh = 55;

  Timer? timerMobil;
  Timer? timerInternet;
  Timer? timerCuaca;

  // Prakiraan cuaca BMKG
  List<CuacaJam> cuaca = [];
  String? lokasiCuaca;
  bool cuacaGagal = false;

  @override
  void initState() {
    super.initState();
    remote = WebViewController()
      ..setJavaScriptMode(JavaScriptMode.unrestricted)
      ..setNavigationDelegate(NavigationDelegate(
        onWebResourceError: (error) {
          if (error.isForMainFrame == true && mounted && !modeContoh) {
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
    ambilCuaca();
    timerCuaca =
        Timer.periodic(const Duration(minutes: 30), (_) => ambilCuaca());
  }

  @override
  void dispose() {
    timerMobil?.cancel();
    timerInternet?.cancel();
    timerCuaca?.cancel();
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

  /// Mencari mobil: alamat terakhir yang berhasil dulu, lalu WiFi rumah / WiFi mobil.
  Future<void> periksaMobil() async {
    if (sedangMemeriksa) return;
    sedangMemeriksa = true;
    final calon = <String>[alamatMobil];
    final rumah = alamatRumah;
    if (rumah != null && !calon.contains(rumah)) calon.add(rumah);
    if (!calon.contains(alamatMobilAP)) calon.add(alamatMobilAP);

    Map<String, dynamic>? baru;
    String alamatBaru = alamatMobil;
    for (final alamat in calon) {
      try {
        final isi = await ambilTeks('$alamat/status')
            .timeout(const Duration(seconds: 3));
        baru = jsonDecode(isi) as Map<String, dynamic>;
        alamatBaru = alamat;
        break;
      } catch (_) {
        // wajar: HP tidak di jaringan yang sama dengan mobil
      }
    }
    sedangMemeriksa = false;
    if (!mounted) return;

    final pindah = baru != null && alamatBaru != alamatMobil;
    setState(() {
      mobil = baru;
      alamatMobil = alamatBaru;
    });
    if (baru != null) ambilLaporanMobil();
    if (baru != null && (remoteGagal || pindah) && !modeContoh) muatUlangRemote();
    periksaPeringatan();
  }

  /// Laporan lengkap (7 hari) dari mobil, paling sering tiap 20 detik.
  Future<void> ambilLaporanMobil() async {
    final terakhir = waktuLaporanMobil;
    if (terakhir != null &&
        DateTime.now().difference(terakhir) < const Duration(seconds: 20)) {
      return;
    }
    waktuLaporanMobil = DateTime.now();
    try {
      final isi = await ambilTeks('$alamatMobil/laporan')
          .timeout(const Duration(seconds: 4));
      final data = jsonDecode(isi) as Map<String, dynamic>;
      if (!mounted) return;
      setState(() => laporanMobil = data);
    } catch (_) {
      // mobil lama tanpa /laporan, atau koneksi putus
    }
  }

  /// Prakiraan cuaca 3 hari (per 3 jam) dari BMKG.
  Future<void> ambilCuaca() async {
    try {
      final isi =
          await ambilTeks(alamatBmkg).timeout(const Duration(seconds: 25));
      final data = jsonDecode(isi) as Map<String, dynamic>;
      final lokasi = data['lokasi'] as Map<String, dynamic>?;
      final hasil = <CuacaJam>[];
      for (final wilayah in data['data'] as List) {
        for (final hari in (wilayah as Map)['cuaca'] as List) {
          for (final j in hari as List) {
            final waktu = DateTime.tryParse(
                ((j as Map)['local_datetime'] as String).replaceFirst(' ', 'T'));
            if (waktu == null) continue;
            hasil.add(CuacaJam(
              waktu,
              (j['t'] as num?)?.round() ?? 0,
              (j['hu'] as num?)?.round() ?? 0,
              (j['weather_desc'] as String?) ?? '-',
            ));
          }
        }
        break; // cukup satu wilayah
      }
      hasil.sort((a, b) => a.waktu.compareTo(b.waktu));
      if (!mounted || hasil.isEmpty) return;
      setState(() {
        cuaca = hasil;
        lokasiCuaca = lokasi == null
            ? null
            : '${lokasi['desa']}, ${lokasi['kecamatan']}';
        cuacaGagal = false;
      });
    } catch (e) {
      debugPrint('Cuaca gagal: $e');
      if (mounted) setState(() => cuacaGagal = true);
    }
  }

  /// Membaca kiriman terakhir alat tanah lewat internet.
  Future<void> periksaInternet() async {
    if (sedangMemeriksaInternet) return;
    sedangMemeriksaInternet = true;
    bool aktif = false;
    Map<String, dynamic>? tanah;
    DateTime? waktu;
    final titik = <TitikTanah>[];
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
          if (nilai['carIp'] is String) {
            alamatRumah = 'http://${nilai['carIp']}';
            if (nilai.containsKey('air7')) {
              laporanInternet = nilai;
              waktuLaporanInternet = DateTime.fromMillisecondsSinceEpoch(
                  (pesan['time'] as int) * 1000);
            }
            continue;
          }
          if (nilai['soil'] is! num) continue;
          tanah = nilai;
          waktu = DateTime.fromMillisecondsSinceEpoch(
              (pesan['time'] as int) * 1000);
          titik.add(TitikTanah(waktu, (nilai['soil'] as num).round()));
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
      if (aktif) riwayat = titik;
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
  num? get persenTanah {
    if (modeContoh) return persenContoh.round();
    if (dataInternetBaru) return tanahInternet!['soil'] as num;
    return mobil?['soil'] as num?;
  }

  bool get tanahKering {
    if (modeContoh) return persenContoh.round() < 30;
    if (dataInternetBaru) return tanahInternet!['dry'] == true;
    return mobil?['soilDry'] == true;
  }

  void ubahModeContoh(bool aktif) {
    setState(() {
      modeContoh = aktif;
      persenContoh = 55;
      sudahNotifKering = false;
    });
    muatUlangRemote();
    periksaPeringatan();
  }

  /// Notifikasi dikirim sekali setiap kali kondisi berubah menjadi bahaya.
  void periksaPeringatan() {
    final persen = persenTanah;
    if (persen != null) {
      final kering = tanahKering;
      // Data internet sudah dinotifikasi oleh layanan latar belakang (MainActivity.kt)
      final dariLayanan = !modeContoh && dataInternetBaru;
      if (kering && !sudahNotifKering && !dariLayanan) {
        kirimNotif(1, '${modeContoh ? '[Contoh] ' : ''}Tanah kering $persen%',
            'Tanaman perlu disiram. Sambungkan ke WiFi mobil untuk menyiram.');
      }
      sudahNotifKering = kering;
    }

    // Baterai lemah: dari mobil langsung (data internet dinotifikasi layanan latar belakang)
    final bat = mobil?['bat'];
    if (!modeContoh && bat is num) {
      final lemah = mobil?['batLow'] == true;
      if (lemah && !sudahNotifBaterai) {
        kirimNotif(2, 'Baterai mobil lemah $bat%',
            'Segera isi ulang baterai mobil penyiram.');
      }
      sudahNotifBaterai = lemah;
    }
  }

  void muatUlangRemote() {
    setState(() => remoteGagal = false);
    if (modeContoh) {
      remote.loadHtmlString(remoteContoh);
    } else {
      remote.loadRequest(Uri.parse(alamatMobil));
    }
  }

  // ================== TAMPILAN ==================

  static const List<BoxShadow> bayangan = [
    BoxShadow(color: Color(0x12000000), blurRadius: 18, offset: Offset(0, 6)),
  ];

  @override
  Widget build(BuildContext context) {
    final miring =
        MediaQuery.of(context).orientation == Orientation.landscape;
    return AnnotatedRegion<SystemUiOverlayStyle>(
      value: SystemUiOverlayStyle.light,
      child: Scaffold(
        backgroundColor: warnaLatar,
        body: IndexedStack(
          index: halaman,
          children: [halamanPantau(), SafeArea(child: halamanRemote())],
        ),
        // Saat remote dimiringkan, menu disembunyikan agar remote memenuhi layar.
        bottomNavigationBar: miring && halaman == 1
            ? null
            : NavigationBar(
                height: 66,
                backgroundColor: Colors.white,
                surfaceTintColor: Colors.white,
                indicatorColor: const Color(0xFFD3F1EB),
                selectedIndex: halaman,
                onDestinationSelected: (i) => setState(() => halaman = i),
                destinations: const [
                  NavigationDestination(
                      icon: Icon(Icons.eco_outlined),
                      selectedIcon: Icon(Icons.eco, color: warnaHijau),
                      label: 'Pantau'),
                  NavigationDestination(
                      icon: Icon(Icons.sports_esports_outlined),
                      selectedIcon:
                          Icon(Icons.sports_esports, color: warnaHijau),
                      label: 'Remote'),
                ],
              ),
      ),
    );
  }

  Widget halamanRemote() {
    if (!remoteGagal) return WebViewWidget(controller: remote);
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Container(
              width: 88,
              height: 88,
              decoration: const BoxDecoration(
                  color: Color(0xFFE0F2EF), shape: BoxShape.circle),
              child: const Icon(Icons.wifi_off, size: 44, color: warnaHijau),
            ),
            const SizedBox(height: 16),
            const Text('Mobil tidak terjangkau',
                style: TextStyle(fontSize: 18, fontWeight: FontWeight.w800)),
            const SizedBox(height: 6),
            const Text(
              'Sambungkan HP ke WiFi rumah yang sama dengan mobil,\n'
              'atau ke WiFi "Mobil-Pemupuk".',
              textAlign: TextAlign.center,
              style: TextStyle(color: warnaTeks2),
            ),
            const SizedBox(height: 18),
            FilledButton.icon(
              onPressed: muatUlangRemote,
              icon: const Icon(Icons.refresh),
              label: const Text('Coba lagi'),
            ),
          ],
        ),
      ),
    );
  }

  String keteranganWaktu() {
    final waktu = waktuTanah;
    if (waktu == null) return 'Belum ada kiriman';
    final menit = DateTime.now().difference(waktu).inMinutes;
    if (menit < 1) return 'Baru saja';
    if (menit < 60) return '$menit menit lalu';
    return '${menit ~/ 60} jam lalu';
  }

  /// Tarik layar ke bawah untuk mengambil data terbaru.
  Future<void> segarkan() async {
    waktuLaporanMobil = null;
    await Future.wait([periksaInternet(), ambilCuaca(), periksaMobil()]);
  }

  Widget halamanPantau() {
    return RefreshIndicator(
      color: warnaHijau,
      onRefresh: segarkan,
      child: ListView(
        padding: EdgeInsets.zero,
        physics: const AlwaysScrollableScrollPhysics(),
        children: [
          kepala(),
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 16, 16, 28),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                if (modeContoh) kartuModeContoh(),
                kartuKesimpulan(),
                const SizedBox(height: 14),
                aksiCepat(),
                kartuGrafik(),
                kartuCuaca(),
                kartuLaporan(),
                kartuRiwayat(),
                kartuKoneksi(),
                const SizedBox(height: 20),
                const Text(
                  'BU TANI  \u2022  sensor tanah, mobil penyiram & cuaca BMKG',
                  textAlign: TextAlign.center,
                  style: TextStyle(fontSize: 11, color: warnaTeks2),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  // ---------- kepala halaman ----------

  Widget kepala() {
    final persen = persenTanah;
    final kini = DateTime.now();
    final salam = kini.hour < 11
        ? 'Selamat pagi'
        : kini.hour < 15
            ? 'Selamat siang'
            : kini.hour < 18
                ? 'Selamat sore'
                : 'Selamat malam';

    String status;
    List<Color> warna;
    if (persen == null) {
      status = internetAktif || mobil != null ? 'Menunggu data' : 'Tidak ada internet';
      warna = const [Color(0xFF90A4AE), Color(0xFF546E7A)];
    } else if (tanahKering) {
      status = 'Tanah kering';
      warna = const [Color(0xFFFF6B6B), Color(0xFFC62842)];
    } else {
      status = 'Tanah aman';
      warna = const [Color(0xFF1CC6A8), Color(0xFF0A6F66)];
    }

    return Container(
      padding: EdgeInsets.fromLTRB(
          20, MediaQuery.of(context).padding.top + 12, 8, 26),
      decoration: BoxDecoration(
        gradient: LinearGradient(
          colors: warna,
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
        ),
        borderRadius: const BorderRadius.vertical(bottom: Radius.circular(34)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Container(
                width: 48,
                height: 48,
                alignment: Alignment.center,
                decoration: const BoxDecoration(
                  color: Colors.white,
                  shape: BoxShape.circle,
                  boxShadow: [
                    BoxShadow(color: Color(0x33000000), blurRadius: 10)
                  ],
                ),
                child: const Text('\u{1F469}\u200D\u{1F33E}',
                    style: TextStyle(fontSize: 27)),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text('$salam,',
                        style: const TextStyle(
                            color: Colors.white70, fontSize: 13)),
                    const Text('BU TANI',
                        style: TextStyle(
                            color: Colors.white,
                            fontSize: 22,
                            letterSpacing: 1,
                            fontWeight: FontWeight.w900)),
                  ],
                ),
              ),
              menuAtas(),
            ],
          ),
          const SizedBox(height: 20),
          Row(
            children: [
              SizedBox(
                width: 132,
                height: 132,
                child: CustomPaint(
                  painter: CincinTanah((persen ?? 0) / 100),
                  child: Center(
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Text(
                          persen == null ? '--' : '$persen',
                          style: const TextStyle(
                              color: Colors.white,
                              fontSize: 42,
                              height: 1,
                              fontWeight: FontWeight.w900),
                        ),
                        const Text('% lembap',
                            style: TextStyle(
                                color: Colors.white70, fontSize: 12)),
                      ],
                    ),
                  ),
                ),
              ),
              const SizedBox(width: 18),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    const Text('Kelembapan tanah',
                        style: TextStyle(color: Colors.white70, fontSize: 13)),
                    const SizedBox(height: 2),
                    Text(status,
                        style: const TextStyle(
                            color: Colors.white,
                            fontSize: 24,
                            fontWeight: FontWeight.w900)),
                    const SizedBox(height: 10),
                    pil(Icons.schedule,
                        modeContoh ? 'Data contoh' : keteranganWaktu()),
                    const SizedBox(height: 8),
                    Text(tanggalPanjang(kini),
                        style: const TextStyle(
                            color: Colors.white70, fontSize: 12)),
                  ],
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }

  Widget pil(IconData ikon, String teks) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
      decoration: BoxDecoration(
        color: Colors.white.withValues(alpha: 0.2),
        borderRadius: BorderRadius.circular(20),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(ikon, size: 14, color: Colors.white),
          const SizedBox(width: 5),
          Flexible(
            child: Text(teks,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(color: Colors.white, fontSize: 12)),
          ),
        ],
      ),
    );
  }

  Widget menuAtas() {
    return PopupMenuButton<String>(
      icon: const Icon(Icons.more_vert, color: Colors.white),
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
      onSelected: (pilihan) {
        if (pilihan == 'contoh') ubahModeContoh(!modeContoh);
        if (pilihan == 'segar') segarkan();
        if (pilihan == 'tes') tesNotifikasi();
        if (pilihan == 'teks') bagikanLaporan();
      },
      itemBuilder: (_) => [
        CheckedPopupMenuItem<String>(
            value: 'contoh',
            checked: modeContoh,
            child: const Text('Mode Contoh')),
        const PopupMenuItem<String>(
            value: 'segar', child: Text('Muat ulang data')),
        const PopupMenuItem<String>(
            value: 'tes', child: Text('Tes notifikasi')),
        const PopupMenuItem<String>(
            value: 'teks', child: Text('Kirim ringkasan teks')),
      ],
    );
  }

  Widget kartuModeContoh() {
    return Container(
      margin: const EdgeInsets.only(bottom: 14),
      padding: const EdgeInsets.fromLTRB(14, 10, 8, 4),
      decoration: BoxDecoration(
        color: const Color(0xFFFFF4DB),
        borderRadius: BorderRadius.circular(20),
        border: Border.all(color: const Color(0xFFFFD27A)),
      ),
      child: Column(
        children: [
          Row(
            children: [
              const Icon(Icons.science, color: Color(0xFFB7791F)),
              const SizedBox(width: 8),
              const Expanded(
                child: Text('Mode Contoh: data tiruan untuk presentasi',
                    style: TextStyle(
                        fontWeight: FontWeight.w700, color: Color(0xFF8A5A00))),
              ),
              TextButton(
                onPressed: () => ubahModeContoh(false),
                child: const Text('Matikan'),
              ),
            ],
          ),
          Row(
            children: [
              const Text('Kering', style: TextStyle(fontSize: 12)),
              Expanded(
                child: Slider(
                  value: persenContoh,
                  max: 100,
                  onChanged: (v) => setState(() => persenContoh = v),
                  onChangeEnd: (_) => periksaPeringatan(),
                ),
              ),
              const Text('Basah', style: TextStyle(fontSize: 12)),
              const SizedBox(width: 8),
            ],
          ),
        ],
      ),
    );
  }

  // ---------- kesimpulan: perlu disiram hari ini? ----------

  /// Hujan pertama dalam prakiraan (cuaca sekarang + 24 jam ke depan).
  CuacaJam? hujanBerikut() {
    final (sekarang, berikut) = cuacaSekarang();
    for (final c in [if (sekarang != null) sekarang, ...berikut]) {
      if (c.hujan) return c;
    }
    return null;
  }

  /// Menggabungkan kelembapan tanah dengan prakiraan cuaca BMKG.
  Kesimpulan kesimpulan() {
    final persen = persenTanah;
    final (sekarang, berikut) = cuacaSekarang();
    final semua = [if (sekarang != null) sekarang, ...berikut];
    final kini = DateTime.now();
    final hujan = hujanBerikut();
    final hujanSegera = hujan != null &&
        hujan.waktu.difference(kini) <= const Duration(hours: 6);
    final hujanHariIni = hujan != null && samaHari(hujan.waktu, kini);
    final panas = semua.take(4).any((c) => c.suhu >= 32);
    final tanpaCuaca =
        semua.isEmpty ? ' Prakiraan cuaca belum tersedia.' : '';

    if (persen == null) {
      return const Kesimpulan(
        'Belum bisa ditentukan',
        'Belum ada data kelembapan tanah. Pastikan alat tanah menyala dan '
            'tersambung ke WiFi rumah.',
        warnaAbu,
        Icons.help_outline,
      );
    }
    if (persen < 30) {
      if (hujan != null && hujanSegera) {
        return Kesimpulan(
          'Tunggu hujan dulu',
          'Tanah kering ($persen%), tetapi BMKG memperkirakan '
              '${hujan.keterangan.toLowerCase()} sekitar pukul '
              '${duaAngka(hujan.waktu.hour)}:00. Siram bila hujan tidak turun.',
          warnaKuning,
          Icons.umbrella,
        );
      }
      return Kesimpulan(
        'Ya, siram sekarang',
        'Tanah kering ($persen%) dan tidak ada hujan dalam 6 jam ke depan.'
            '$tanpaCuaca',
        warnaMerah,
        Icons.water_drop,
      );
    }
    if (persen < 50) {
      if (hujanHariIni) {
        return Kesimpulan(
          'Tidak perlu',
          'Tanah cukup lembap ($persen%) dan hujan diperkirakan turun hari ini.',
          warnaHijau,
          Icons.check_circle,
        );
      }
      if (panas) {
        return Kesimpulan(
          'Siram sore nanti',
          'Tanah mulai kering ($persen%) dan cuaca panas. Siram sore hari '
              'agar air tidak cepat menguap.',
          warnaKuning,
          Icons.wb_twilight,
        );
      }
      return Kesimpulan(
        'Belum perlu',
        'Tanah cukup lembap ($persen%). Periksa lagi sore nanti.$tanpaCuaca',
        warnaHijau,
        Icons.check_circle,
      );
    }
    return Kesimpulan(
      'Tidak perlu disiram',
      'Tanah masih basah ($persen%). Menyiram terlalu banyak bisa membuat '
          'akar busuk.',
      warnaHijau,
      Icons.check_circle,
    );
  }

  Widget kartuKesimpulan() {
    final k = kesimpulan();
    final persen = persenTanah;
    final (sekarang, _) = cuacaSekarang();
    final hujan = hujanBerikut();
    String teksHujan;
    if (sekarang == null) {
      teksHujan = '--';
    } else if (hujan == null) {
      teksHujan = 'Tidak ada';
    } else {
      final besok = !samaHari(hujan.waktu, DateTime.now());
      teksHujan = '${besok ? 'Besok ' : ''}${duaAngka(hujan.waktu.hour)}:00';
    }

    return Container(
      padding: const EdgeInsets.all(18),
      decoration: BoxDecoration(
        color: Colors.white,
        borderRadius: BorderRadius.circular(26),
        border: Border.all(color: k.warna.withValues(alpha: 0.4), width: 1.5),
        boxShadow: bayangan,
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Container(
                width: 56,
                height: 56,
                decoration: BoxDecoration(
                  gradient: LinearGradient(
                    colors: [k.warna.withValues(alpha: 0.75), k.warna],
                    begin: Alignment.topLeft,
                    end: Alignment.bottomRight,
                  ),
                  borderRadius: BorderRadius.circular(18),
                ),
                child: Icon(k.ikon, color: Colors.white, size: 30),
              ),
              const SizedBox(width: 14),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    const Text('Perlu disiram hari ini?',
                        style: TextStyle(
                            fontSize: 13,
                            color: warnaTeks2,
                            fontWeight: FontWeight.w600)),
                    const SizedBox(height: 2),
                    Text(k.jawaban,
                        style: TextStyle(
                            fontSize: 22,
                            fontWeight: FontWeight.w900,
                            color: k.warna)),
                  ],
                ),
              ),
            ],
          ),
          const SizedBox(height: 12),
          Text(k.alasan,
              style: const TextStyle(
                  fontSize: 14, height: 1.35, color: Color(0xFF33413F))),
          const SizedBox(height: 14),
          Row(
            children: [
              faktor('\u{1F331}', 'Tanah', persen == null ? '--' : '$persen%'),
              const SizedBox(width: 8),
              faktor(hujan == null ? '\u2600\uFE0F' : '\u{1F327}\uFE0F',
                  'Hujan', teksHujan),
              const SizedBox(width: 8),
              faktor('\u{1F321}\uFE0F', 'Suhu',
                  sekarang == null ? '--' : '${sekarang.suhu}\u00B0C'),
            ],
          ),
        ],
      ),
    );
  }

  Widget faktor(String emoji, String label, String nilai) {
    return Expanded(
      child: Container(
        padding: const EdgeInsets.symmetric(vertical: 10, horizontal: 6),
        decoration: BoxDecoration(
          color: warnaLatar,
          borderRadius: BorderRadius.circular(16),
        ),
        child: Column(
          children: [
            Text(emoji, style: const TextStyle(fontSize: 20)),
            const SizedBox(height: 2),
            Text(label,
                style: const TextStyle(fontSize: 11, color: warnaTeks2)),
            Text(nilai,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(
                    fontSize: 13, fontWeight: FontWeight.w800)),
          ],
        ),
      ),
    );
  }

  // ---------- tombol utama ----------

  Widget aksiCepat() {
    return Row(
      children: [
        Expanded(
          child: tombolBesar(
            ikon: Icons.sports_esports,
            judul: 'Kendalikan',
            sub: 'Remote mobil',
            warna: const [Color(0xFF1CC6A8), Color(0xFF0A6F66)],
            onTap: () => setState(() => halaman = 1),
          ),
        ),
        const SizedBox(width: 12),
        Expanded(
          child: tombolBesar(
            ikon: Icons.picture_as_pdf,
            judul: 'Laporan PDF',
            sub: 'Kirim ke dosen',
            warna: const [Color(0xFFFF8A65), Color(0xFFE5484D)],
            onTap: pilihLaporan,
          ),
        ),
      ],
    );
  }

  Widget tombolBesar({
    required IconData ikon,
    required String judul,
    required String sub,
    required List<Color> warna,
    required VoidCallback onTap,
  }) {
    return Material(
      color: Colors.transparent,
      child: Ink(
        decoration: BoxDecoration(
          gradient: LinearGradient(
            colors: warna,
            begin: Alignment.topLeft,
            end: Alignment.bottomRight,
          ),
          borderRadius: BorderRadius.circular(22),
          boxShadow: [
            BoxShadow(
                color: warna.last.withValues(alpha: 0.35),
                blurRadius: 14,
                offset: const Offset(0, 6)),
          ],
        ),
        child: InkWell(
          borderRadius: BorderRadius.circular(22),
          onTap: onTap,
          child: Padding(
            padding: const EdgeInsets.all(16),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Container(
                  padding: const EdgeInsets.all(8),
                  decoration: BoxDecoration(
                    color: Colors.white.withValues(alpha: 0.22),
                    borderRadius: BorderRadius.circular(12),
                  ),
                  child: Icon(ikon, color: Colors.white),
                ),
                const SizedBox(height: 12),
                Text(judul,
                    style: const TextStyle(
                        color: Colors.white,
                        fontSize: 16,
                        fontWeight: FontWeight.w800)),
                Text(sub,
                    style:
                        const TextStyle(color: Colors.white70, fontSize: 12)),
              ],
            ),
          ),
        ),
      ),
    );
  }

  // ---------- kartu ----------

  Widget kartu({
    required IconData ikon,
    required Color warna,
    required String judul,
    String? sub,
    Widget? kanan,
    required Widget isi,
  }) {
    return Container(
      margin: const EdgeInsets.only(top: 14),
      padding: const EdgeInsets.fromLTRB(16, 16, 16, 16),
      decoration: BoxDecoration(
        color: Colors.white,
        borderRadius: BorderRadius.circular(24),
        boxShadow: bayangan,
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Container(
                width: 38,
                height: 38,
                decoration: BoxDecoration(
                  color: warna.withValues(alpha: 0.12),
                  borderRadius: BorderRadius.circular(12),
                ),
                child: Icon(ikon, color: warna, size: 21),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(judul,
                        style: const TextStyle(
                            fontSize: 16, fontWeight: FontWeight.w800)),
                    if (sub != null)
                      Text(sub,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(
                              fontSize: 12, color: warnaTeks2)),
                  ],
                ),
              ),
              if (kanan != null) kanan,
            ],
          ),
          const SizedBox(height: 14),
          isi,
        ],
      ),
    );
  }

  Widget label(String teks, Color warna) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 4),
      decoration: BoxDecoration(
        color: warna.withValues(alpha: 0.12),
        borderRadius: BorderRadius.circular(20),
      ),
      child: Text(teks,
          style: TextStyle(
              fontSize: 11, fontWeight: FontWeight.w800, color: warna)),
    );
  }

  /// Data tiruan Mode Contoh: tanah mengering, disiram, lalu mengering lagi.
  List<TitikTanah> riwayatContoh() {
    final sekarang = DateTime.now();
    final hasil = <TitikTanah>[];
    for (int i = 0; i <= 72; i++) {
      final waktu = sekarang.subtract(Duration(minutes: (72 - i) * 10));
      double nilai;
      if (i < 46) {
        nilai = 78 - 52 * i / 45; // mengering dari 78% ke 26%
      } else {
        nilai = 84 + (persenContoh - 84) * (i - 46) / 26; // disiram lalu turun
      }
      nilai += math.sin(i * 1.7) * 1.5; // sedikit naik-turun seperti sensor asli
      if (i == 72) nilai = persenContoh;
      hasil.add(TitikTanah(waktu, nilai.round().clamp(0, 100).toInt()));
    }
    return hasil;
  }

  Widget kartuGrafik() {
    final data = modeContoh ? riwayatContoh() : riwayat;
    final cukup = data.length >= 2;
    final nilai = data.map((t) => t.persen);
    return kartu(
      ikon: Icons.show_chart,
      warna: warnaHijau,
      judul: 'Grafik kelembapan',
      sub: '12 jam terakhir',
      kanan: cukup
          ? label('${nilai.reduce(math.min)}\u2013${nilai.reduce(math.max)}%',
              warnaHijau)
          : null,
      isi: SizedBox(
        height: 170,
        child: cukup
            ? CustomPaint(size: Size.infinite, painter: GrafikTanah(data))
            : const Center(
                child: Text(
                  'Belum cukup data.\nAlat tanah mengirim data setiap 10 menit.',
                  textAlign: TextAlign.center,
                  style: TextStyle(color: warnaTeks2),
                ),
              ),
      ),
    );
  }

  // ---------- cuaca ----------

  static List<CuacaJam> cuacaContoh() {
    final mulai = DateTime.now();
    final jam0 = DateTime(
        mulai.year, mulai.month, mulai.day, mulai.hour - mulai.hour % 3);
    const urutan = [
      (31, 62, 'Cerah Berawan'),
      (32, 58, 'Cerah Berawan'),
      (30, 70, 'Berawan'),
      (27, 85, 'Hujan Ringan'),
      (26, 89, 'Hujan Ringan'),
      (25, 90, 'Berawan'),
      (24, 92, 'Berawan'),
      (26, 84, 'Cerah'),
      (29, 70, 'Cerah'),
    ];
    return [
      for (int i = 0; i < urutan.length; i++)
        CuacaJam(jam0.add(Duration(hours: 3 * i)), urutan[i].$1, urutan[i].$2,
            urutan[i].$3),
    ];
  }

  /// Cuaca saat ini dan beberapa jam berikutnya.
  (CuacaJam?, List<CuacaJam>) cuacaSekarang() {
    final data = modeContoh ? cuacaContoh() : cuaca;
    if (data.isEmpty) return (null, const []);
    final kini = DateTime.now();
    int i = data.lastIndexWhere((c) => !c.waktu.isAfter(kini));
    if (i < 0) i = 0;
    return (data[i], data.skip(i + 1).take(8).toList());
  }

  /// Saran penyiraman dari prakiraan 24 jam ke depan.
  (String, Color) saranSiram(List<CuacaJam> berikut) {
    final hujan = berikut.where((c) => c.hujan).toList();
    if (hujan.isNotEmpty) {
      final h = hujan.first;
      final jam = '${duaAngka(h.waktu.hour)}:00';
      final hari = samaHari(h.waktu, DateTime.now()) ? 'hari ini' : 'besok';
      return (
        'Diperkirakan ${h.keterangan.toLowerCase()} $hari sekitar pukul $jam. '
            'Penyiraman bisa dikurangi atau ditunda.',
        warnaBiru
      );
    }
    final panas = berikut.any((c) => c.suhu >= 32);
    if (panas) {
      return (
        'Cuaca panas, tanah cepat kering. Siram pagi dan sore.',
        const Color(0xFFD97706)
      );
    }
    return (
      'Tidak ada hujan dalam 24 jam. Siram sesuai kelembapan tanah.',
      warnaHijau
    );
  }

  Widget kartuCuaca() {
    final (sekarang, berikut) = cuacaSekarang();
    return kartu(
      ikon: Icons.wb_cloudy,
      warna: warnaBiru,
      judul: 'Cuaca',
      sub: modeContoh
          ? 'Data contoh, bukan dari BMKG'
          : (lokasiCuaca ?? 'Prakiraan BMKG'),
      kanan: label('BMKG', warnaBiru),
      isi: sekarang == null
          ? Text(
              cuacaGagal
                  ? 'Gagal mengambil cuaca. Periksa internet.'
                  : 'Mengambil prakiraan cuaca...',
              style: const TextStyle(color: warnaTeks2),
            )
          : Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Container(
                  padding: const EdgeInsets.all(14),
                  decoration: BoxDecoration(
                    gradient: const LinearGradient(
                      colors: [Color(0xFF56B4FF), Color(0xFF2B6FD8)],
                      begin: Alignment.topLeft,
                      end: Alignment.bottomRight,
                    ),
                    borderRadius: BorderRadius.circular(20),
                  ),
                  child: Row(
                    children: [
                      Text(sekarang.emoji, style: const TextStyle(fontSize: 46)),
                      const SizedBox(width: 12),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text('${sekarang.suhu}\u00B0C',
                                style: const TextStyle(
                                    color: Colors.white,
                                    fontSize: 32,
                                    height: 1.1,
                                    fontWeight: FontWeight.w900)),
                            Text(sekarang.keterangan,
                                style: const TextStyle(
                                    color: Colors.white,
                                    fontWeight: FontWeight.w600)),
                          ],
                        ),
                      ),
                      Column(
                        crossAxisAlignment: CrossAxisAlignment.end,
                        children: [
                          const Icon(Icons.water_drop_outlined,
                              color: Colors.white70, size: 18),
                          Text('${sekarang.kelembapan}%',
                              style: const TextStyle(
                                  color: Colors.white,
                                  fontWeight: FontWeight.w800)),
                          const Text('udara',
                              style: TextStyle(
                                  color: Colors.white70, fontSize: 11)),
                        ],
                      ),
                    ],
                  ),
                ),
                if (berikut.isNotEmpty) ...[
                  const SizedBox(height: 12),
                  SizedBox(
                    height: 84,
                    child: ListView(
                      scrollDirection: Axis.horizontal,
                      children: [
                        for (final c in berikut)
                          Container(
                            width: 60,
                            margin: const EdgeInsets.only(right: 8),
                            padding: const EdgeInsets.symmetric(vertical: 8),
                            decoration: BoxDecoration(
                              color: c.hujan
                                  ? const Color(0xFFE1EEFC)
                                  : warnaLatar,
                              borderRadius: BorderRadius.circular(16),
                            ),
                            child: Column(
                              mainAxisAlignment: MainAxisAlignment.spaceBetween,
                              children: [
                                Text('${duaAngka(c.waktu.hour)}:00',
                                    style: const TextStyle(
                                        fontSize: 11, color: warnaTeks2)),
                                Text(c.emoji,
                                    style: const TextStyle(fontSize: 21)),
                                Text('${c.suhu}\u00B0',
                                    style: const TextStyle(
                                        fontSize: 13,
                                        fontWeight: FontWeight.w800)),
                              ],
                            ),
                          ),
                      ],
                    ),
                  ),
                ],
                const SizedBox(height: 12),
                Builder(builder: (_) {
                  final (teks, warna) = saranSiram(berikut);
                  return Container(
                    width: double.infinity,
                    padding: const EdgeInsets.all(12),
                    decoration: BoxDecoration(
                      color: warna.withValues(alpha: 0.1),
                      borderRadius: BorderRadius.circular(14),
                    ),
                    child: Row(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Icon(Icons.tips_and_updates, color: warna, size: 20),
                        const SizedBox(width: 8),
                        Expanded(
                          child: Text(teks,
                              style: TextStyle(
                                  color: warna, fontWeight: FontWeight.w600)),
                        ),
                      ],
                    ),
                  );
                }),
              ],
            ),
    );
  }

  // ---------- pemakaian air ----------

  Map<String, dynamic> get laporanContoh {
    final kini = DateTime.now();
    const liter = [2.4, 0.0, 3.1, 2.8, 4.0, 2.95, 3.25];
    final air7 = <Map<String, dynamic>>[];
    for (int i = 0; i < 7; i++) {
      final d = DateTime(kini.year, kini.month, kini.day - (6 - i));
      air7.add({'t': '${duaAngka(d.month)}-${duaAngka(d.day)}', 'l': liter[i]});
    }
    return {'airHariIni': 3.25, 'airTotal': 18.6, 'debit': 1500, 'air7': air7};
  }

  /// Laporan terbaru: contoh, langsung dari mobil, atau dari internet.
  (Map<String, dynamic>?, String) get laporanAktif {
    if (modeContoh) return (laporanContoh, 'Data contoh, bukan dari mobil');
    final st = mobil;
    if (st != null) {
      // air hari ini dari /status (selalu terbaru), 7 hari & sesi dari /laporan
      final gabung = <String, dynamic>{...?laporanMobil, ...st};
      return (gabung, 'Langsung dari mobil');
    }
    final net = laporanInternet;
    final waktu = waktuLaporanInternet;
    if (net != null && waktu != null) {
      final menit = DateTime.now().difference(waktu).inMinutes;
      final kapan = menit < 1
          ? 'baru saja'
          : menit < 60
              ? '$menit menit lalu'
              : '${menit ~/ 60} jam lalu';
      return (net, 'Dari internet, $kapan');
    }
    return (null, 'Belum ada laporan. Nyalakan mobil di WiFi rumah.');
  }

  /// Pemakaian air per hari: [("12-24", liter), ...]
  List<(String, double)> airTujuhHari(Map<String, dynamic>? data) {
    final hari = <(String, double)>[];
    final air7 = data?['air7'];
    if (air7 is List) {
      for (final h in air7) {
        if (h is Map && h['t'] is String && h['l'] is num) {
          hari.add((h['t'] as String, (h['l'] as num).toDouble()));
        }
      }
    }
    return hari;
  }

  Widget kartuLaporan() {
    final (data, sumber) = laporanAktif;
    final bat = data?['bat'];
    final batV = data?['batV'];
    final lemah = data?['batLow'] == true;
    final airHariIni = data?['airHariIni'];
    final airTotal = data?['airTotal'];
    final hari = airTujuhHari(data);

    return kartu(
      ikon: Icons.water_drop,
      warna: warnaBiru,
      judul: 'Pemakaian air',
      sub: sumber,
      isi: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (bat is num) ...[
            Row(
              children: [
                Icon(lemah ? Icons.battery_alert : Icons.battery_std,
                    color: lemah ? warnaMerah : warnaHijau),
                const SizedBox(width: 6),
                const Text('Baterai'),
                const Spacer(),
                Text(
                  '$bat%${batV is num ? '  (${batV.toStringAsFixed(1)} V)' : ''}',
                  style: TextStyle(
                      fontWeight: FontWeight.bold,
                      color: lemah ? warnaMerah : Colors.black87),
                ),
              ],
            ),
            const SizedBox(height: 6),
            ClipRRect(
              borderRadius: BorderRadius.circular(6),
              child: LinearProgressIndicator(
                value: bat / 100,
                minHeight: 10,
                color: lemah ? warnaMerah : warnaHijau,
                backgroundColor: const Color(0x220F9D8F),
              ),
            ),
            if (lemah)
              const Padding(
                padding: EdgeInsets.only(top: 4),
                child: Text('Baterai lemah, segera isi ulang!',
                    style: TextStyle(
                        color: warnaMerah, fontWeight: FontWeight.bold)),
              ),
            const SizedBox(height: 12),
          ],
          Row(
            children: [
              Expanded(
                child: angkaAir('Hari ini',
                    airHariIni is num ? airHariIni.toDouble() : null),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: angkaAir(
                    'Total', airTotal is num ? airTotal.toDouble() : null),
              ),
            ],
          ),
          if (hari.isNotEmpty) ...[
            const SizedBox(height: 16),
            const Text('7 hari terakhir (liter)',
                style: TextStyle(fontSize: 12, color: warnaTeks2)),
            const SizedBox(height: 8),
            SizedBox(
              height: 140,
              child: CustomPaint(size: Size.infinite, painter: GrafikAir(hari)),
            ),
          ],
        ],
      ),
    );
  }

  Widget angkaAir(String judul, double? liter) {
    return Container(
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: const Color(0xFFEAF4FD),
        borderRadius: BorderRadius.circular(16),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(judul, style: const TextStyle(fontSize: 12, color: warnaTeks2)),
          const SizedBox(height: 2),
          Text(liter == null ? '--' : '${liter.toStringAsFixed(2)} L',
              style: const TextStyle(
                  fontSize: 22,
                  fontWeight: FontWeight.w900,
                  color: Color(0xFF1565C0))),
        ],
      ),
    );
  }

  // ---------- riwayat penyiraman ----------

  List<SesiSiram> sesiContoh() {
    final h = DateTime.now();
    DateTime pada(int mundurHari, int jam, int menit) =>
        DateTime(h.year, h.month, h.day - mundurHari, jam, menit);
    return [
      SesiSiram(pada(0, 6, 30), 130, 3.25),
      SesiSiram(pada(1, 16, 40), 58, 1.45),
      SesiSiram(pada(1, 6, 25), 60, 1.50),
      SesiSiram(pada(2, 16, 35), 96, 2.40),
      SesiSiram(pada(2, 6, 20), 64, 1.60),
      SesiSiram(pada(3, 6, 15), 112, 2.80),
      SesiSiram(pada(4, 6, 40), 124, 3.10),
    ];
  }

  /// Sesi siram dari mobil (terbaru dulu): w = waktu mulai, d = detik, l = liter.
  List<SesiSiram> daftarSesi() {
    if (modeContoh) return sesiContoh();
    final data = laporanAktif.$1?['sesi'];
    if (data is! List) return const [];
    final hasil = <SesiSiram>[];
    for (final s in data) {
      if (s is! Map) continue;
      final w = s['w'];
      final d = s['d'];
      final l = s['l'];
      if (d is! num || l is! num) continue;
      hasil.add(SesiSiram(
        w is num && w > 1600000000
            ? DateTime.fromMillisecondsSinceEpoch(w.toInt() * 1000)
            : null,
        d.toInt(),
        l.toDouble(),
      ));
    }
    return hasil;
  }

  Widget kartuRiwayat() {
    final sesi = daftarSesi();
    final total = sesi.fold<double>(0, (a, s) => a + s.liter);
    const ungu = Color(0xFF7C5CFF);
    return kartu(
      ikon: Icons.history,
      warna: ungu,
      judul: 'Riwayat penyiraman',
      sub: sesi.isEmpty
          ? 'Dicatat otomatis oleh mobil'
          : '${sesi.length} sesi terakhir \u2022 ${total.toStringAsFixed(2)} L',
      isi: sesi.isEmpty
          ? const Text(
              'Belum ada penyiraman tercatat.\nSetiap pompa menyala lalu mati, '
              'mobil mencatat jam, lama dan jumlah air.',
              style: TextStyle(color: warnaTeks2, fontSize: 13),
            )
          : Column(
              children: [
                for (int i = 0; i < sesi.length; i++) ...[
                  if (i > 0)
                    const Divider(height: 18, color: Color(0xFFE8EEED)),
                  barisSesi(sesi[i], ungu),
                ],
              ],
            ),
    );
  }

  Widget barisSesi(SesiSiram s, Color warna) {
    final w = s.mulai;
    return Row(
      children: [
        Container(
          width: 42,
          height: 42,
          decoration: BoxDecoration(
            color: warna.withValues(alpha: 0.12),
            borderRadius: BorderRadius.circular(14),
          ),
          child: Icon(Icons.water_drop, color: warna, size: 22),
        ),
        const SizedBox(width: 12),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(w == null ? 'Waktu tidak diketahui' : namaHariSingkat(w),
                  style: const TextStyle(
                      fontSize: 14, fontWeight: FontWeight.w700)),
              Text(
                '${w == null ? '' : 'Pukul ${jamMenit(w)}  \u2022  '}'
                '${lamaSiram(s.detik)}',
                style: const TextStyle(fontSize: 12, color: warnaTeks2),
              ),
            ],
          ),
        ),
        Text('${s.liter.toStringAsFixed(2)} L',
            style: const TextStyle(
                fontSize: 16,
                fontWeight: FontWeight.w900,
                color: Color(0xFF1565C0))),
      ],
    );
  }

  // ---------- status perangkat ----------

  Widget kartuKoneksi() {
    return kartu(
      ikon: Icons.hub,
      warna: warnaHijau,
      judul: 'Status perangkat',
      isi: Column(
        children: [
          barisStatus(
            Icons.sensors,
            'Alat tanah',
            modeContoh
                ? 'Contoh'
                : waktuTanah == null
                    ? 'Belum ada data'
                    : keteranganWaktu(),
            modeContoh || dataInternetBaru,
          ),
          barisStatus(Icons.public, 'Internet',
              internetAktif ? 'Terhubung' : 'Terputus', internetAktif),
          barisStatus(
            Icons.directions_car,
            'Mobil penyiram',
            modeContoh
                ? 'Contoh'
                : mobil == null
                    ? 'Tidak terjangkau'
                    : alamatMobil == alamatMobilAP
                        ? 'Lewat WiFi mobil'
                        : 'Lewat WiFi rumah',
            modeContoh || mobil != null,
          ),
        ],
      ),
    );
  }

  Widget barisStatus(IconData ikon, String nama, String ket, bool aktif) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 6),
      child: Row(
        children: [
          Icon(ikon, color: warnaTeks2, size: 20),
          const SizedBox(width: 10),
          Expanded(
            child: Text(nama,
                style: const TextStyle(fontWeight: FontWeight.w600)),
          ),
          Text(ket, style: const TextStyle(fontSize: 12, color: warnaTeks2)),
          const SizedBox(width: 8),
          Container(
            width: 10,
            height: 10,
            decoration: BoxDecoration(
              color: aktif ? const Color(0xFF22C55E) : warnaMerah,
              shape: BoxShape.circle,
            ),
          ),
        ],
      ),
    );
  }

  // ================== LAPORAN ==================

  String duaAngka(int n) => n.toString().padLeft(2, '0');
  String jamMenit(DateTime w) => '${duaAngka(w.hour)}:${duaAngka(w.minute)}';
  bool samaHari(DateTime a, DateTime b) =>
      a.year == b.year && a.month == b.month && a.day == b.day;

  static const List<String> namaHari = [
    'Senin', 'Selasa', 'Rabu', 'Kamis', 'Jumat', 'Sabtu', 'Minggu'
  ];
  static const List<String> namaBulan = [
    'Januari', 'Februari', 'Maret', 'April', 'Mei', 'Juni', 'Juli',
    'Agustus', 'September', 'Oktober', 'November', 'Desember'
  ];

  String tanggalPanjang(DateTime w) =>
      '${namaHari[w.weekday - 1]}, ${w.day} ${namaBulan[w.month - 1]} ${w.year}';

  String namaHariSingkat(DateTime w) {
    final kini = DateTime.now();
    if (samaHari(w, kini)) return 'Hari ini';
    if (samaHari(w, DateTime(kini.year, kini.month, kini.day - 1))) {
      return 'Kemarin';
    }
    return '${namaHari[w.weekday - 1]}, ${w.day} ${namaBulan[w.month - 1].substring(0, 3)}';
  }

  String lamaSiram(int detik) => detik < 60
      ? '$detik detik'
      : '${detik ~/ 60} menit${detik % 60 == 0 ? '' : ' ${detik % 60} detik'}';

  String tanggalDariKode(String t) {
    final bagian = t.split('-'); // "12-24" -> "24/12"
    return bagian.length == 2 ? '${bagian[1]}/${bagian[0]}' : t;
  }

  /// Ringkasan laporan dalam bentuk teks untuk dikirim ke dosen.
  String teksLaporan() {
    final w = DateTime.now();
    final b = StringBuffer();
    b.writeln('*LAPORAN BU TANI*');
    b.writeln('Sistem pemantau tanah & mobil penyiram');
    b.writeln('Waktu: ${tanggalPanjang(w)}, pukul ${jamMenit(w)}');
    if (modeContoh) b.writeln('(DATA CONTOH, bukan hasil sensor)');
    b.writeln();

    final k = kesimpulan();
    b.writeln('*Perlu disiram hari ini?* ${k.jawaban}');
    b.writeln(k.alasan);
    b.writeln();

    b.writeln('*Kelembapan tanah*');
    final persen = persenTanah;
    if (persen == null) {
      b.writeln('- Belum ada data dari alat tanah');
    } else {
      b.writeln('- Sekarang: $persen% (${tanahKering ? 'KERING, perlu disiram' : 'aman'})');
    }
    final data = modeContoh ? riwayatContoh() : riwayat;
    if (data.length >= 2) {
      final nilai = data.map((t) => t.persen);
      b.writeln('- 12 jam terakhir: terendah ${nilai.reduce(math.min)}%, '
          'tertinggi ${nilai.reduce(math.max)}% (${data.length} data)');
    }
    b.writeln('- Batas kering: di bawah 30%');
    b.writeln();

    final (lap, sumber) = laporanAktif;
    b.writeln('*Pemakaian air*');
    if (lap == null) {
      b.writeln('- Belum ada laporan dari mobil');
    } else {
      final hariIni = lap['airHariIni'];
      final total = lap['airTotal'];
      if (hariIni is num) b.writeln('- Hari ini: ${hariIni.toStringAsFixed(2)} liter');
      if (total is num) b.writeln('- Total: ${total.toStringAsFixed(2)} liter');
      final hari = airTujuhHari(lap);
      if (hari.isNotEmpty) {
        b.writeln('- 7 hari terakhir:');
        for (final (t, l) in hari) {
          b.writeln('   ${tanggalDariKode(t)} : ${l.toStringAsFixed(2)} L');
        }
      }
      b.writeln('- Sumber: $sumber');
    }
    b.writeln();

    final sesi = daftarSesi();
    if (sesi.isNotEmpty) {
      b.writeln('*Riwayat penyiraman*');
      for (final s in sesi) {
        final m = s.mulai;
        b.writeln('- ${m == null ? 'Waktu tidak diketahui' : '${namaHariSingkat(m)} ${jamMenit(m)}'}'
            ': ${lamaSiram(s.detik)}, ${s.liter.toStringAsFixed(2)} L');
      }
      b.writeln();
    }

    final (sekarang, berikut) = cuacaSekarang();
    if (sekarang != null) {
      b.writeln('*Cuaca (BMKG${lokasiCuaca == null ? '' : ', $lokasiCuaca'})*');
      b.writeln('- Sekarang: ${sekarang.keterangan}, ${sekarang.suhu} C, '
          'kelembapan udara ${sekarang.kelembapan}%');
      b.writeln('- Saran: ${saranSiram(berikut).$1}');
      b.writeln();
    }
    b.writeln('*Koneksi*');
    b.writeln('- Internet: ${internetAktif ? 'terhubung' : 'terputus'}');
    b.writeln('- Mobil: ${mobil == null ? 'tidak terhubung' : alamatMobil == alamatMobilAP ? 'WiFi mobil' : 'WiFi rumah'}');
    return b.toString();
  }

  Future<void> bagikanLaporan() async {
    try {
      await kanalNotif.invokeMethod<void>('bagikan', {'teks': teksLaporan()});
    } on PlatformException catch (e) {
      debugPrint('Bagikan gagal: $e');
    }
  }

  /// Pilihan laporan untuk dosen: kirim PDF, lihat PDF, atau teks singkat.
  void pilihLaporan() {
    showModalBottomSheet<void>(
      context: context,
      showDragHandle: true,
      backgroundColor: Colors.white,
      shape: const RoundedRectangleBorder(
          borderRadius: BorderRadius.vertical(top: Radius.circular(28))),
      builder: (ctx) {
        Widget pilihan(IconData ikon, Color warna, String judul, String sub,
            VoidCallback aksi) {
          return Padding(
            padding: const EdgeInsets.only(bottom: 10),
            child: ListTile(
              onTap: () {
                Navigator.pop(ctx);
                aksi();
              },
              tileColor: warnaLatar,
              shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(18)),
              leading: Container(
                width: 44,
                height: 44,
                decoration: BoxDecoration(
                  color: warna.withValues(alpha: 0.14),
                  borderRadius: BorderRadius.circular(14),
                ),
                child: Icon(ikon, color: warna),
              ),
              title: Text(judul,
                  style: const TextStyle(fontWeight: FontWeight.w800)),
              subtitle: Text(sub),
              trailing: const Icon(Icons.chevron_right),
            ),
          );
        }

        return SafeArea(
          child: Padding(
            padding: const EdgeInsets.fromLTRB(16, 0, 16, 12),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                const Text('Laporan untuk dosen',
                    style:
                        TextStyle(fontSize: 20, fontWeight: FontWeight.w900)),
                const SizedBox(height: 4),
                const Text(
                  'Berisi kesimpulan siram, grafik tanah, cuaca BMKG, '
                  'pemakaian air dan riwayat penyiraman.',
                  style: TextStyle(color: warnaTeks2),
                ),
                const SizedBox(height: 16),
                pilihan(Icons.send, warnaMerah, 'Kirim PDF',
                    'Lewat WhatsApp, email, Google Drive...',
                    () => laporanPdf('bagikanBerkas')),
                pilihan(Icons.picture_as_pdf, warnaHijau, 'Lihat PDF',
                    'Buka dengan aplikasi pembaca PDF',
                    () => laporanPdf('bukaBerkas')),
                pilihan(Icons.short_text, warnaBiru, 'Kirim ringkasan teks',
                    'Pesan singkat tanpa lampiran', bagikanLaporan),
              ],
            ),
          ),
        );
      },
    );
  }

  /// Membuat berkas PDF lalu membuka atau membagikannya.
  Future<void> laporanPdf(String aksi) async {
    final pesan = ScaffoldMessenger.of(context);
    pesan.showSnackBar(const SnackBar(
      content: Text('Membuat laporan PDF...'),
      duration: Duration(seconds: 2),
    ));
    try {
      final isi = await buatPdf();
      final folder = await kanalNotif.invokeMethod<String>('folderCache');
      if (folder == null) throw Exception('folder cache tidak ada');
      // hapus laporan lama agar memori HP tidak penuh
      try {
        for (final f in Directory(folder).listSync()) {
          if (f is File && f.path.contains('Laporan_BU_TANI_')) f.deleteSync();
        }
      } catch (_) {}
      final w = DateTime.now();
      final berkas = File('$folder/Laporan_BU_TANI_${w.year}'
          '${duaAngka(w.month)}${duaAngka(w.day)}_'
          '${duaAngka(w.hour)}${duaAngka(w.minute)}.pdf');
      await berkas.writeAsBytes(isi, flush: true);
      final berhasil =
          await kanalNotif.invokeMethod<bool>(aksi, {'path': berkas.path});
      if (berhasil != true && mounted) {
        pesan.showSnackBar(SnackBar(
          content: Text(aksi == 'bukaBerkas'
              ? 'Tidak ada aplikasi pembaca PDF. Pakai "Kirim PDF".'
              : 'PDF gagal dibagikan.'),
        ));
      }
    } catch (e) {
      debugPrint('PDF gagal: $e');
      if (mounted) {
        pesan.showSnackBar(
            const SnackBar(content: Text('Gagal membuat laporan PDF.')));
      }
    }
  }

  /// Laporan lengkap BU TANI dalam bentuk PDF (A4).
  Future<Uint8List> buatPdf() async {
    final kini = DateTime.now();
    const pHijau = pdf.PdfColor.fromInt(0xFF0F9D8F);
    const pHijauTua = pdf.PdfColor.fromInt(0xFF0A4F49);
    const pHijauMuda = pdf.PdfColor.fromInt(0xFFE3F4F1);
    const pBiru = pdf.PdfColor.fromInt(0xFF1C8EE0);
    const pBiruMuda = pdf.PdfColor.fromInt(0xFFB9DBF6);
    const pMerah = pdf.PdfColor.fromInt(0xFFE5484D);
    const pAbu = pdf.PdfColor.fromInt(0xFF5F6F6D);
    const pGaris = pdf.PdfColor.fromInt(0xFFDDE5E4);
    const putih = pdf.PdfColors.white;

    pdf.PdfColor muda(pdf.PdfColor c) => pdf.PdfColor(
        c.red + (1 - c.red) * 0.88,
        c.green + (1 - c.green) * 0.88,
        c.blue + (1 - c.blue) * 0.88);

    pw.Widget t(String s,
        {double size = 10, bool tebal = false, pdf.PdfColor? warna}) {
      return pw.Text(s,
          style: pw.TextStyle(
              fontSize: size,
              fontWeight: tebal ? pw.FontWeight.bold : pw.FontWeight.normal,
              color: warna ?? pdf.PdfColors.black));
    }

    pw.Widget judul(String s) => pw.Container(
          margin: const pw.EdgeInsets.only(top: 16, bottom: 8),
          padding: const pw.EdgeInsets.only(left: 8),
          decoration: pw.BoxDecoration(
              border: pw.Border(left: pw.BorderSide(color: pHijau, width: 3))),
          child: t(s, size: 13, tebal: true, warna: pHijauTua),
        );

    pw.Widget kotakAngka(
        String nama, String nilai, String ket, pdf.PdfColor warna) {
      return pw.Expanded(
        child: pw.Container(
          margin: const pw.EdgeInsets.symmetric(horizontal: 3),
          padding: const pw.EdgeInsets.all(10),
          decoration: pw.BoxDecoration(
              color: muda(warna), borderRadius: pw.BorderRadius.circular(8)),
          child: pw.Column(
            crossAxisAlignment: pw.CrossAxisAlignment.start,
            children: [
              t(nama, size: 8, warna: pAbu),
              pw.SizedBox(height: 3),
              t(nilai, size: 16, tebal: true, warna: warna),
              t(ket, size: 8, warna: pAbu),
            ],
          ),
        ),
      );
    }

    pw.Widget tabel(List<String> kepala, List<List<String>> baris,
        List<double> lebar) {
      return pw.Table(
        border: pw.TableBorder.all(color: pGaris, width: 0.5),
        columnWidths: {
          for (int i = 0; i < lebar.length; i++) i: pw.FlexColumnWidth(lebar[i])
        },
        children: [
          pw.TableRow(
            decoration: const pw.BoxDecoration(color: pHijau),
            children: [
              for (final k in kepala)
                pw.Padding(
                    padding: const pw.EdgeInsets.all(5),
                    child: t(k, size: 9, tebal: true, warna: putih)),
            ],
          ),
          for (int i = 0; i < baris.length; i++)
            pw.TableRow(
              decoration: pw.BoxDecoration(
                  color: i.isOdd ? pHijauMuda : putih),
              children: [
                for (final s in baris[i])
                  pw.Padding(
                      padding: const pw.EdgeInsets.all(5),
                      child: t(s, size: 9)),
              ],
            ),
        ],
      );
    }

    // ---- data ----
    final persen = persenTanah;
    final k = kesimpulan();
    final pK = pdf.PdfColor.fromInt(k.warna.toARGB32());
    final dataTanah = modeContoh ? riwayatContoh() : riwayat;
    final (lap, sumberLap) = laporanAktif;
    final hari = airTujuhHari(lap);
    final sesi = daftarSesi();
    final (sekarang, berikut) = cuacaSekarang();
    final airHariIni = lap?['airHariIni'];
    final airTotal = lap?['airTotal'];
    final debit = lap?['debit'];

    // ---- grafik kelembapan ----
    pw.Widget grafikTanah() {
      const w = 440.0, h = 120.0;
      final awal = dataTanah.first.waktu;
      final akhir = dataTanah.last.waktu;
      final rentang = math.max(1, akhir.difference(awal).inSeconds);
      double x(DateTime waktu) => w * waktu.difference(awal).inSeconds / rentang;
      double y(num p) => h * p / 100;
      final tengah = awal.add(Duration(seconds: rentang ~/ 2));
      return pw.Row(
        crossAxisAlignment: pw.CrossAxisAlignment.start,
        children: [
          pw.SizedBox(
            width: 28,
            height: h,
            child: pw.Column(
              mainAxisAlignment: pw.MainAxisAlignment.spaceBetween,
              crossAxisAlignment: pw.CrossAxisAlignment.end,
              children: [
                t('100%', size: 7, warna: pAbu),
                t('50%', size: 7, warna: pAbu),
                t('0%', size: 7, warna: pAbu),
              ],
            ),
          ),
          pw.SizedBox(width: 6),
          pw.Column(
            crossAxisAlignment: pw.CrossAxisAlignment.start,
            children: [
              pw.CustomPaint(
                size: const pdf.PdfPoint(w, h),
                painter: (canvas, size) {
                  // garis bantu 0, 50, 100%
                  canvas
                    ..setStrokeColor(pGaris)
                    ..setLineWidth(0.5);
                  for (final p in [0, 50, 100]) {
                    canvas
                      ..moveTo(0, y(p))
                      ..lineTo(w, y(p))
                      ..strokePath();
                  }
                  // daerah di bawah garis
                  canvas
                    ..setFillColor(pHijauMuda)
                    ..moveTo(x(awal), 0);
                  for (final titik in dataTanah) {
                    canvas.lineTo(x(titik.waktu), y(titik.persen));
                  }
                  canvas
                    ..lineTo(x(akhir), 0)
                    ..fillPath();
                  // batas kering 30%
                  canvas
                    ..setStrokeColor(pMerah)
                    ..setLineWidth(0.8)
                    ..moveTo(0, y(30))
                    ..lineTo(w, y(30))
                    ..strokePath();
                  // garis kelembapan
                  canvas
                    ..setStrokeColor(pHijau)
                    ..setLineWidth(1.6);
                  for (int i = 0; i < dataTanah.length; i++) {
                    final px = x(dataTanah[i].waktu);
                    final py = y(dataTanah[i].persen);
                    if (i == 0) {
                      canvas.moveTo(px, py);
                    } else {
                      canvas.lineTo(px, py);
                    }
                  }
                  canvas.strokePath();
                },
              ),
              pw.SizedBox(height: 3),
              pw.SizedBox(
                width: w,
                child: pw.Row(
                  mainAxisAlignment: pw.MainAxisAlignment.spaceBetween,
                  children: [
                    t(jamMenit(awal), size: 7, warna: pAbu),
                    t(jamMenit(tengah), size: 7, warna: pAbu),
                    t(jamMenit(akhir), size: 7, warna: pAbu),
                  ],
                ),
              ),
            ],
          ),
        ],
      );
    }

    // ---- grafik air 7 hari ----
    pw.Widget grafikAir() {
      const w = 470.0, h = 90.0;
      final maks = math.max(0.5, hari.map((e) => e.$2).reduce(math.max));
      final kolom = w / hari.length;
      return pw.Column(
        children: [
          pw.CustomPaint(
            size: const pdf.PdfPoint(w, h),
            painter: (canvas, size) {
              for (int i = 0; i < hari.length; i++) {
                final tinggi = h * hari[i].$2 / maks;
                if (tinggi <= 0) continue;
                canvas
                  ..setFillColor(i == hari.length - 1 ? pBiru : pBiruMuda)
                  ..drawRect(kolom * i + kolom * 0.2, 0, kolom * 0.6, tinggi)
                  ..fillPath();
              }
              canvas
                ..setStrokeColor(pGaris)
                ..setLineWidth(0.8)
                ..moveTo(0, 0)
                ..lineTo(w, 0)
                ..strokePath();
            },
          ),
          pw.SizedBox(height: 4),
          pw.SizedBox(
            width: w,
            child: pw.Row(
              children: [
                for (final (tgl, liter) in hari)
                  pw.Expanded(
                    child: pw.Column(
                      children: [
                        t(tanggalDariKode(tgl), size: 8, tebal: true),
                        t('${liter.toStringAsFixed(2)} L',
                            size: 8, warna: pAbu),
                      ],
                    ),
                  ),
              ],
            ),
          ),
        ],
      );
    }

    final isi = <pw.Widget>[
      // ---- kepala laporan ----
      pw.Container(
        padding: const pw.EdgeInsets.all(16),
        decoration: pw.BoxDecoration(
            color: pHijau, borderRadius: pw.BorderRadius.circular(10)),
        child: pw.Row(
          crossAxisAlignment: pw.CrossAxisAlignment.start,
          children: [
            pw.Expanded(
              child: pw.Column(
                crossAxisAlignment: pw.CrossAxisAlignment.start,
                children: [
                  t('LAPORAN BU TANI', size: 22, tebal: true, warna: putih),
                  pw.SizedBox(height: 3),
                  t('Sistem Pemantau Kelembapan Tanah & Mobil Penyiram Otomatis',
                      size: 10, warna: putih),
                  pw.SizedBox(height: 2),
                  t('Lokasi: ${lokasiCuaca ?? 'Desa Duwet, Kec. Panarukan'}, Kab. Situbondo',
                      size: 9, warna: putih),
                ],
              ),
            ),
            pw.Column(
              crossAxisAlignment: pw.CrossAxisAlignment.end,
              children: [
                t(tanggalPanjang(kini), size: 9, tebal: true, warna: putih),
                t('Pukul ${jamMenit(kini)} WIB', size: 9, warna: putih),
              ],
            ),
          ],
        ),
      ),
      if (modeContoh)
        pw.Container(
          margin: const pw.EdgeInsets.only(top: 8),
          padding: const pw.EdgeInsets.all(6),
          color: const pdf.PdfColor.fromInt(0xFFFFF4DB),
          child: t('DATA CONTOH - bukan hasil pengukuran sensor',
              size: 9, tebal: true, warna: const pdf.PdfColor.fromInt(0xFF8A5A00)),
        ),
      pw.SizedBox(height: 12),

      // ---- ringkasan ----
      pw.Row(
        children: [
          kotakAngka(
              'KELEMBAPAN TANAH',
              persen == null ? '--' : '$persen%',
              persen == null ? 'belum ada data' : tanahKering ? 'kering' : 'aman',
              persen != null && tanahKering ? pMerah : pHijau),
          kotakAngka('AIR HARI INI',
              airHariIni is num ? '${airHariIni.toStringAsFixed(2)} L' : '--',
              'dari mobil penyiram', pBiru),
          kotakAngka('TOTAL AIR',
              airTotal is num ? '${airTotal.toStringAsFixed(2)} L' : '--',
              'sejak dicatat', pBiru),
          kotakAngka('CUACA',
              sekarang == null ? '--' : '${sekarang.suhu}\u00B0C',
              sekarang?.keterangan ?? 'belum tersedia', pHijauTua),
        ],
      ),

      // ---- kesimpulan ----
      judul('Kesimpulan: perlu disiram hari ini?'),
      pw.Container(
        padding: const pw.EdgeInsets.all(12),
        decoration: pw.BoxDecoration(
          color: muda(pK),
          border: pw.Border.all(color: pK, width: 1),
          borderRadius: pw.BorderRadius.circular(8),
        ),
        child: pw.Column(
          crossAxisAlignment: pw.CrossAxisAlignment.start,
          children: [
            t(k.jawaban.toUpperCase(), size: 15, tebal: true, warna: pK),
            pw.SizedBox(height: 4),
            t(k.alasan, size: 10),
            pw.SizedBox(height: 4),
            t('Dasar: kelembapan tanah dari sensor + prakiraan cuaca BMKG. '
                'Batas kering 30%.',
                size: 8, warna: pAbu),
          ],
        ),
      ),

      // ---- kelembapan tanah ----
      judul('Kelembapan tanah 12 jam terakhir'),
      if (dataTanah.length >= 2) ...[
        grafikTanah(),
        pw.SizedBox(height: 6),
        t('Terendah ${dataTanah.map((e) => e.persen).reduce(math.min)}%, '
            'tertinggi ${dataTanah.map((e) => e.persen).reduce(math.max)}%, '
            '${dataTanah.length} data. Garis merah = batas kering 30%.',
            size: 9, warna: pAbu),
      ] else
        t('Belum cukup data. Alat tanah mengirim data setiap 10 menit.',
            size: 10, warna: pAbu),

      // ---- cuaca ----
      judul('Prakiraan cuaca BMKG'),
      if (sekarang == null)
        t('Prakiraan cuaca belum tersedia (tidak ada internet).',
            size: 10, warna: pAbu)
      else ...[
        t('Sekarang: ${sekarang.keterangan}, ${sekarang.suhu}\u00B0C, '
            'kelembapan udara ${sekarang.kelembapan}%',
            size: 10, tebal: true),
        pw.SizedBox(height: 6),
        if (berikut.isNotEmpty)
          tabel(
            ['Hari', 'Jam', 'Cuaca', 'Suhu', 'Kelembapan udara'],
            [
              for (final c in berikut)
                [
                  samaHari(c.waktu, kini) ? 'Hari ini' : 'Besok',
                  '${duaAngka(c.waktu.hour)}:00',
                  c.keterangan,
                  '${c.suhu}\u00B0C',
                  '${c.kelembapan}%',
                ],
            ],
            [1.2, 0.8, 2, 0.8, 1.4],
          ),
        pw.SizedBox(height: 6),
        t('Saran: ${saranSiram(berikut).$1}', size: 9, warna: pHijauTua),
      ],

      // ---- pemakaian air ----
      judul('Pemakaian air 7 hari'),
      if (hari.isNotEmpty) ...[
        grafikAir(),
        pw.SizedBox(height: 6),
        t('Total 7 hari: ${hari.fold<double>(0, (a, e) => a + e.$2).toStringAsFixed(2)} liter. '
            'Sumber: $sumberLap.'
            '${debit is num ? ' Debit pompa: $debit mL/menit.' : ''}',
            size: 9, warna: pAbu),
      ] else
        t(sumberLap, size: 10, warna: pAbu),

      // ---- riwayat penyiraman ----
      judul('Riwayat penyiraman'),
      if (sesi.isEmpty)
        t('Belum ada penyiraman tercatat.', size: 10, warna: pAbu)
      else
        tabel(
          ['No', 'Hari / tanggal', 'Jam mulai', 'Lama', 'Air'],
          [
            for (int i = 0; i < sesi.length; i++)
              [
                '${i + 1}',
                sesi[i].mulai == null
                    ? 'Tidak diketahui'
                    : tanggalPanjang(sesi[i].mulai!),
                sesi[i].mulai == null ? '-' : jamMenit(sesi[i].mulai!),
                lamaSiram(sesi[i].detik),
                '${sesi[i].liter.toStringAsFixed(2)} L',
              ],
          ],
          [0.5, 2.6, 1, 1.4, 1],
        ),

      // ---- keterangan sistem ----
      judul('Keterangan sistem'),
      t('- Alat tanah: ESP32-C3 + sensor kelembapan tanah + layar OLED, '
          'mengirim data lewat WiFi rumah setiap 10 menit.',
          size: 9),
      t('- Mobil penyiram: ESP32, pompa air menyemprot kanan-kiri saat mobil '
          'berjalan, berhenti otomatis bila ada halangan (sensor ultrasonik).',
          size: 9),
      t('- Cuaca: prakiraan resmi BMKG (api.bmkg.go.id), diperbarui tiap 30 menit.',
          size: 9),
      t('- Status saat laporan dibuat: internet ${internetAktif ? 'terhubung' : 'terputus'}, '
          'mobil ${mobil == null ? 'tidak terhubung' : 'terhubung'}.',
          size: 9),

      // ---- tanda tangan ----
      pw.SizedBox(height: 28),
      pw.Row(
        mainAxisAlignment: pw.MainAxisAlignment.end,
        children: [
          pw.Column(
            children: [
              t('Situbondo, ${kini.day} ${namaBulan[kini.month - 1]} ${kini.year}',
                  size: 10),
              t('Pelapor,', size: 10),
              pw.SizedBox(height: 46),
              t('(.................................)', size: 10),
            ],
          ),
        ],
      ),
    ];

    final dokumen = pw.Document(title: 'Laporan BU TANI', author: 'BU TANI');
    dokumen.addPage(
      pw.MultiPage(
        pageFormat: pdf.PdfPageFormat.a4,
        margin: const pw.EdgeInsets.fromLTRB(36, 36, 36, 30),
        footer: (ctx) => pw.Container(
          margin: const pw.EdgeInsets.only(top: 10),
          child: pw.Row(
            mainAxisAlignment: pw.MainAxisAlignment.spaceBetween,
            children: [
              t('Dibuat otomatis oleh aplikasi BU TANI', size: 8, warna: pAbu),
              t('Halaman ${ctx.pageNumber} dari ${ctx.pagesCount}',
                  size: 8, warna: pAbu),
            ],
          ),
        ),
        build: (ctx) => isi,
      ),
    );
    return dokumen.save();
  }
}

// Tampilan remote untuk Mode Contoh (salinan include/web_page.h + mobil tiruan)
const String remoteContoh = r'''
<!DOCTYPE html>
<html lang="id">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1, user-scalable=no">
<title>Mobil Penyiram</title>
<style>
  *{box-sizing:border-box;-webkit-tap-highlight-color:transparent}
  html{background:#0f9d8f}
  body{--d:min(250px,66vw);margin:0;min-height:100vh;padding:12px 14px;color:#fff;font-family:sans-serif;
    background:linear-gradient(165deg,#2ad4c0,#15b0a2 50%,#0c978a);user-select:none;-webkit-user-select:none;
    display:flex;flex-direction:column;align-items:center;gap:14px}
  button{font-family:inherit;border:none;padding:0;color:#fff;cursor:pointer}
  /* kepala */
  .head{width:100%;max-width:420px;display:flex;align-items:center;gap:10px;font-size:12px;font-weight:bold;letter-spacing:1.5px}
  .head .nm{flex:1}
  #led{display:inline-block;width:9px;height:9px;border-radius:50%;background:#ff5252;margin-right:5px}
  #led.on{background:#4dff88;box-shadow:0 0 8px #4dff88}
  /* layar LCD */
  .lcd{width:100%;max-width:420px;background:#d5f4ff;color:#123a52;border:4px solid #123a4d;border-radius:14px;padding:8px 10px;font-family:monospace;font-weight:bold}
  .top{display:flex;justify-content:space-between;font-size:11px;margin-bottom:4px}
  .main{display:flex;justify-content:space-between;gap:8px}
  .lcd small{display:block;font-size:10px;font-weight:normal;color:#2b566d}
  .lcd b{font-size:15px;white-space:nowrap}
  .dist{font-size:32px;line-height:1.05}
  .dist i{font-size:15px;font-style:normal}
  .tag{display:inline-block;background:#123a4d;color:#d5f4ff;border-radius:3px;padding:1px 6px;font-size:12px;white-space:nowrap}
  .tag.bad{background:#e0243f;color:#fff}
  .g2{display:grid;grid-template-columns:auto auto;gap:2px 14px;align-content:start;min-width:136px}
  .soil{display:flex;justify-content:space-between;align-items:center;border-top:1px dashed #7fb0c4;margin-top:6px;padding-top:5px}
  .lcd .soil small{font-size:12px}
  .soil b{font-size:18px}
  #msg{font-size:11px;min-height:18px;line-height:18px;margin-top:4px;border-radius:3px;text-align:center;white-space:nowrap;overflow:hidden}
  #msg.bad{background:#e0243f;color:#fff}
  /* tombol silang */
  .pad{position:relative;flex:none;width:var(--d);height:var(--d);border-radius:50%;background:#0b8176;box-shadow:inset 0 4px 14px #0006,0 1px 0 #fff3}
  .pad button{position:absolute;width:34%;height:33%;background:linear-gradient(#3d4878,#2b3360);font-size:11px;font-weight:bold;letter-spacing:.5px;touch-action:none;box-shadow:0 5px 0 #1b2145}
  .pad button i{display:block;font-style:normal;font-size:24px;line-height:26px}
  .pad .u{left:33%;top:5%;border-radius:12px 12px 0 0;box-shadow:none}
  .pad .l{left:5%;top:33.5%;width:29%;border-radius:12px 0 0 12px}
  .pad .r{right:5%;top:33.5%;width:29%;border-radius:0 12px 12px 0}
  .pad .n{left:33%;bottom:5%;border-radius:0 0 12px 12px}
  .pad .c{left:33%;top:33.5%;width:34%;pointer-events:none;position:absolute;height:33%;background:#333c6b}
  .pad .s{left:35%;top:35%;width:30%;height:30%;border-radius:50%;background:radial-gradient(circle at 35% 25%,#ff8a96,#f5304f);font-size:14px;box-shadow:0 4px 0 #a5152f}
  .pad button.on{background:#777134;color:#ffe045;box-shadow:inset 0 0 0 4px #3d4878,0 0 14px #ffe04588;z-index:1}
  .pad .s.on,.pad .s:active{background:#c81f3c;color:#fff;box-shadow:none}
  /* tombol bulat */
  .acts{display:flex;align-items:center;justify-content:center;gap:8px}
  .rnd{flex:none;width:86px;height:86px;border-radius:50%;font-size:15px;font-weight:bold;letter-spacing:.5px;touch-action:manipulation}
  .rnd small{display:block;font-size:9px;margin-top:2px}
  .rnd:active{transform:translateY(4px)}
  #pump{background:radial-gradient(circle at 40% 25%,#9b7dff,#5b3de8);box-shadow:0 5px 0 #3b23a8}
  #pump.on{background:radial-gradient(circle at 40% 25%,#c3b0ff,#7a5cff);box-shadow:0 5px 0 #3b23a8,0 0 24px 6px #c9b8ff}
  .dosis{background:radial-gradient(circle at 40% 25%,#ffd65a,#ffae00);color:#3a2600;box-shadow:0 5px 0 #b87400}
  .halt{display:none;background:radial-gradient(circle at 40% 25%,#ff8a96,#f5304f);box-shadow:0 5px 0 #a5152f}
  .dose{width:136px;height:80px;background:#123a4d;border-radius:12px;box-shadow:inset 0 3px 8px #0008;display:grid;grid-template-columns:40px 1fr 40px;align-items:stretch;text-align:center;font-family:monospace;overflow:hidden}
  .dose button{background:none;font-size:24px;font-weight:bold;color:#7fe3d4;touch-action:manipulation}
  .dose button:active{background:#0007}
  .dose div{align-self:center;font-size:10px;color:#c5e8f2}
  .dose b{display:block;font-size:19px;color:#fff;margin:3px 0}
  /* knob */
  .knobs{display:flex;justify-content:center;gap:36px}
  .kb{text-align:center;font-size:12px;font-weight:bold;letter-spacing:1px}
  .kb output{font-family:monospace;font-size:15px;letter-spacing:0}
  .ring{position:relative;width:112px;height:104px;margin:0 auto;touch-action:none}
  .tick{position:absolute;left:55px;top:52px;width:2px;height:7px;background:#e6fffb}
  .knob{position:absolute;left:18px;top:14px;width:76px;height:76px;border-radius:50%;background:linear-gradient(150deg,#fff,#dde4ee);box-shadow:0 5px 0 #a4b1c4,0 8px 12px #0004}
  .knob::after{content:"";position:absolute;left:35px;top:6px;width:6px;height:22px;border-radius:3px;background:var(--k)}
  .lim{display:flex;justify-content:space-between;font-size:11px;font-weight:normal;letter-spacing:0;width:104px;margin:2px auto 0}
  /* HP tegak dengan layar pendek */
  @media (orientation:portrait) and (max-height:780px){
    body{--d:min(230px,60vw,32vh);gap:7px;padding:6px 14px}
    .pad button i{font-size:20px;line-height:20px}
    .rnd{width:76px;height:76px;font-size:13px}
    .dose{height:68px}
    .ring{height:100px}
    .lim{display:none}
  }
  /* HP dimiringkan */
  @media (orientation:landscape){
    body{--d:min(260px,84vh,32vw);display:grid;grid-template-columns:auto minmax(0,360px) auto;grid-template-rows:auto auto auto;grid-template-areas:"p h a" "p l a" "p k a";justify-content:space-around;align-content:center;align-items:center;gap:6px 14px;padding:6px 14px}
    .head{grid-area:h}.lcd{grid-area:l;padding:5px 9px}.pad{grid-area:p}.knobs{grid-area:k;gap:20px}
    .acts{grid-area:a;display:grid;grid-template-columns:auto auto;justify-items:center;gap:6px 8px}
    .halt{display:block}
    .rnd{width:76px;height:76px;font-size:13px}
    .dosis{order:-1;grid-column:1/3;margin-bottom:-18px}
    .dose{order:9;grid-column:1/3;height:60px;margin-top:8px}
    .dist{font-size:26px}
    .kb{display:flex;align-items:center;gap:4px}
    .kb output{display:block}
    .ring{width:84px;height:82px}
    .tick{left:41px;top:40px}
    .knob{left:14px;top:12px;width:56px;height:56px}
    .knob::after{left:25px;top:4px;height:18px}
    .lim{display:none}
  }
</style>
</head>
<body>
<div class="head"><span class="nm">MOBIL PENYIRAM</span><span><i id="led"></i><span id="onoff">OFF</span></span></div>

<div class="lcd">
  <div class="top"><span>&#9679; WIFI Mobil-Pemupuk</span><span>DATA CONTOH</span></div>
  <div class="main">
    <div><small>JARAK DEPAN</small><div class="dist"><span id="dist">--</span><i>cm</i></div><span id="obs" class="tag">-</span></div>
    <div class="g2">
      <div><small>GERAK</small><b id="move">-</b></div><div><small>SPEED</small><b id="lspd">-</b></div>
      <div><small>SERVO</small><b id="lsrv">-</b></div><div><small>POMPA</small><b id="lpump">-</b></div>
    </div>
  </div>
  <div class="soil"><small>KELEMBAPAN TANAH</small><b id="soil">-</b></div>
  <div id="msg"></div>
</div>

<div class="pad">
  <div class="c"></div>
  <button class="u" data-m="forward"><i>&#8593;</i>MAJU</button>
  <button class="l" data-m="left"><i>&#8592;</i>KIRI</button>
  <button class="r" data-m="right"><i>&#8594;</i>KANAN</button>
  <button class="n" data-m="backward"><i>&#8595;</i>MUNDUR</button>
  <button class="s" data-m="stop">STOP</button>
</div>

<div class="acts">
  <button class="rnd" id="pump">POMPA<small>ON / OFF</small></button>
  <div class="dose"><button id="dmin">&minus;</button><div>DOSIS<b id="dval">2000</b>ms</div><button id="dplus">+</button></div>
  <button class="rnd dosis" id="spray">DOSIS<small>SEMPROT</small></button>
  <button class="rnd halt" id="halt">STOP<small>BERHENTI</small></button>
</div>

<div class="knobs">
  <div class="kb"><div class="ring" id="kspd" style="--k:#ff4d6d"></div><div>SPEED <output></output></div><div class="lim"><span>80</span><span>150</span></div></div>
  <div class="kb"><div class="ring" id="ksrv" style="--k:#6c4dff"></div><div>SERVO <output></output></div><div class="lim"><span>0&deg;</span><span>180&deg;</span></div></div>
</div>

<script>
// Mobil tiruan untuk Mode Contoh: perintah hanya mengubah angka di layar.
const T={distance:42,pump:false,move:"berhenti",speed:130,minSpeed:80,maxSpeed:150,obstacle:false,servo:90,soil:55,soilDry:false,};
const ARAH={forward:"maju",backward:"mundur",left:"belok kiri",right:"belok kanan",stop:"berhenti"};
let dosisTimer=null;
window.fetch=async u=>{
  const q=new URLSearchParams(u.split("?")[1]||"");
  if(u.startsWith("/move"))T.move=ARAH[q.get("dir")];
  if(u.startsWith("/speed"))T.speed=Number(q.get("val"));
  if(u.startsWith("/servo"))T.servo=Number(q.get("angle"));
  if(u.startsWith("/pump")){
    clearTimeout(dosisTimer);
    T.pump=q.get("state")!=="off";
    if(q.get("state")==="dose")dosisTimer=setTimeout(()=>{T.pump=false;},Number(q.get("ms")));
  }
  return {json:async()=>({...T})};
};
</script>
<script>
const $ = id => document.getElementById(id);
function send(url){ return fetch(url).catch(()=>{}); }
function setText(id, t){ $(id).textContent = t; }

// ---- arah: tahan untuk bergerak, lepas untuk berhenti ----
let current = 'stop', timer = null;
function startMove(m){
  current = m;
  clearInterval(timer);
  send('/move?dir=' + m);
  if (m !== 'stop') timer = setInterval(()=>send('/move?dir=' + current), 200);
}
function stopMove(){ startMove('stop'); document.querySelectorAll('.pad button').forEach(b=>b.classList.remove('on')); }
document.querySelectorAll('.pad button').forEach(b=>{
  const m = b.dataset.m;
  b.addEventListener('pointerdown', e=>{
    e.preventDefault();
    try{ b.setPointerCapture(e.pointerId); }catch(x){}
    stopMoveLook(); b.classList.add('on'); startMove(m);
  });
  ['pointerup','pointercancel','lostpointercapture'].forEach(ev=>b.addEventListener(ev, ()=>{
    b.classList.remove('on');
    if (m !== 'stop' && current === m) stopMove();
  }));
});
function stopMoveLook(){ document.querySelectorAll('.pad button').forEach(b=>b.classList.remove('on')); }
document.addEventListener('contextmenu', e=>e.preventDefault());
document.addEventListener('visibilitychange', ()=>{ if (document.hidden) stopMove(); });
$('halt').onclick = stopMove;

// ---- pompa & dosis ----
let pumpOn = false, dose = 2000;
$('pump').onclick = ()=>{ showPump(!pumpOn); send('/pump?state=' + (pumpOn ? 'on' : 'off')); };
$('spray').onclick = ()=>send('/pump?state=dose&ms=' + dose);
function showPump(on){ pumpOn = on; $('pump').classList.toggle('on', on); setText('lpump', on ? 'ON' : 'OFF'); }
function changeDose(dir){
  const ref = dir < 0 ? dose - 1 : dose;
  const step = ref < 5000 ? 500 : ref < 10000 ? 1000 : 5000;
  dose = Math.max(500, Math.min(60000, dose + dir * step));
  setText('dval', dose);
}
$('dmin').onclick = ()=>changeDose(-1);
$('dplus').onclick = ()=>changeDose(1);

// ---- knob putar ----
const SWEEP = 135;
function makeKnob(id, min, max, start, unit, url){
  const ring = $(id), out = ring.parentNode.querySelector('output'), lim = ring.parentNode.querySelectorAll('.lim span');
  for (let a = -SWEEP; a <= SWEEP; a += 27){
    const t = document.createElement('i');
    t.className = 'tick'; t.dataset.a = a; ring.appendChild(t);
  }
  const face = document.createElement('div');
  face.className = 'knob'; ring.appendChild(face);
  const k = {min, max, value:start, drag:false, hold:0};
  let angle = 0, last = 0;
  function layout(){
    const r = ring.offsetWidth / 2 - 8;
    ring.querySelectorAll('.tick').forEach(t=>t.style.transform = 'rotate(' + t.dataset.a + 'deg) translateY(-' + r + 'px)');
  }
  function draw(){ face.style.transform = 'rotate(' + angle + 'deg)'; out.textContent = k.value + unit; }
  k.set = v=>{ k.value = v; angle = (v - k.min) / (k.max - k.min) * 2 * SWEEP - SWEEP; draw(); };
  k.limits = (a, b)=>{ if (a === k.min && b === k.max) return; k.min = a; k.max = b; lim[0].textContent = a; lim[1].textContent = b; k.set(k.value); };
  k.busy = ()=>k.drag || Date.now() < k.hold;
  function at(e){ const b = ring.getBoundingClientRect(); return Math.atan2(e.clientX - b.left - b.width/2, b.top + b.height/2 - e.clientY) * 180 / Math.PI; }
  ring.addEventListener('pointerdown', e=>{ e.preventDefault(); try{ ring.setPointerCapture(e.pointerId); }catch(x){} k.drag = true; last = at(e); });
  ring.addEventListener('pointermove', e=>{
    if (!k.drag) return;
    const a = at(e);
    const d = ((a - last + 540) % 360) - 180;
    last = a;
    angle = Math.max(-SWEEP, Math.min(SWEEP, angle + d));
    k.value = Math.round(k.min + (angle + SWEEP) / (2 * SWEEP) * (k.max - k.min));
    draw();
  });
  ['pointerup','pointercancel'].forEach(ev=>ring.addEventListener(ev, ()=>{
    if (!k.drag) return;
    k.drag = false; k.hold = Date.now() + 1200;
    send(url + k.value);
  }));
  addEventListener('resize', layout);
  layout(); k.set(start);
  return k;
}
const spd = makeKnob('kspd', 80, 150, 130, '', '/speed?val=');
const srv = makeKnob('ksrv', 0, 180, 90, '\u00B0', '/servo?angle=');

// ---- status ----
const MOVES = {'berhenti':'STOP','maju':'MAJU','mundur':'MUNDUR','belok kiri':'KIRI','belok kanan':'KANAN'};
function showMsg(t){ setText('msg', t); $('msg').className = t ? 'bad' : ''; }
function showStatus(d){
  $('led').className = 'on'; setText('onoff', 'ON');
  setText('dist', d.distance < 0 ? '--' : d.distance.toFixed(0));
  setText('obs', d.obstacle ? '!! ADA HALANGAN' : d.distance < 0 ? 'TAK TERBACA' : 'AMAN');
  $('obs').className = d.obstacle ? 'tag bad' : 'tag';
  setText('move', MOVES[d.move] || d.move);
  setText('lspd', d.speed);
  setText('lsrv', d.servo + '\u00B0');
  showPump(d.pump);
  spd.limits(d.minSpeed, d.maxSpeed);
  if (!spd.busy() && spd.value !== d.speed) spd.set(d.speed);
  if (!srv.busy() && srv.value !== d.servo) srv.set(d.servo);
  setText('soil', d.soil === null ? '--' : d.soil + '%');
  showMsg(d.soilDry ? 'TANAH KERING! PERLU DISIRAM' : '');
}
let polling = false;
async function poll(){
  if (polling) return;
  polling = true;
  const ac = new AbortController(), to = setTimeout(()=>ac.abort(), 3000);
  try{
    const r = await fetch('/status', {signal: ac.signal});
    showStatus(await r.json());
  }catch(e){ $('led').className = ''; setText('onoff', 'OFF'); showMsg('KONEKSI TERPUTUS'); }
  clearTimeout(to);
  polling = false;
}
setInterval(poll, 500); poll();
</script>
</body>
</html>
''';

// ================== CUACA ==================

class CuacaJam {
  final DateTime waktu; // waktu setempat
  final int suhu; // derajat Celsius
  final int kelembapan; // persen
  final String keterangan; // contoh: "Hujan Ringan"
  const CuacaJam(this.waktu, this.suhu, this.kelembapan, this.keterangan);

  bool get hujan => keterangan.toLowerCase().contains('hujan');

  String get emoji {
    final k = keterangan.toLowerCase();
    if (k.contains('petir')) return '\u26C8\uFE0F';
    if (k.contains('hujan')) return '\u{1F327}\uFE0F';
    if (k.contains('kabut') || k.contains('kabur') || k.contains('asap')) {
      return '\u{1F32B}\uFE0F';
    }
    if (k.contains('cerah berawan')) return '\u{1F324}\uFE0F';
    if (k.contains('berawan')) return '\u2601\uFE0F';
    if (k.contains('cerah')) {
      final malam = waktu.hour >= 18 || waktu.hour < 6;
      return malam ? '\u{1F319}' : '\u2600\uFE0F';
    }
    return '\u{1F324}\uFE0F';
  }
}

// ================== GRAFIK ==================

class TitikTanah {
  final DateTime waktu;
  final int persen;
  const TitikTanah(this.waktu, this.persen);
}

/// Grafik garis kelembapan tanah, digambar sendiri tanpa paket tambahan.
class GrafikTanah extends CustomPainter {
  final List<TitikTanah> data;
  GrafikTanah(this.data);

  static const Color hijau = Color(0xFF0F9D8F);
  static const double batasKering = 30;

  void tulis(Canvas canvas, String teks, Offset posisi,
      {double ukuran = 10, Color warna = Colors.black54, bool tengah = false}) {
    final tp = TextPainter(
      text: TextSpan(text: teks, style: TextStyle(fontSize: ukuran, color: warna)),
      textDirection: TextDirection.ltr,
    )..layout();
    tp.paint(canvas, tengah ? posisi.translate(-tp.width / 2, 0) : posisi);
  }

  String jam(DateTime w) =>
      '${w.hour.toString().padLeft(2, '0')}:${w.minute.toString().padLeft(2, '0')}';

  @override
  void paint(Canvas canvas, Size size) {
    const kiri = 30.0, bawah = 18.0, atas = 4.0, kanan = 6.0;
    final lebar = size.width - kiri - kanan;
    final tinggi = size.height - bawah - atas;
    final awal = data.first.waktu;
    final akhir = data.last.waktu;
    final rentang = math.max(1, akhir.difference(awal).inSeconds);

    double x(DateTime w) => kiri + lebar * w.difference(awal).inSeconds / rentang;
    double y(num persen) => atas + tinggi * (1 - persen / 100);

    // daerah kering (di bawah 30%)
    canvas.drawRect(
      Rect.fromLTRB(kiri, y(batasKering), kiri + lebar, y(0)),
      Paint()..color = const Color(0x22E53950),
    );
    // garis bantu 0, 30, 50, 100
    final bantu = Paint()
      ..color = const Color(0x22000000)
      ..strokeWidth = 1;
    for (final p in [0, 50, 100]) {
      canvas.drawLine(Offset(kiri, y(p)), Offset(kiri + lebar, y(p)), bantu);
      tulis(canvas, '$p%', Offset(0, y(p) - 6));
    }
    final merah = Paint()
      ..color = const Color(0xFFE53950)
      ..strokeWidth = 1.2;
    for (double px = kiri; px < kiri + lebar; px += 8) {
      canvas.drawLine(Offset(px, y(batasKering)),
          Offset(math.min(px + 4, kiri + lebar), y(batasKering)), merah);
    }
    tulis(canvas, '30%', Offset(0, y(batasKering) - 6),
        warna: const Color(0xFFE53950));
    tulis(canvas, 'kering', Offset(kiri + 4, y(batasKering) + 2),
        ukuran: 9, warna: const Color(0xFFE53950));

    // garis dan isi di bawahnya
    final garis = Path();
    for (int i = 0; i < data.length; i++) {
      final titik = Offset(x(data[i].waktu), y(data[i].persen));
      if (i == 0) {
        garis.moveTo(titik.dx, titik.dy);
      } else {
        garis.lineTo(titik.dx, titik.dy);
      }
    }
    final isi = Path.from(garis)
      ..lineTo(x(akhir), y(0))
      ..lineTo(x(awal), y(0))
      ..close();
    canvas.drawPath(isi, Paint()..color = const Color(0x330F9D8F));
    canvas.drawPath(
      garis,
      Paint()
        ..color = hijau
        ..strokeWidth = 2.5
        ..style = PaintingStyle.stroke
        ..strokeJoin = StrokeJoin.round,
    );
    // titik terakhir
    final terakhir = data.last;
    final warnaAkhir =
        terakhir.persen < batasKering ? const Color(0xFFE53950) : hijau;
    canvas.drawCircle(Offset(x(akhir), y(terakhir.persen)), 5,
        Paint()..color = warnaAkhir);
    canvas.drawCircle(Offset(x(akhir), y(terakhir.persen)), 2.5,
        Paint()..color = Colors.white);

    // jam di bawah: awal, tengah, akhir
    final tengah = awal.add(Duration(seconds: rentang ~/ 2));
    tulis(canvas, jam(awal), Offset(kiri, size.height - 13));
    tulis(canvas, jam(tengah), Offset(x(tengah), size.height - 13), tengah: true);
    final tpAkhir = jam(akhir);
    tulis(canvas, tpAkhir, Offset(kiri + lebar - 28, size.height - 13));
  }

  @override
  bool shouldRepaint(GrafikTanah lama) => lama.data != data;
}

/// Grafik batang pemakaian air per hari.
class GrafikAir extends CustomPainter {
  final List<(String, double)> hari; // ("12-24", liter)
  GrafikAir(this.hari);

  static const Color biru = Color(0xFF1C8EE0);

  void tulis(Canvas canvas, String teks, Offset tengahAtas,
      {double ukuran = 10, Color warna = Colors.black54, bool tebal = false}) {
    final tp = TextPainter(
      text: TextSpan(
          text: teks,
          style: TextStyle(
              fontSize: ukuran,
              color: warna,
              fontWeight: tebal ? FontWeight.bold : FontWeight.normal)),
      textDirection: TextDirection.ltr,
    )..layout();
    tp.paint(canvas, tengahAtas.translate(-tp.width / 2, 0));
  }

  @override
  void paint(Canvas canvas, Size size) {
    const bawah = 16.0, atas = 14.0;
    final tinggi = size.height - bawah - atas;
    final maks = math.max(0.5, hari.map((h) => h.$2).reduce(math.max));
    final lebarKolom = size.width / hari.length;
    final lebarBatang = lebarKolom * 0.55;

    canvas.drawLine(Offset(0, atas + tinggi), Offset(size.width, atas + tinggi),
        Paint()..color = const Color(0x33000000));

    for (int i = 0; i < hari.length; i++) {
      final (tanggal, liter) = hari[i];
      final tengah = lebarKolom * (i + 0.5);
      final h = tinggi * liter / maks;
      final terakhir = i == hari.length - 1;
      canvas.drawRRect(
        RRect.fromRectAndCorners(
          Rect.fromLTWH(tengah - lebarBatang / 2, atas + tinggi - h, lebarBatang, h),
          topLeft: const Radius.circular(5),
          topRight: const Radius.circular(5),
        ),
        Paint()..color = terakhir ? biru : biru.withValues(alpha: 0.45),
      );
      tulis(canvas, liter == 0 ? '0' : liter.toStringAsFixed(1),
          Offset(tengah, atas + tinggi - h - 13),
          tebal: terakhir, warna: Colors.black87);
      final bagian = tanggal.split('-'); // "12-24" -> "24/12"
      final label = bagian.length == 2 ? '${bagian[1]}/${bagian[0]}' : tanggal;
      tulis(canvas, terakhir ? 'Hari ini' : label, Offset(tengah, size.height - 12),
          tebal: terakhir);
    }
  }

  @override
  bool shouldRepaint(GrafikAir lama) => true;
}

// ================== KESIMPULAN & RIWAYAT ==================

class Kesimpulan {
  final String jawaban; // contoh: "Ya, siram sekarang"
  final String alasan;
  final Color warna;
  final IconData ikon;
  const Kesimpulan(this.jawaban, this.alasan, this.warna, this.ikon);
}

class SesiSiram {
  final DateTime? mulai; // null = jam mobil belum tersambung internet
  final int detik;
  final double liter;
  const SesiSiram(this.mulai, this.detik, this.liter);
}

/// Cincin kelembapan di kepala halaman.
class CincinTanah extends CustomPainter {
  final double nilai; // 0..1
  CincinTanah(this.nilai);

  @override
  void paint(Canvas canvas, Size size) {
    const tebal = 12.0;
    final kotak = Rect.fromLTWH(tebal / 2, tebal / 2, size.width - tebal,
        size.height - tebal);
    canvas.drawArc(
      kotak,
      0,
      math.pi * 2,
      false,
      Paint()
        ..color = const Color(0x33FFFFFF)
        ..style = PaintingStyle.stroke
        ..strokeWidth = tebal,
    );
    if (nilai <= 0) return;
    canvas.drawArc(
      kotak,
      -math.pi / 2,
      math.pi * 2 * nilai.clamp(0.0, 1.0),
      false,
      Paint()
        ..color = Colors.white
        ..style = PaintingStyle.stroke
        ..strokeCap = StrokeCap.round
        ..strokeWidth = tebal,
    );
  }

  @override
  bool shouldRepaint(CincinTanah lama) => lama.nilai != nilai;
}
