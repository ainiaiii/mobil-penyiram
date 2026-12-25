import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:archive/archive.dart' as zip;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:google_fonts/google_fonts.dart';
import 'package:pdf/pdf.dart' as pdf;
import 'package:pdf/widgets.dart' as pw;

// Alamat mobil lewat WiFi "Mobil-Pemupuk". Alamat lewat WiFi rumah diumumkan
// mobil ke alamatInternet (lihat announceTask di src/main.cpp).
const String alamatMobilAP = 'http://192.168.4.1';
// Harus sama dengan SOIL_CLOUD_URL di include/soil_monitor_config.h
const String alamatInternet = 'https://ntfy.sh/mobil-penyiram-dde1aa2f5691';
// Perintah untuk alat tanah (kalibrasi, batas). Sama dengan SOIL_COMMAND_URL.
const String alamatAtur = 'https://ntfy.sh/mobil-penyiram-dde1aa2f5691-atur';
// Data internet yang lebih lama dari ini dianggap tidak berlaku
const Duration batasDataLama = Duration(minutes: 30);
const MethodChannel kanalNotif = MethodChannel('mobil_penyiram/notif');
// Kode wilayah desa/kelurahan (adm4) untuk prakiraan cuaca BMKG
const String kodeWilayahBmkg = '35.12.06.2007'; // Desa Duwet, Kec. Panarukan, Kab. Situbondo
const String alamatBmkg =
    'https://api.bmkg.go.id/publik/prakiraan-cuaca?adm4=$kodeWilayahBmkg';

// Sama dengan include/config.h mobil: OBSTACLE_STOP_CM dan OBSTACLE_SLOW_CM
const int jarakRem = 30;
const int jarakPelan = 60;

// Warna BU TANI (dari desain)
const Color warnaHijauTua = Color(0xFF0E4D36);
const Color warnaHijau = Color(0xFF1E8A55);
const Color warnaHijauTerang = Color(0xFF2FA36A);
const Color warnaHijauMuda = Color(0xFFDDF3E3);
const Color warnaTeks = Color(0xFF0E3D2E);
const Color warnaTeks2 = Color(0xFF52665F);
const Color warnaLatar = Color(0xFFF4F8EE);
const Color warnaMerah = Color(0xFFE24B57);
const Color warnaMerahTua = Color(0xFFB2202F);
const Color warnaKuning = Color(0xFFD98E04);
const Color warnaKuningTerang = Color(0xFFF4B544);
const Color warnaBiru = Color(0xFF2B9AD8);
const Color warnaUngu = Color(0xFF6B4FD0);
const Color warnaAbu = Color(0xFF8A9A93);

void main() {
  WidgetsFlutterBinding.ensureInitialized();
  runApp(const AplikasiBuTani());
}

/// Mengecilkan seluruh tampilan agar pas di layar HP yang sempit:
/// aplikasi disusun seolah lebar layar ~430 titik lalu diperkecil sesuai HP.
/// Ukuran huruf dari pengaturan HP juga dibatasi agar susunan tidak berantakan.
class SkalaLayar extends StatelessWidget {
  const SkalaLayar({super.key, required this.child});
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final mq = MediaQuery.of(context);
    if (mq.size.width <= 0 || mq.size.height <= 0) return child;
    final skala = (mq.size.width / 430).clamp(0.78, 1.0);
    final ukuran = mq.size / skala;
    return SizedBox.expand(
      child: FittedBox(
        fit: BoxFit.fill,
        alignment: Alignment.topLeft,
        child: SizedBox(
          width: ukuran.width,
          height: ukuran.height,
          child: MediaQuery(
            data: mq.copyWith(
              size: ukuran,
              padding: mq.padding / skala,
              viewPadding: mq.viewPadding / skala,
              viewInsets: mq.viewInsets / skala,
              systemGestureInsets: mq.systemGestureInsets / skala,
              devicePixelRatio: mq.devicePixelRatio * skala,
              textScaler: mq.textScaler.clamp(maxScaleFactor: 1.0),
            ),
            child: child,
          ),
        ),
      ),
    );
  }
}

class AplikasiBuTani extends StatelessWidget {
  const AplikasiBuTani({super.key});

  @override
  Widget build(BuildContext context) {
    final dasar = ThemeData(
      useMaterial3: true,
      // Huruf Plus Jakarta Sans untuk seluruh aplikasi
      fontFamily: GoogleFonts.plusJakartaSans().fontFamily,
      colorScheme: ColorScheme.fromSeed(
          seedColor: warnaHijauTua, primary: warnaHijauTua),
      scaffoldBackgroundColor: warnaLatar,
    );
    return MaterialApp(
      title: 'BU TANI',
      debugShowCheckedModeBanner: false,
      theme: dasar.copyWith(
        textTheme:
            dasar.textTheme.apply(bodyColor: warnaTeks, displayColor: warnaTeks),
        snackBarTheme:
            const SnackBarThemeData(behavior: SnackBarBehavior.floating),
      ),
      builder: (context, child) => SkalaLayar(child: child!),
      home: const HalamanUtama(),
    );
  }
}

class HalamanUtama extends StatefulWidget {
  const HalamanUtama({super.key});

  @override
  State<HalamanUtama> createState() => _HalamanUtamaState();
}

class _HalamanUtamaState extends State<HalamanUtama> {
  bool pembuka = true; // layar pembuka "Mulai"
  int halaman = 0; // 0 Beranda, 1 Tanah, 2 Cuaca, 3 Siram, 4 Remote
  Map<String, dynamic>? mobil; // /status mobil; null = tidak terjangkau
  String alamatMobil = alamatMobilAP; // alamat yang sedang dipakai
  String? alamatRumah; // alamat mobil di WiFi rumah, dari internet
  List<TitikTanah> riwayat = []; // kiriman alat tanah 12 jam terakhir
  Map<String, dynamic>? tanahInternet; // data terakhir dari alat tanah
  DateTime? waktuTanah;
  bool internetAktif = false;
  bool sedangMemeriksaInternet = false;
  bool sedangMemeriksa = false;
  bool sudahNotifKering = false; // hanya untuk Mode Contoh
  bool sudahNotifBaterai = false;
  bool? keringDilaporkan; // status tanah terakhir yang dikirim ke PenjagaNotif (Kotlin)

  // Sambungan internet yang terus terbuka: data alat tanah langsung masuk
  HttpClient? klienArus;
  bool arusTerhubung = false;

  // Laporan air & baterai: langsung dari mobil, atau kiriman mobil lewat internet
  Map<String, dynamic>? laporanMobil;
  DateTime? waktuLaporanMobil;
  Map<String, dynamic>? laporanInternet;
  DateTime? waktuLaporanInternet;

  // Mode Contoh: data tiruan untuk presentasi, tanpa alat dan tanpa mobil
  bool modeContoh = false;
  double persenContoh = 55;
  int contohKb = 30, contohAb = 40;
  final Map<String, dynamic> mobilContoh = {
    'distance': 95.0,
    'pump': false,
    'autoSpray': true,
    'move': 'berhenti',
    'speed': 115,
    'minSpeed': 80,
    'maxSpeed': 150,
    'obstacle': false,
    'slow': false,
    'servo': 90,
    'servoAuto': true,
  };

  Timer? timerMobil;
  Timer? timerInternet;
  Timer? timerCuaca;
  Timer? timerRemote;
  Timer? timerGerak;
  String? arahTekan; // tombol arah yang sedang ditahan

  // Prakiraan cuaca BMKG
  List<CuacaJam> cuaca = [];
  String? lokasiCuaca;
  bool cuacaGagal = false;

  // Disimpan di HP: tangki, catatan uji (bu_tani.json) dan riwayat tanah (riwayat_tanah.csv)
  String? folderData;
  Map<String, dynamic> simpanan = {};
  List<CatatanTanah> riwayatHp = [];

  // Layar kalibrasi
  final List<int> adcTerbaru = []; // angka ADC terbaru dari mode kalibrasi
  DateTime? waktuAdc;
  int? kalKering, kalBasah;
  bool kalibrasiTerbuka = false;
  Timer? timerKalibrasi;
  DateTime? kalDikirim; // waktu "Kirim ke alat" ditekan
  int? kalKirimRd, kalKirimRw;

  // Layar batas kelembapan
  int editKb = 30, editAb = 40;
  DateTime? batasDikirim;

  // Layar catat uji & ekspor
  final TextEditingController catatanUji = TextEditingController();
  Set<String> eksporData = {'tanah', 'siram', 'air', 'uji'};
  String eksporRentang = '7';
  bool eksporExcel = false;

  // Halaman tambahan (Laporan, Alat dan Uji, ...) ikut diperbarui saat data berubah
  final ValueNotifier<int> detak = ValueNotifier(0);

  @override
  void setState(VoidCallback fn) {
    super.setState(fn);
    detak.value++;
  }

  @override
  void initState() {
    super.initState();
    mintaIzin();
    muatSimpanan();
    periksaMobil();
    periksaInternet();
    timerMobil =
        Timer.periodic(const Duration(seconds: 3), (_) => periksaMobil());
    // riwayat 12 jam diambil ulang sesekali; data baru masuk lewat dengarkanLangsung()
    timerInternet =
        Timer.periodic(const Duration(minutes: 2), (_) => periksaInternet());
    // Remote terbuka: status mobil (jarak, pompa) diperbarui lebih cepat
    timerRemote = Timer.periodic(
        const Duration(milliseconds: 700), (_) => detakRemote());
    dengarkanLangsung();
    ambilCuaca();
    timerCuaca =
        Timer.periodic(const Duration(minutes: 30), (_) => ambilCuaca());
    Future.delayed(const Duration(seconds: 4), () {
      if (mounted && pembuka) setState(() => pembuka = false);
    });
  }

  @override
  void dispose() {
    timerMobil?.cancel();
    timerInternet?.cancel();
    timerCuaca?.cancel();
    timerRemote?.cancel();
    timerGerak?.cancel();
    timerKalibrasi?.cancel();
    klienArus?.close(force: true);
    catatanUji.dispose();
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
    pesan(berhasil
        ? 'Notifikasi contoh dikirim.'
        : 'Izin notifikasi mati. Aktifkan di Pengaturan HP.');
  }

  void pesan(String teks) {
    if (!mounted) return;
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(teks)));
  }

  // ================== SIMPANAN DI HP ==================

  Future<void> muatSimpanan() async {
    try {
      folderData = await kanalNotif.invokeMethod<String>('folderData');
      final folder = folderData;
      if (folder == null) return;
      final berkas = File('$folder/bu_tani.json');
      if (await berkas.exists()) {
        final isi = jsonDecode(await berkas.readAsString());
        if (isi is Map<String, dynamic> && mounted) {
          setState(() => simpanan = isi);
        }
      }
      await muatRiwayatHp();
    } catch (e) {
      debugPrint('Simpanan gagal dibaca: $e');
    }
  }

  Future<void> simpan() async {
    final folder = folderData;
    if (folder == null) return;
    try {
      await File('$folder/bu_tani.json').writeAsString(jsonEncode(simpanan));
    } catch (e) {
      debugPrint('Simpanan gagal ditulis: $e');
    }
  }

  /// Riwayat tanah yang dicatat layanan latar belakang (MainActivity.kt).
  Future<void> muatRiwayatHp() async {
    final folder = folderData;
    if (folder == null) return;
    final berkas = File('$folder/riwayat_tanah.csv');
    if (!await berkas.exists()) return;
    final hasil = <CatatanTanah>[];
    for (final baris in await berkas.readAsLines()) {
      final b = baris.split(',');
      if (b.length < 4) continue;
      final ms = int.tryParse(b[0]);
      final persen = int.tryParse(b[1]);
      if (ms == null || persen == null) continue;
      hasil.add(CatatanTanah(DateTime.fromMillisecondsSinceEpoch(ms), persen,
          int.tryParse(b[2]) ?? 0, b[3] == '1'));
    }
    hasil.sort((a, b) => a.waktu.compareTo(b.waktu));
    if (mounted) setState(() => riwayatHp = hasil);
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

    setState(() {
      mobil = baru;
      alamatMobil = alamatBaru;
    });
    if (baru != null) ambilLaporanMobil();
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

  /// Membaca kiriman alat tanah & mobil 12 jam terakhir lewat internet.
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
          if (nilai['soil'] is! num || nilai['kal'] == true) continue;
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

  /// Tersambung terus ke internet: setiap kiriman alat tanah / mobil langsung masuk
  /// (tanpa menunggu atau tarik untuk memuat ulang).
  Future<void> dengarkanLangsung() async {
    while (mounted) {
      final klien = HttpClient()..connectionTimeout = const Duration(seconds: 15);
      klienArus = klien;
      try {
        final permintaan = await klien.getUrl(Uri.parse('$alamatInternet/json'));
        final jawaban = await permintaan.close();
        if (jawaban.statusCode == 200) {
          if (mounted) setState(() => arusTerhubung = internetAktif = true);
          // ntfy mengirim tanda hidup tiap ±45 detik; 100 detik sunyi = putus
          await for (final baris in jawaban
              .transform(utf8.decoder)
              .transform(const LineSplitter())
              .timeout(const Duration(seconds: 100))) {
            if (!mounted) break;
            terimaPesan(baris);
          }
        }
      } catch (e) {
        debugPrint('Sambungan langsung putus: $e');
      }
      klien.close(force: true);
      if (!mounted) return;
      setState(() => arusTerhubung = false);
      await Future.delayed(const Duration(seconds: 5));
    }
  }

  /// Satu kiriman baru dari internet.
  void terimaPesan(String baris) {
    try {
      final pesan = jsonDecode(baris) as Map<String, dynamic>;
      if (pesan['event'] != 'message') return;
      final nilai =
          jsonDecode(pesan['message'] as String) as Map<String, dynamic>;
      final waktu =
          DateTime.fromMillisecondsSinceEpoch((pesan['time'] as int) * 1000);
      if (nilai['carIp'] is String) {
        setState(() {
          alamatRumah = 'http://${nilai['carIp']}';
          if (nilai.containsKey('air7')) {
            laporanInternet = nilai;
            waktuLaporanInternet = waktu;
          }
        });
        return;
      }
      if (nilai['soil'] is! num) return;
      if (nilai['kal'] == true) {
        // mode kalibrasi: angka ADC untuk layar Kalibrasi, bukan data pemantauan
        final adc = nilai['raw'];
        if (adc is num) {
          setState(() {
            adcTerbaru.add(adc.toInt());
            if (adcTerbaru.length > 6) adcTerbaru.removeAt(0);
            waktuAdc = DateTime.now();
          });
        }
        return;
      }
      setState(() {
        tanahInternet = nilai;
        waktuTanah = waktu;
        riwayat = [
          ...riwayat.where((t) =>
              DateTime.now().difference(t.waktu) < const Duration(hours: 12)),
          TitikTanah(waktu, (nilai['soil'] as num).round()),
        ];
        final adc = nilai['raw'];
        if (kalibrasiTerbuka && adc is num) {
          adcTerbaru.add(adc.toInt());
          if (adcTerbaru.length > 6) adcTerbaru.removeAt(0);
          waktuAdc = DateTime.now();
        }
      });
      periksaPeringatan();
    } catch (_) {
      // bukan kiriman alat tanah / mobil
    }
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
    if (modeContoh) return persenContoh.round() < contohKb;
    if (dataInternetBaru) return tanahInternet!['dry'] == true;
    return mobil?['soilDry'] == true;
  }

  /// Setelan yang sedang dipakai alat tanah (dikirim alat di setiap kiriman).
  int setelanAlat(String kunci, int awal) {
    final nilai = tanahInternet?[kunci];
    return nilai is num ? nilai.toInt() : awal;
  }

  bool get setelanTerbaca => tanahInternet?['kb'] is num;
  int get batasKering => modeContoh ? contohKb : setelanAlat('kb', 30);
  int get batasAman => modeContoh ? contohAb : setelanAlat('ab', 40);
  int get adcKering => modeContoh ? 3200 : setelanAlat('rd', 4095);
  int get adcBasah => modeContoh ? 1241 : setelanAlat('rw', 2600);

  void ubahModeContoh(bool aktif) {
    setState(() {
      modeContoh = aktif;
      persenContoh = 55;
      sudahNotifKering = false;
    });
    periksaPeringatan();
  }

  /// Notifikasi dikirim sekali setiap kali kondisi berubah menjadi bahaya.
  void periksaPeringatan() {
    final persen = persenTanah;
    if (persen != null && modeContoh) {
      final kering = tanahKering;
      if (kering && !sudahNotifKering) {
        kirimNotif(98, '[Contoh] Tanah kering $persen%',
            'Ini hanya contoh. Tanaman perlu disiram.');
      }
      sudahNotifKering = kering;
    } else if (persen != null) {
      // Pop-up kering / aman lagi dibuat oleh PenjagaNotif di MainActivity.kt,
      // yang juga dipakai layanan latar belakang, jadi tidak muncul dobel.
      final kering = tanahKering;
      if (kering != keringDilaporkan) {
        keringDilaporkan = kering;
        final waktu = dataInternetBaru ? waktuTanah! : DateTime.now();
        kanalNotif.invokeMethod<void>('tanah', {
          'persen': persen.round(),
          'kering': kering,
          'waktu': waktu.millisecondsSinceEpoch,
        }).catchError((Object e) => debugPrint('Notif tanah gagal: $e'));
      }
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
    await Future.wait(
        [periksaInternet(), ambilCuaca(), periksaMobil(), muatRiwayatHp()]);
  }

  // ================== PERINTAH KE ALAT TANAH ==================

  /// Perintah lewat internet; alat tanah memeriksanya tiap 15 detik.
  Future<bool> kirimPerintahAlat(String teks) async {
    final klien = HttpClient()..connectionTimeout = const Duration(seconds: 12);
    try {
      final minta = await klien.postUrl(Uri.parse(alamatAtur));
      minta.headers.contentType = ContentType.text;
      minta.write(teks);
      final jawab = await minta.close().timeout(const Duration(seconds: 15));
      await jawab.drain<void>();
      return jawab.statusCode == 200;
    } catch (e) {
      debugPrint('Perintah alat gagal: $e');
      return false;
    } finally {
      klien.close(force: true);
    }
  }

  // ================== PERINTAH KE MOBIL ==================

  Map<String, dynamic>? get mobilAktif => modeContoh ? mobilContoh : mobil;

  bool get mobilLewatRumah => mobil != null && alamatMobil != alamatMobilAP;

  /// Perintah ke mobil, misalnya '/move?dir=forward'. Mode Contoh: hanya tiruan.
  Future<bool> perintahMobil(String jalur) async {
    if (modeContoh) {
      tirukanPerintah(jalur);
      return true;
    }
    if (mobil == null) return false;
    try {
      await ambilTeks('$alamatMobil$jalur')
          .timeout(const Duration(milliseconds: 1500));
      return true;
    } catch (_) {
      return false;
    }
  }

  void tirukanPerintah(String jalur) {
    final uri = Uri.parse('http://x$jalur');
    final q = uri.queryParameters;
    final m = mobilContoh;
    setState(() {
      switch (uri.path) {
        case '/move':
          const nama = {
            'forward': 'maju',
            'backward': 'mundur',
            'left': 'belok kiri',
            'right': 'belok kanan',
          };
          var arah = nama[q['dir']] ?? 'berhenti';
          if (arah == 'maju' && m['obstacle'] == true) arah = 'berhenti';
          m['move'] = arah;
          if (m['autoSpray'] == true) {
            m['pump'] = arah == 'maju' || arah == 'mundur';
          }
        case '/pump':
          final s = q['state'];
          if (s == 'on' || s == 'dose') m['pump'] = true;
          if (s == 'off') m['pump'] = false;
          if (s == 'auto') m['autoSpray'] = q['on'] == '1';
          if (s == 'dose') {
            final ms = int.tryParse(q['ms'] ?? '') ?? 1000;
            Future.delayed(Duration(milliseconds: ms), () {
              if (mounted && modeContoh) setState(() => m['pump'] = false);
            });
          }
        case '/servo':
          if (q.containsKey('auto')) m['servoAuto'] = q['auto'] == '1';
          final pos = q['pos'];
          if (pos != null) {
            m['servoAuto'] = false;
            m['servo'] = pos == 'kiri' ? 150 : pos == 'kanan' ? 30 : 90;
          }
        case '/speed':
          m['speed'] = int.tryParse(q['val'] ?? '') ?? m['speed'];
      }
    });
  }

  /// Saat tab Remote terbuka: status mobil diperbarui tiap 0,7 detik.
  bool sedangDetak = false;
  Future<void> detakRemote() async {
    if (halaman != 4 || pembuka) return;
    if (modeContoh) {
      // Mode Contoh: jarak berubah seolah mobil mendekati halangan
      final m = mobilContoh;
      double jarak = (m['distance'] as num).toDouble();
      if (m['move'] == 'maju') {
        jarak = math.max(22.0, jarak - 7);
      } else if (jarak < 120) {
        jarak = math.min(120.0, jarak + 4);
      }
      setState(() {
        m['distance'] = jarak;
        m['slow'] = jarak <= jarakPelan;
        m['obstacle'] = jarak <= jarakRem;
        if (m['obstacle'] == true && m['move'] == 'maju') {
          m['move'] = 'berhenti';
          if (m['autoSpray'] == true) m['pump'] = false;
        }
      });
      return;
    }
    if (mobil == null || sedangDetak) return;
    sedangDetak = true;
    try {
      final isi = await ambilTeks('$alamatMobil/status')
          .timeout(const Duration(milliseconds: 1500));
      final data = jsonDecode(isi) as Map<String, dynamic>;
      if (mounted) setState(() => mobil = data);
    } catch (_) {
      // dibiarkan: periksaMobil() yang memutuskan mobil terputus
    }
    sedangDetak = false;
  }

  /// Tombol arah ditahan: perintah diulang tiap 0,25 detik (mobil berhenti
  /// sendiri bila 0,6 detik tidak ada perintah, lihat COMMAND_TIMEOUT_MS).
  void mulaiGerak(String arah) {
    HapticFeedback.lightImpact();
    arahTekan = arah;
    perintahMobil('/move?dir=$arah');
    timerGerak?.cancel();
    timerGerak = Timer.periodic(const Duration(milliseconds: 250), (_) {
      final a = arahTekan;
      if (a != null) perintahMobil('/move?dir=$a');
    });
    setState(() {});
  }

  void hentiGerak() {
    timerGerak?.cancel();
    timerGerak = null;
    if (arahTekan == null) return;
    arahTekan = null;
    perintahMobil('/move?dir=stop');
    setState(() {});
  }

  void tombolStop() {
    HapticFeedback.mediumImpact();
    timerGerak?.cancel();
    arahTekan = null;
    perintahMobil('/move?dir=stop');
    perintahMobil('/pump?state=off');
  }

  // ================== TANGKI (PERKIRAAN) ==================

  /// Kapasitas tangki (liter) yang diisi pengguna. Mobil tidak punya sensor tangki.
  double? get kapasitasTangki {
    if (modeContoh) return 1.0;
    final k = simpanan['tangki'];
    return k is num && k > 0 ? k.toDouble() : null;
  }

  /// Sisa air = kapasitas - air yang dipompa sejak tangki terakhir diisi.
  double? get sisaTangki {
    final kapasitas = kapasitasTangki;
    if (kapasitas == null) return null;
    if (modeContoh) return 0.6;
    final total = laporanAktif.$1?['airTotal'];
    final awal = simpanan['airSaatIsi'];
    if (total is! num || awal is! num) return null;
    final terpakai = math.max(0.0, total.toDouble() - awal.toDouble());
    return math.max(0.0, kapasitas - terpakai);
  }

  void tangkiDiisi() {
    final total = laporanAktif.$1?['airTotal'];
    if (modeContoh) {
      pesan('Mode Contoh: tangki dianggap penuh.');
      return;
    }
    if (total is! num) {
      pesan('Mobil belum terbaca. Sambungkan mobil dulu.');
      return;
    }
    setState(() => simpanan['airSaatIsi'] = total.toDouble());
    simpan();
    pesan('Tangki dicatat penuh.');
  }

  // ================== CATAT PENGUJIAN ==================

  Map<String, dynamic>? get ujiJalan {
    final u = simpanan['ujiJalan'];
    return u is Map<String, dynamic> ? u : null;
  }

  List<Map<String, dynamic>> get daftarUji {
    if (modeContoh) return ujiContoh();
    final u = simpanan['uji'];
    if (u is! List) return [];
    return u.whereType<Map<String, dynamic>>().toList();
  }

  List<Map<String, dynamic>> ujiContoh() {
    final h = DateTime.now();
    Map<String, dynamic> satu(int no, int hari, int awal, int akhir, int detik,
            double liter) =>
        {
          'no': no,
          'mulai': DateTime(h.year, h.month, h.day - hari, 16, 30)
              .millisecondsSinceEpoch,
          'selesai': DateTime(h.year, h.month, h.day - hari, 16, 34)
              .millisecondsSinceEpoch,
          'awal': awal,
          'akhir': akhir,
          'detik': detik,
          'liter': liter,
          'catatan': 'contoh',
        };
    return [
      satu(3, 0, 44, 63, 40, 0.4),
      satu(2, 1, 45, 66, 45, 0.5),
      satu(1, 2, 46, 64, 38, 0.4),
    ];
  }

  double? get airTotalSekarang {
    final t = laporanAktif.$1?['airTotal'];
    return t is num ? t.toDouble() : null;
  }

  void mulaiUji() {
    if (modeContoh) {
      pesan('Matikan Mode Contoh untuk mencatat uji sungguhan.');
      return;
    }
    final persen = persenTanah;
    if (persen == null) {
      pesan('Belum ada data kelembapan tanah.');
      return;
    }
    final daftar = daftarUji;
    final no = daftar.isEmpty
        ? 1
        : daftar.map((u) => (u['no'] as num?)?.toInt() ?? 0).reduce(math.max) +
            1;
    setState(() => simpanan['ujiJalan'] = {
          'no': no,
          'mulai': DateTime.now().millisecondsSinceEpoch,
          'awal': persen.round(),
          'airAwal': airTotalSekarang,
        });
    simpan();
  }

  /// Air & lama semprot selama uji, dihitung dari catatan air mobil.
  (double?, int?) hasilUjiSementara() {
    final u = ujiJalan;
    if (u == null) return (null, null);
    final awal = u['airAwal'];
    final kini = airTotalSekarang;
    if (awal is! num || kini == null) return (null, null);
    final liter = math.max(0.0, kini - awal.toDouble());
    final debit = laporanAktif.$1?['debit'];
    final detik = debit is num && debit > 0
        ? (liter * 1000 / debit * 60).round()
        : null;
    return (liter, detik);
  }

  void selesaiUji() {
    final u = ujiJalan;
    final persen = persenTanah;
    if (u == null) return;
    final (liter, detik) = hasilUjiSementara();
    final daftar = [
      {
        'no': u['no'],
        'mulai': u['mulai'],
        'selesai': DateTime.now().millisecondsSinceEpoch,
        'awal': u['awal'],
        'akhir': persen?.round(),
        'detik': detik,
        'liter': liter,
        'catatan': catatanUji.text.trim(),
      },
      ...daftarUji,
    ];
    setState(() {
      simpanan['uji'] = daftar;
      simpanan.remove('ujiJalan');
      catatanUji.clear();
    });
    simpan();
    pesan('Uji ${u['no']} disimpan.');
  }

  void batalUji() {
    setState(() => simpanan.remove('ujiJalan'));
    simpan();
  }

  void hapusUji(Map<String, dynamic> uji) {
    if (modeContoh) return;
    setState(() => simpanan['uji'] = [
          for (final u in daftarUji)
            if (u['mulai'] != uji['mulai']) u
        ]);
    simpan();
  }

  // ================== BERKAS: PDF & EKSPOR ==================

  /// Menyimpan berkas di folder sementara lalu mengirim / membukanya.
  Future<bool> bagikanBerkas(Uint8List isi, String nama, String jenis,
      {String aksi = 'bagikanBerkas',
      String? teks,
      String? judul,
      String? paket,
      String awalanLama = ''}) async {
    final folder = await kanalNotif.invokeMethod<String>('folderCache');
    if (folder == null) throw Exception('folder cache tidak ada');
    if (awalanLama.isNotEmpty) {
      // hapus berkas lama agar memori HP tidak penuh
      try {
        for (final f in Directory(folder).listSync()) {
          if (f is File && f.path.contains(awalanLama)) f.deleteSync();
        }
      } catch (_) {}
    }
    final berkas = File('$folder/$nama');
    await berkas.writeAsBytes(isi, flush: true);
    final berhasil = await kanalNotif.invokeMethod<bool>(aksi, {
      'path': berkas.path,
      'jenis': jenis,
      if (teks != null) 'teks': teks,
      if (judul != null) 'judul': judul,
      if (paket != null) 'paket': paket,
    });
    return berhasil == true;
  }

  String get stempelWaktu {
    final w = DateTime.now();
    return '${w.year}${duaAngka(w.month)}${duaAngka(w.day)}_'
        '${duaAngka(w.hour)}${duaAngka(w.minute)}';
  }

  /// Membuat laporan PDF lalu membuka atau mengirimnya (paket = aplikasi tujuan).
  Future<void> laporanPdf(String aksi, {String? paket}) async {
    pesan('Membuat laporan PDF...');
    try {
      final isi = await buatPdf();
      final berhasil = await bagikanBerkas(
        isi,
        'Laporan_BU_TANI_$stempelWaktu.pdf',
        'application/pdf',
        aksi: aksi,
        teks: aksi == 'bagikanBerkas' ? pesanPengantar() : null,
        judul: 'Laporan BU TANI',
        paket: paket,
        awalanLama: 'Laporan_BU_TANI_',
      );
      if (!berhasil) {
        pesan(aksi == 'bukaBerkas'
            ? 'Tidak ada aplikasi pembaca PDF. Pakai "Kirim".'
            : 'PDF gagal dibagikan.');
      }
    } catch (e) {
      debugPrint('PDF gagal: $e');
      pesan('Gagal membuat laporan PDF.');
    }
  }

  Future<void> bagikanTeks({String? paket}) async {
    try {
      await kanalNotif.invokeMethod<void>(
          'bagikan', {'teks': teksLaporan(), if (paket != null) 'paket': paket});
    } on PlatformException catch (e) {
      debugPrint('Bagikan gagal: $e');
    }
  }

  // ---------- ekspor data ----------

  static const Map<String, String> namaData = {
    'tanah': 'Kelembapan tanah',
    'siram': 'Riwayat siram',
    'air': 'Pemakaian air',
    'uji': 'Catatan uji',
    'cuaca': 'Cuaca',
  };

  static const Map<String, String> namaRentang = {
    '1': 'Hari ini',
    '7': '7 hari',
    '30': '30 hari',
    'semua': 'Semua',
  };

  bool dalamRentang(DateTime? w) {
    if (w == null || eksporRentang == 'semua') return true;
    final kini = DateTime.now();
    if (eksporRentang == '1') return samaHari(w, kini);
    final hari = int.parse(eksporRentang);
    return kini.difference(w) <= Duration(days: hari);
  }

  String waktuEkspor(DateTime w) =>
      '${w.year}-${duaAngka(w.month)}-${duaAngka(w.day)} ${jamMenit(w)}';

  /// Data tanah lengkap: catatan di HP digabung dengan kiriman 12 jam terakhir.
  List<CatatanTanah> semuaDataTanah() {
    if (modeContoh) {
      return [
        for (final t in riwayatContoh())
          CatatanTanah(t.waktu, t.persen, 3200 - t.persen * 20, t.persen < contohKb)
      ];
    }
    final hasil = <int, CatatanTanah>{
      for (final c in riwayatHp) c.waktu.millisecondsSinceEpoch ~/ 1000: c
    };
    for (final t in riwayat) {
      final kunci = t.waktu.millisecondsSinceEpoch ~/ 1000;
      hasil.putIfAbsent(
          kunci, () => CatatanTanah(t.waktu, t.persen, 0, t.persen < batasKering));
    }
    final daftar = hasil.values.toList()
      ..sort((a, b) => a.waktu.compareTo(b.waktu));
    return daftar;
  }

  /// Tabel satu jenis data: baris pertama = judul kolom.
  List<List<Object?>> tabelEkspor(String jenis) {
    switch (jenis) {
      case 'tanah':
        return [
          ['waktu', 'tanah_persen', 'adc', 'status'],
          for (final c in semuaDataTanah().reversed)
            if (dalamRentang(c.waktu))
              [waktuEkspor(c.waktu), c.persen, c.adc == 0 ? null : c.adc,
                c.kering ? 'Kering' : 'Aman'],
        ];
      case 'siram':
        return [
          ['mulai', 'lama_detik', 'air_liter'],
          for (final s in daftarSesi())
            if (dalamRentang(s.mulai))
              [s.mulai == null ? '-' : waktuEkspor(s.mulai!), s.detik, s.liter],
        ];
      case 'air':
        final kini = DateTime.now();
        return [
          ['tanggal', 'air_liter'],
          for (final (t, l) in airTujuhHari(laporanAktif.$1))
            if (dalamRentang(tanggalDariKodeLengkap(t, kini)))
              ['${tanggalDariKode(t)}/${kini.year}', l],
        ];
      case 'uji':
        return [
          ['no', 'mulai', 'selesai', 'awal_persen', 'akhir_persen',
            'lama_semprot_detik', 'air_liter', 'catatan'],
          for (final u in daftarUji)
            if (dalamRentang(waktuMs(u['mulai'])))
              [
                u['no'],
                waktuMs(u['mulai']) == null ? '-' : waktuEkspor(waktuMs(u['mulai'])!),
                waktuMs(u['selesai']) == null ? '-' : waktuEkspor(waktuMs(u['selesai'])!),
                u['awal'], u['akhir'], u['detik'], u['liter'], u['catatan'] ?? '',
              ],
        ];
      default: // cuaca: prakiraan BMKG yang sedang tersimpan
        return [
          ['waktu', 'cuaca', 'suhu_c', 'kelembapan_udara_persen'],
          for (final c in modeContoh ? cuacaContoh() : cuaca)
            [waktuEkspor(c.waktu), c.keterangan, c.suhu, c.kelembapan],
        ];
    }
  }

  DateTime? waktuMs(Object? ms) =>
      ms is num ? DateTime.fromMillisecondsSinceEpoch(ms.toInt()) : null;

  DateTime tanggalDariKodeLengkap(String t, DateTime kini) {
    final b = t.split('-'); // "12-24" = bulan-tanggal
    if (b.length != 2) return kini;
    var w = DateTime(kini.year, int.tryParse(b[0]) ?? 1, int.tryParse(b[1]) ?? 1);
    if (w.isAfter(kini)) w = DateTime(kini.year - 1, w.month, w.day);
    return w;
  }

  String selCsv(Object? v) {
    if (v == null) return '';
    final s = v is double ? v.toStringAsFixed(2) : v.toString();
    return s.contains(',') || s.contains('"') || s.contains('\n')
        ? '"${s.replaceAll('"', '""')}"'
        : s;
  }

  Uint8List buatCsv(List<String> jenis) {
    final b = StringBuffer();
    for (final j in jenis) {
      if (jenis.length > 1) b.writeln('# ${namaData[j]}');
      for (final baris in tabelEkspor(j)) {
        b.writeln(baris.map(selCsv).join(','));
      }
      b.writeln();
    }
    // BOM agar huruf terbaca benar saat dibuka di Excel
    return Uint8List.fromList([0xEF, 0xBB, 0xBF, ...utf8.encode(b.toString())]);
  }

  /// Berkas Excel (.xlsx) sederhana: satu lembar untuk setiap jenis data.
  Uint8List buatXlsx(List<String> jenis) {
    String aman(String s) => s
        .replaceAll('&', '&amp;')
        .replaceAll('<', '&lt;')
        .replaceAll('>', '&gt;')
        .replaceAll('"', '&quot;');
    String kolom(int i) {
      var s = '';
      var n = i + 1;
      while (n > 0) {
        final sisa = (n - 1) % 26;
        s = String.fromCharCode(65 + sisa) + s;
        n = (n - 1) ~/ 26;
      }
      return s;
    }

    final arsip = zip.Archive();
    void tambah(String nama, String isi) {
      final bytes = utf8.encode(isi);
      arsip.addFile(zip.ArchiveFile(nama, bytes.length, bytes));
    }

    const kepala = '<?xml version="1.0" encoding="UTF-8" standalone="yes"?>';
    const nsUtama = 'http://schemas.openxmlformats.org/spreadsheetml/2006/main';
    const nsRel =
        'http://schemas.openxmlformats.org/officeDocument/2006/relationships';
    final jenisIsi = StringBuffer(
        '$kepala<Types xmlns="http://schemas.openxmlformats.org/package/2006/content-types">'
        '<Default Extension="rels" ContentType="application/vnd.openxmlformats-package.relationships+xml"/>'
        '<Default Extension="xml" ContentType="application/xml"/>'
        '<Override PartName="/xl/workbook.xml" ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.sheet.main+xml"/>');
    final lembar = StringBuffer();
    final relasi = StringBuffer();
    for (int i = 0; i < jenis.length; i++) {
      final n = i + 1;
      jenisIsi.write('<Override PartName="/xl/worksheets/sheet$n.xml" '
          'ContentType="application/vnd.openxmlformats-officedocument.spreadsheetml.worksheet+xml"/>');
      lembar.write('<sheet name="${aman(namaData[jenis[i]]!)}" sheetId="$n" r:id="rId$n"/>');
      relasi.write('<Relationship Id="rId$n" '
          'Type="$nsRel/worksheet" Target="worksheets/sheet$n.xml"/>');

      final isi = StringBuffer('$kepala<worksheet xmlns="$nsUtama"><sheetData>');
      final tabel = tabelEkspor(jenis[i]);
      for (int r = 0; r < tabel.length; r++) {
        isi.write('<row r="${r + 1}">');
        for (int c = 0; c < tabel[r].length; c++) {
          final v = tabel[r][c];
          if (v == null) continue;
          final ref = '${kolom(c)}${r + 1}';
          if (v is num) {
            isi.write('<c r="$ref"><v>$v</v></c>');
          } else {
            isi.write('<c r="$ref" t="inlineStr"><is><t>${aman(v.toString())}</t></is></c>');
          }
        }
        isi.write('</row>');
      }
      isi.write('</sheetData></worksheet>');
      tambah('xl/worksheets/sheet$n.xml', isi.toString());
    }
    jenisIsi.write('</Types>');
    tambah('[Content_Types].xml', jenisIsi.toString());
    tambah('_rels/.rels',
        '$kepala<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">'
        '<Relationship Id="rId1" Type="$nsRel/officeDocument" Target="xl/workbook.xml"/>'
        '</Relationships>');
    tambah('xl/workbook.xml',
        '$kepala<workbook xmlns="$nsUtama" xmlns:r="$nsRel"><sheets>$lembar</sheets></workbook>');
    tambah('xl/_rels/workbook.xml.rels',
        '$kepala<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">'
        '$relasi</Relationships>');
    final List<int>? hasil = zip.ZipEncoder().encode(arsip);
    return Uint8List.fromList(hasil ?? <int>[]);
  }

  List<String> get eksporTerpilih =>
      [for (final j in namaData.keys) if (eksporData.contains(j)) j];

  String get namaEkspor => 'bu-tani-data.${eksporExcel ? 'xlsx' : 'csv'}';

  Future<void> eksporSekarang() async {
    final jenis = eksporTerpilih;
    if (jenis.isEmpty) {
      pesan('Pilih minimal satu data.');
      return;
    }
    try {
      await muatRiwayatHp();
      final excel = eksporExcel;
      final isi = excel ? buatXlsx(jenis) : buatCsv(jenis);
      final berhasil = await bagikanBerkas(
        isi,
        'bu-tani-data_$stempelWaktu.${excel ? 'xlsx' : 'csv'}',
        excel
            ? 'application/vnd.openxmlformats-officedocument.spreadsheetml.sheet'
            : 'text/csv',
        teks: 'Data BU TANI (${namaRentang[eksporRentang]}): '
            '${jenis.map((j) => namaData[j]).join(', ')}',
        judul: 'Data BU TANI',
        awalanLama: 'bu-tani-data_',
      );
      if (!berhasil) pesan('Berkas gagal dibagikan.');
    } catch (e) {
      debugPrint('Ekspor gagal: $e');
      pesan('Gagal membuat berkas ekspor.');
    }
  }

  // ================== BANTUAN TAMPILAN ==================

  static const List<BoxShadow> bayangan = [
    BoxShadow(color: Color(0x120E4D36), blurRadius: 18, offset: Offset(0, 6)),
  ];

  String jamTitik(DateTime w) => '${duaAngka(w.hour)}.${duaAngka(w.minute)}';

  String lamaPendek(int detik) => detik < 60
      ? '$detik dtk'
      : '${detik ~/ 60} mnt${detik % 60 == 0 ? '' : ' ${detik % 60} dtk'}';

  /// 0,05 L / 2,4 L (koma sebagai pemisah desimal)
  String liter(Object? l) {
    if (l is! num) return '--';
    final v = l.toDouble();
    if (v == 0) return '0 L';
    final s = v < 1 ? v.toStringAsFixed(2) : v.toStringAsFixed(1);
    return '${s.replaceAll('.', ',')} L';
  }

  /// 3200 -> "3.200"
  String angkaTitik(int n) => n >= 1000
      ? '${n ~/ 1000}.${(n % 1000).toString().padLeft(3, '0')}'
      : '$n';

  static const List<String> hariPendek = [
    'Sen', 'Sel', 'Rab', 'Kam', 'Jum', 'Sab', 'Min'
  ];

  Widget kartu({
    required Widget child,
    EdgeInsets padding = const EdgeInsets.all(15),
    Color warna = Colors.white,
    VoidCallback? onTap,
    VoidCallback? onLongPress,
    double radius = 22,
  }) {
    return Container(
      decoration: BoxDecoration(
        color: warna,
        borderRadius: BorderRadius.circular(radius),
        boxShadow: warna == Colors.white ? bayangan : null,
      ),
      child: Material(
        color: Colors.transparent,
        borderRadius: BorderRadius.circular(radius),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          onTap: onTap,
          onLongPress: onLongPress,
          child: Padding(padding: padding, child: child),
        ),
      ),
    );
  }

  Widget pil(String teks,
      {Color latar = warnaHijauMuda,
      Color warna = warnaHijauTua,
      IconData? ikon,
      double ukuran = 12}) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
      decoration: BoxDecoration(
          color: latar, borderRadius: BorderRadius.circular(20)),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (ikon != null) ...[
            Icon(ikon, size: ukuran + 2, color: warna),
            const SizedBox(width: 4),
          ],
          Flexible(
            child: Text(teks,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                    fontSize: ukuran,
                    fontWeight: FontWeight.w700,
                    color: warna)),
          ),
        ],
      ),
    );
  }

  Widget pilContoh([String teks = 'Data contoh']) => pil(teks,
      latar: const Color(0xFFFFE08A), warna: const Color(0xFF5A3E00));

  Widget tandaContohAbu() => pil('Data contoh',
      latar: const Color(0xFFEEF2EA), warna: warnaTeks2);

  Widget kotakIkon(IconData ikon, Color warna,
      {double ukuran = 44, Color? latar}) {
    return Container(
      width: ukuran,
      height: ukuran,
      decoration: BoxDecoration(
        color: latar ?? warna.withValues(alpha: 0.14),
        borderRadius: BorderRadius.circular(ukuran * 0.3),
      ),
      child: Icon(ikon, color: warna, size: ukuran * 0.5),
    );
  }

  Widget judulKartu(String teks, {Widget? kanan}) {
    return Row(
      children: [
        Expanded(
          child: Text(teks,
              style:
                  const TextStyle(fontSize: 17, fontWeight: FontWeight.w800)),
        ),
        if (kanan != null) kanan,
      ],
    );
  }

  /// Tombol besar hijau tua. aksi null = tidak bisa ditekan.
  Widget tombolGelap(String teks, IconData ikon, VoidCallback? aksi,
      {bool ikonKanan = false, Color warna = warnaHijauTua}) {
    final isi = [
      if (!ikonKanan) ...[
        Icon(ikon, color: Colors.white),
        const SizedBox(width: 10),
      ],
      Text(teks,
          style: const TextStyle(
              fontSize: 17, fontWeight: FontWeight.w800, color: Colors.white)),
      if (ikonKanan) ...[
        const SizedBox(width: 8),
        Icon(ikon, color: Colors.white),
      ],
    ];
    return Opacity(
      opacity: aksi == null ? 0.4 : 1,
      child: Container(
        height: 50,
        decoration: BoxDecoration(
          color: warna,
          borderRadius: BorderRadius.circular(20),
          boxShadow: [
            BoxShadow(
                color: warna.withValues(alpha: 0.3),
                blurRadius: 22,
                offset: const Offset(0, 10)),
          ],
        ),
        child: Material(
          color: Colors.transparent,
          borderRadius: BorderRadius.circular(20),
          clipBehavior: Clip.antiAlias,
          child: InkWell(
            onTap: aksi,
            child: Row(
                mainAxisAlignment: MainAxisAlignment.center, children: isi),
          ),
        ),
      ),
    );
  }

  Widget tombolGaris(String teks, IconData ikon, VoidCallback aksi) {
    return Container(
      height: 50,
      decoration: BoxDecoration(
        color: Colors.white,
        borderRadius: BorderRadius.circular(20),
        border: Border.all(color: const Color(0xFFBDEBCB), width: 2),
      ),
      child: Material(
        color: Colors.transparent,
        borderRadius: BorderRadius.circular(20),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          onTap: aksi,
          child: Row(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              Icon(ikon, color: warnaHijauTua),
              const SizedBox(width: 10),
              Flexible(
                child: Text(teks,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(
                        fontSize: 16,
                        fontWeight: FontWeight.w800,
                        color: warnaHijauTua)),
              ),
            ],
          ),
        ),
      ),
    );
  }

  /// Kepala halaman berwarna dengan tepi bawah bergelombang.
  Widget kepalaGelombang(
      {required List<Color> warna, required Widget child, double gelombang = 24}) {
    final atas = MediaQuery.of(context).padding.top;
    return Stack(
      children: [
        Positioned.fill(
          child: ClipPath(
            clipper: PotongGelombang(gelombang, geser: true),
            child: ColoredBox(color: warna.first.withValues(alpha: 0.35)),
          ),
        ),
        Padding(
          padding: const EdgeInsets.only(bottom: 12),
          child: ClipPath(
            clipper: PotongGelombang(gelombang),
            child: Container(
              width: double.infinity,
              decoration: BoxDecoration(
                gradient: LinearGradient(
                  begin: Alignment.topCenter,
                  end: Alignment.bottomCenter,
                  colors: warna,
                ),
              ),
              padding: EdgeInsets.fromLTRB(18, atas + 10, 18, gelombang + 14),
              child: child,
            ),
          ),
        ),
      ],
    );
  }

  Widget avatarMaskot(double d) {
    return Container(
      width: d,
      height: d,
      decoration: const BoxDecoration(
        color: Colors.white,
        shape: BoxShape.circle,
        boxShadow: [BoxShadow(color: Color(0x22000000), blurRadius: 6)],
      ),
      child: const ClipOval(
        child: SizedBox.expand(child: CustomPaint(painter: LukisanMaskot())),
      ),
    );
  }

  Widget tandaLangsung({bool gelap = false}) {
    final hidup = modeContoh || arusTerhubung;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
      decoration: BoxDecoration(
        color: gelap
            ? Colors.white.withValues(alpha: 0.18)
            : hidup
                ? warnaHijauMuda
                : const Color(0xFFEEF2EA),
        borderRadius: BorderRadius.circular(20),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Container(
            width: 9,
            height: 9,
            decoration: BoxDecoration(
              shape: BoxShape.circle,
              color: hidup ? const Color(0xFF22C55E) : warnaAbu,
              boxShadow: hidup
                  ? const [
                      BoxShadow(color: Color(0x5522C55E), spreadRadius: 3)
                    ]
                  : null,
            ),
          ),
          const SizedBox(width: 7),
          Text(hidup ? 'LANGSUNG' : 'OFFLINE',
              style: TextStyle(
                  fontSize: 12,
                  fontWeight: FontWeight.w800,
                  letterSpacing: 0.5,
                  color: gelap
                      ? Colors.white
                      : hidup
                          ? warnaHijauTua
                          : warnaTeks2)),
        ],
      ),
    );
  }

  Widget pesanOk(String teks) {
    return Container(
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
          color: const Color(0xFFE3F4E8),
          borderRadius: BorderRadius.circular(18)),
      child: Row(
        children: [
          const Icon(Icons.check_circle, color: warnaHijau),
          const SizedBox(width: 10),
          Expanded(
              child: Text(teks,
                  style: const TextStyle(
                      fontWeight: FontWeight.w700, color: warnaHijauTua))),
        ],
      ),
    );
  }

  /// Menunggu alat tanah membaca perintah (alat memeriksa tiap 15 detik).
  Widget pesanTunggu(DateTime dikirim, VoidCallback kirimUlang) {
    final lama = DateTime.now().difference(dikirim) > const Duration(seconds: 60);
    if (lama) {
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          const Text(
            'Alat belum menjawab. Pastikan alat tanah menyala dan tersambung '
            'ke WiFi rumah, lalu kirim ulang.',
            style: TextStyle(color: warnaMerahTua, fontWeight: FontWeight.w700),
          ),
          const SizedBox(height: 10),
          tombolGelap('Kirim ulang', Icons.refresh, kirimUlang),
        ],
      );
    }
    return Container(
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
          color: const Color(0xFFE3F1FB),
          borderRadius: BorderRadius.circular(18)),
      child: const Row(
        children: [
          SizedBox(
              width: 20,
              height: 20,
              child: CircularProgressIndicator(strokeWidth: 2.5)),
          SizedBox(width: 12),
          Expanded(
            child: Text('Dikirim. Menunggu alat menyimpan (±15 detik)...',
                style: TextStyle(fontWeight: FontWeight.w700)),
          ),
        ],
      ),
    );
  }

  Future<void> konfirmasi(String judul, String isi, VoidCallback ya) async {
    final setuju = await showDialog<bool>(
      context: context,
      builder: (c) => AlertDialog(
        title: Text(judul),
        content: Text(isi),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(c, false),
              child: const Text('Tidak')),
          FilledButton(
              onPressed: () => Navigator.pop(c, true), child: const Text('Ya')),
        ],
      ),
    );
    if (setuju == true) ya();
  }

  /// Membuka halaman tambahan yang ikut diperbarui saat data berubah.
  Future<void> buka(Widget Function(BuildContext c) isi) {
    return Navigator.of(context).push(MaterialPageRoute<void>(
      builder: (_) => ValueListenableBuilder<int>(
        valueListenable: detak,
        builder: (c, _, __) => isi(c),
      ),
    ));
  }

  /// Kerangka halaman tambahan: kepala hijau bergelombang + tombol kembali.
  Widget halamanAnak(BuildContext c, String judul,
      {Widget? kanan, required List<Widget> isi}) {
    return AnnotatedRegion<SystemUiOverlayStyle>(
      value: SystemUiOverlayStyle.light
          .copyWith(statusBarColor: Colors.transparent),
      child: Scaffold(
        backgroundColor: warnaLatar,
        body: ListView(
          padding: const EdgeInsets.only(bottom: 30),
          children: [
            kepalaGelombang(
              warna: const [Color(0xFF2FA36A), Color(0xFF0E5A3F)],
              child: Row(
                children: [
                  GestureDetector(
                    onTap: () => Navigator.pop(c),
                    child: Container(
                      width: 42,
                      height: 42,
                      decoration: BoxDecoration(
                        color: Colors.white.withValues(alpha: 0.2),
                        borderRadius: BorderRadius.circular(14),
                      ),
                      child: const Icon(Icons.chevron_left,
                          color: Colors.white, size: 28),
                    ),
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: Text(judul,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                            fontSize: 24,
                            fontWeight: FontWeight.w800,
                            color: Colors.white)),
                  ),
                  if (kanan != null) kanan,
                ],
              ),
            ),
            Transform.translate(
              offset: const Offset(0, -8),
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 16),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: isi,
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  // ================== KERANGKA UTAMA ==================

  @override
  Widget build(BuildContext context) {
    if (pembuka) return layarPembuka();
    return AnnotatedRegion<SystemUiOverlayStyle>(
      value: SystemUiOverlayStyle.light.copyWith(
        statusBarColor: Colors.transparent,
        systemNavigationBarColor: warnaLatar,
        systemNavigationBarIconBrightness: Brightness.dark,
      ),
      child: Scaffold(
        backgroundColor: warnaLatar,
        extendBody: true,
        body: IndexedStack(
          index: halaman,
          children: [
            halamanBeranda(),
            halamanTanah(),
            halamanCuaca(),
            halamanSiram(),
            halamanRemote(),
          ],
        ),
        bottomNavigationBar: navBawah(),
      ),
    );
  }

  void pindahHalaman(int i) {
    if (halaman == 4 && i != 4) hentiGerak();
    setState(() => halaman = i);
  }

  /// Menu bawah melayang (Beranda, Tanah, Cuaca, Siram, Remote).
  Widget navBawah() {
    const item = [
      (Icons.home_outlined, Icons.home_rounded, 'Beranda'),
      (Icons.eco_outlined, Icons.eco, 'Tanah'),
      (Icons.cloud_outlined, Icons.cloud, 'Cuaca'),
      (Icons.water_drop_outlined, Icons.water_drop, 'Siram'),
      (Icons.sports_esports_outlined, Icons.sports_esports, 'Remote'),
    ];
    final titikMerah = !modeContoh && persenTanah != null && tanahKering;
    return SafeArea(
      top: false,
      child: Container(
        margin: const EdgeInsets.fromLTRB(12, 0, 12, 8),
        height: 62,
        decoration: BoxDecoration(
          color: Colors.white,
          borderRadius: BorderRadius.circular(35),
          boxShadow: const [
            BoxShadow(
                color: Color(0x29082820), blurRadius: 30, offset: Offset(0, 10)),
          ],
        ),
        child: Row(
          children: [
            for (int i = 0; i < item.length; i++)
              Expanded(
                child: InkWell(
                  borderRadius: BorderRadius.circular(30),
                  onTap: () => pindahHalaman(i),
                  child: Column(
                    mainAxisAlignment: MainAxisAlignment.center,
                    children: [
                      AnimatedContainer(
                        duration: const Duration(milliseconds: 200),
                        width: 52,
                        height: 30,
                        alignment: Alignment.center,
                        decoration: BoxDecoration(
                          color: halaman == i
                              ? const Color(0xFFBDEBCB)
                              : Colors.transparent,
                          borderRadius: BorderRadius.circular(15),
                        ),
                        child: Badge(
                          isLabelVisible: i == 1 && titikMerah,
                          smallSize: 9,
                          backgroundColor: warnaMerah,
                          child: Icon(
                            halaman == i ? item[i].$2 : item[i].$1,
                            color: halaman == i ? warnaHijauTua : warnaTeks2,
                            size: 23,
                          ),
                        ),
                      ),
                      const SizedBox(height: 3),
                      Text(item[i].$3,
                          style: TextStyle(
                              fontSize: 11.5,
                              fontWeight: halaman == i
                                  ? FontWeight.w800
                                  : FontWeight.w600,
                              color:
                                  halaman == i ? warnaHijauTua : warnaTeks2)),
                    ],
                  ),
                ),
              ),
          ],
        ),
      ),
    );
  }

  // ================== 1. PEMBUKA ==================

  Widget layarPembuka() {
    return AnnotatedRegion<SystemUiOverlayStyle>(
      value: SystemUiOverlayStyle.dark
          .copyWith(statusBarColor: Colors.transparent),
      child: Scaffold(
        body: Container(
          decoration: const BoxDecoration(
            gradient: LinearGradient(
              begin: Alignment.topCenter,
              end: Alignment.bottomCenter,
              colors: [Color(0xFFB9E8CF), Color(0xFFE9F6E4), Color(0xFFF4F8EE)],
              stops: [0, 0.55, 1],
            ),
          ),
          child: SafeArea(
            child: LayoutBuilder(builder: (_, ukuran) {
              final lingkaran = math.min(240.0, ukuran.maxHeight * 0.3);
              return Stack(
                children: [
                  Positioned(
                    right: 40,
                    top: 24,
                    child: Container(
                      width: 64,
                      height: 64,
                      decoration: const BoxDecoration(
                        color: Color(0xFFFFE08A),
                        shape: BoxShape.circle,
                        boxShadow: [
                          BoxShadow(color: Color(0x59FFE08A), spreadRadius: 18)
                        ],
                      ),
                    ),
                  ),
                  const Positioned(
                    left: 0,
                    right: 0,
                    bottom: 90,
                    height: 150,
                    child: CustomPaint(painter: LukisanBukit()),
                  ),
                  const Positioned(
                      left: 24, bottom: 200, child: Sawi(ukuran: 64)),
                  const Positioned(
                      left: 100, bottom: 180, child: Sawi(ukuran: 76)),
                  const Positioned(
                      right: 70, bottom: 180, child: Sawi(ukuran: 76)),
                  const Positioned(
                      right: 16, bottom: 200, child: Sawi(ukuran: 64)),
                  Align(
                    alignment: const Alignment(0, -0.5),
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Container(
                          width: lingkaran,
                          height: lingkaran,
                          decoration: const BoxDecoration(
                            color: Colors.white,
                            shape: BoxShape.circle,
                            boxShadow: [
                              BoxShadow(
                                  color: Color(0x2E0E4D36),
                                  blurRadius: 50,
                                  offset: Offset(0, 20)),
                            ],
                          ),
                          child: const ClipOval(
                            child: SizedBox.expand(
                                child: CustomPaint(painter: LukisanMaskot())),
                          ),
                        ),
                        const SizedBox(height: 18),
                        const Text('Bu Tani',
                            style: TextStyle(
                                fontSize: 46,
                                fontWeight: FontWeight.w800,
                                letterSpacing: -1,
                                color: warnaHijauTua)),
                        const SizedBox(height: 6),
                        const Padding(
                          padding: EdgeInsets.symmetric(horizontal: 28),
                          child: Text(
                            'Pertanian cerdas untuk kebun sawi:\n'
                            'pantau tanah, siram dari jarak jauh.',
                            textAlign: TextAlign.center,
                            style: TextStyle(
                                fontSize: 16.5,
                                height: 1.5,
                                fontWeight: FontWeight.w500,
                                color: Color(0xFF2F5A49)),
                          ),
                        ),
                      ],
                    ),
                  ),
                  Positioned(
                    left: 24,
                    right: 24,
                    bottom: 28,
                    child: tombolGelap('Mulai', Icons.chevron_right,
                        () => setState(() => pembuka = false),
                        ikonKanan: true),
                  ),
                ],
              );
            }),
          ),
        ),
      ),
    );
  }

  // ================== 2. BERANDA ==================

  Widget halamanBeranda() {
    final persen = persenTanah;
    final kering = persen != null && tanahKering;
    final w = DateTime.now();
    final salam = w.hour < 11
        ? 'Selamat pagi'
        : w.hour < 15
            ? 'Selamat siang'
            : w.hour < 18
                ? 'Selamat sore'
                : 'Selamat malam';
    final (sekarang, _) = cuacaSekarang();
    final (lap, _) = laporanAktif;
    final sesi = daftarSesi();
    final sesiHariIni =
        sesi.where((s) => s.mulai != null && samaHari(s.mulai!, w)).length;
    final airHariIni = lap?['airHariIni'];
    final perangkat = [alatTanahHidup, mobilHidup, internetHidup];
    final hidup = perangkat.where((p) => p).length;

    return RefreshIndicator(
      onRefresh: segarkan,
      child: ListView(
        physics: const AlwaysScrollableScrollPhysics(),
        padding: const EdgeInsets.only(bottom: 110),
        children: [
          kepalaGelombang(
            warna: kering
                ? const [Color(0xFFE24B57), Color(0xFFB2202F)]
                : const [Color(0xFF2FA36A), Color(0xFF0E5A3F)],
            child: Column(
              children: [
                Row(
                  children: [
                    avatarMaskot(48),
                    const SizedBox(width: 12),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(salam,
                              style: const TextStyle(
                                  fontSize: 13,
                                  fontWeight: FontWeight.w600,
                                  color: Color(0xFFD6F1E0))),
                          const Text('Halo, Bu Tani',
                              style: TextStyle(
                                  fontSize: 21,
                                  fontWeight: FontWeight.w800,
                                  color: Colors.white)),
                        ],
                      ),
                    ),
                    if (modeContoh)
                      GestureDetector(
                        onTap: () => konfirmasi('Matikan Mode Contoh?',
                            'Aplikasi kembali memakai data alat sungguhan.',
                            () => ubahModeContoh(false)),
                        child: pilContoh('Mode Contoh'),
                      ),
                    const SizedBox(width: 8),
                    menuAtas(),
                  ],
                ),
                const SizedBox(height: 6),
                SizedBox(
                  height: 140,
                  child: Stack(
                    alignment: Alignment.center,
                    children: [
                      Positioned(
                          left: 0,
                          bottom: 0,
                          child: Sawi(ukuran: 70, layu: kering)),
                      Positioned(
                          right: 0,
                          bottom: 0,
                          child: Sawi(ukuran: 70, layu: kering)),
                      SizedBox(
                        width: 136,
                        height: 136,
                        child: CustomPaint(
                          painter: CincinPutih(
                              persen == null ? 0.0 : persen / 100),
                          child: Center(
                            child: Column(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                Text.rich(TextSpan(children: [
                                  TextSpan(
                                      text: persen == null ? '--' : '$persen',
                                      style: const TextStyle(
                                          fontSize: 42,
                                          height: 1,
                                          fontWeight: FontWeight.w800,
                                          color: Colors.white)),
                                  const TextSpan(
                                      text: '%',
                                      style: TextStyle(
                                          fontSize: 24,
                                          fontWeight: FontWeight.w800,
                                          color: Colors.white)),
                                ])),
                                const SizedBox(height: 4),
                                Text(
                                    persen == null
                                        ? 'Belum ada data'
                                        : kering
                                            ? 'Tanah kering'
                                            : 'Tanah aman',
                                    style: const TextStyle(
                                        fontSize: 14,
                                        fontWeight: FontWeight.w700,
                                        color: Colors.white)),
                              ],
                            ),
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ],
            ),
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(18, 0, 18, 8),
            child: Row(
              children: [
                tandaLangsung(),
                const Spacer(),
                const Icon(Icons.refresh, size: 15, color: warnaTeks2),
                const SizedBox(width: 4),
                const Flexible(
                  child: Text('Tarik layar untuk memuat ulang',
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                          fontSize: 12,
                          fontWeight: FontWeight.w600,
                          color: warnaTeks2)),
                ),
              ],
            ),
          ),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 16),
            child: Column(
              children: [
                Row(
                  children: [
                    Expanded(
                      child: ubin(
                        Icons.wb_sunny_outlined,
                        warnaKuning,
                        const Color(0xFFFFF1CC),
                        'Cuaca',
                        sekarang == null ? '--' : '${sekarang.suhu}\u00B0',
                        sekarang?.keterangan ?? 'memuat...',
                        () => pindahHalaman(2),
                      ),
                    ),
                    const SizedBox(width: 12),
                    Expanded(
                      child: ubin(
                        Icons.water_drop_outlined,
                        warnaBiru,
                        const Color(0xFFDDF0FF),
                        'Air hari ini',
                        liter(airHariIni),
                        airHariIni is! num
                            ? 'belum ada'
                            : sesiHariIni > 0
                                ? '$sesiHariIni kali siram'
                                : airHariIni == 0
                                    ? 'belum siram'
                                    : 'tercatat',
                        () => pindahHalaman(3),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 12),
                Row(
                  children: [
                    Expanded(
                      child: ubin(
                        Icons.schedule,
                        warnaHijau,
                        warnaHijauMuda,
                        'Siram terakhir',
                        sesi.isEmpty
                            ? '--'
                            : sesi.first.mulai == null
                                ? 'Tercatat'
                                : namaHariPendek(sesi.first.mulai!),
                        sesi.isEmpty
                            ? 'belum ada'
                            : sesi.first.mulai == null
                                ? lamaPendek(sesi.first.detik)
                                : jamTitik(sesi.first.mulai!),
                        () => pindahHalaman(3),
                      ),
                    ),
                    const SizedBox(width: 12),
                    Expanded(
                      child: ubin(
                        Icons.memory,
                        warnaUngu,
                        const Color(0xFFECE6FF),
                        'Perangkat',
                        '$hidup',
                        'dari 3 online',
                        bukaPerangkat,
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 12),
                kartuKesimpulanRingkas(),
                const SizedBox(height: 12),
                Row(
                  children: [
                    Expanded(flex: 11, child: tombolKendalikan()),
                    const SizedBox(width: 12),
                    Expanded(
                      flex: 9,
                      child: tombolGaris(
                          'Laporan PDF', Icons.description_outlined, bukaLaporan),
                    ),
                  ],
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  String namaHariPendek(DateTime w) {
    final k = namaHariSingkat(w);
    return k.contains(',') ? namaHari[w.weekday - 1] : k;
  }

  bool get alatTanahHidup => modeContoh || dataInternetBaru;
  bool get mobilHidup =>
      modeContoh ||
      mobil != null ||
      (waktuLaporanInternet != null &&
          DateTime.now().difference(waktuLaporanInternet!) <
              const Duration(hours: 2));
  bool get internetHidup => modeContoh || internetAktif;

  Widget ubin(IconData ikon, Color warna, Color latar, String judul,
      String nilai, String sub, VoidCallback aksi) {
    return kartu(
      onTap: aksi,
      padding: const EdgeInsets.all(12),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              kotakIkon(ikon, warna, ukuran: 32, latar: latar),
              const SizedBox(width: 10),
              Expanded(
                child: Text(judul,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(
                        fontSize: 13,
                        fontWeight: FontWeight.w600,
                        color: warnaTeks2)),
              ),
            ],
          ),
          const SizedBox(height: 8),
          Row(
            crossAxisAlignment: CrossAxisAlignment.baseline,
            textBaseline: TextBaseline.alphabetic,
            children: [
              Flexible(
                child: Text(nilai,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(
                        fontSize: 20,
                        fontWeight: FontWeight.w800,
                        color: warnaTeks)),
              ),
              const SizedBox(width: 6),
              Expanded(
                child: Text(sub,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(
                        fontSize: 12,
                        fontWeight: FontWeight.w600,
                        color: warnaTeks2)),
              ),
            ],
          ),
        ],
      ),
    );
  }

  Widget menuAtas() {
    return Container(
      width: 42,
      height: 42,
      decoration: BoxDecoration(
        color: Colors.white.withValues(alpha: 0.18),
        borderRadius: BorderRadius.circular(14),
      ),
      child: PopupMenuButton<String>(
        icon: const Icon(Icons.more_vert, color: Colors.white),
        padding: EdgeInsets.zero,
        onSelected: (v) {
          switch (v) {
            case 'alat':
              bukaAlatUji();
            case 'contoh':
              ubahModeContoh(!modeContoh);
            case 'muat':
              segarkan();
            case 'notif':
              tesNotifikasi();
            case 'teks':
              bagikanTeks();
          }
        },
        itemBuilder: (_) {
          PopupMenuItem<String> satu(String v, IconData ikon, String teks) =>
              PopupMenuItem<String>(
                value: v,
                child: Row(children: [
                  Icon(ikon, color: warnaHijauTua),
                  const SizedBox(width: 12),
                  Text(teks),
                ]),
              );
          return [
            satu('alat', Icons.tune, 'Alat dan Uji'),
            satu('contoh', modeContoh ? Icons.toggle_on : Icons.toggle_off,
                modeContoh ? 'Matikan Mode Contoh' : 'Mode Contoh'),
            satu('muat', Icons.refresh, 'Muat ulang'),
            satu('notif', Icons.notifications_active_outlined,
                'Tes notifikasi'),
            satu('teks', Icons.short_text, 'Kirim ringkasan teks'),
          ];
        },
      ),
    );
  }

  Widget kartuKesimpulanRingkas() {
    final k = kesimpulan();
    return kartu(
      onTap: () => pindahHalaman(1),
      padding: const EdgeInsets.all(14),
      child: Row(
        children: [
          Container(
            width: 46,
            height: 46,
            decoration: BoxDecoration(
                color: k.warna.withValues(alpha: 0.14), shape: BoxShape.circle),
            child: Icon(k.ikon, color: k.warna),
          ),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const Text('Perlu disiram hari ini?',
                    style: TextStyle(
                        fontSize: 13,
                        fontWeight: FontWeight.w600,
                        color: warnaTeks2)),
                Text(k.jawaban,
                    style: TextStyle(
                        fontSize: 18,
                        fontWeight: FontWeight.w800,
                        color: warnaJawaban(k))),
              ],
            ),
          ),
          const Icon(Icons.chevron_right, color: warnaTeks2),
        ],
      ),
    );
  }

  Color warnaJawaban(Kesimpulan k) => k.warna == warnaHijau
      ? warnaHijauTua
      : k.warna == warnaMerah
          ? warnaMerahTua
          : k.warna;

  Widget tombolKendalikan() {
    return Container(
      height: 50,
      decoration: BoxDecoration(
        gradient: const LinearGradient(
            colors: [Color(0xFF0E4D36), Color(0xFF1E8A55)]),
        borderRadius: BorderRadius.circular(20),
        boxShadow: const [
          BoxShadow(
              color: Color(0x4D0E4D36), blurRadius: 22, offset: Offset(0, 10)),
        ],
      ),
      child: Material(
        color: Colors.transparent,
        borderRadius: BorderRadius.circular(20),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          onTap: () => pindahHalaman(4),
          child: const Row(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              Icon(Icons.sports_esports, color: Colors.white),
              SizedBox(width: 10),
              Text('Kendalikan',
                  style: TextStyle(
                      fontSize: 17,
                      fontWeight: FontWeight.w800,
                      color: Colors.white)),
            ],
          ),
        ),
      ),
    );
  }

  void bukaPerangkat() {
    showModalBottomSheet<void>(
      context: context,
      showDragHandle: true,
      backgroundColor: Colors.white,
      builder: (_) => ValueListenableBuilder<int>(
        valueListenable: detak,
        builder: (c, _, __) {
          final waktuNet = waktuLaporanInternet;
          return SafeArea(
            child: Padding(
              padding: const EdgeInsets.fromLTRB(20, 0, 20, 16),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  const Text('Perangkat',
                      style:
                          TextStyle(fontSize: 20, fontWeight: FontWeight.w800)),
                  const SizedBox(height: 10),
                  barisStatus(
                    Icons.grass,
                    'Alat tanah (ESP32-C3)',
                    modeContoh
                        ? 'Mode Contoh'
                        : dataInternetBaru
                            ? 'Kiriman terakhir: ${keteranganWaktu().toLowerCase()}'
                            : 'Tidak ada kiriman 30 menit terakhir',
                    alatTanahHidup,
                  ),
                  barisStatus(
                    Icons.agriculture,
                    'Mobil penyiram (ESP32)',
                    modeContoh
                        ? 'Mode Contoh'
                        : mobil != null
                            ? (mobilLewatRumah
                                ? 'Tersambung lewat WiFi rumah'
                                : 'Tersambung lewat WiFi "Mobil-Pemupuk"')
                            : waktuNet != null
                                ? 'Tidak terjangkau dari HP ini. Laporan internet '
                                    '${namaHariSingkat(waktuNet).toLowerCase()} ${jamTitik(waktuNet)}'
                                : 'Tidak terjangkau dari HP ini',
                    mobilHidup,
                  ),
                  barisStatus(
                    Icons.cloud_done_outlined,
                    'Internet (ntfy.sh)',
                    modeContoh
                        ? 'Mode Contoh'
                        : arusTerhubung
                            ? 'Tersambung langsung'
                            : internetAktif
                                ? 'Terhubung'
                                : 'Terputus',
                    internetHidup,
                  ),
                ],
              ),
            ),
          );
        },
      ),
    );
  }

  Widget barisStatus(IconData ikon, String nama, String ket, bool aktif) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 8),
      child: Row(
        children: [
          kotakIkon(ikon, aktif ? warnaHijau : warnaAbu, ukuran: 44),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(nama,
                    style: const TextStyle(fontWeight: FontWeight.w800)),
                Text(ket,
                    style: const TextStyle(fontSize: 12.5, color: warnaTeks2)),
              ],
            ),
          ),
          pil(aktif ? 'Online' : 'Offline',
              latar: aktif ? warnaHijauMuda : const Color(0xFFEEF2EA),
              warna: aktif ? warnaHijauTua : warnaTeks2),
        ],
      ),
    );
  }

  // ================== 3. TANAH ==================

  Widget halamanTanah() {
    final persen = persenTanah;
    final kering = persen != null && tanahKering;
    final warna = persen == null
        ? const [Color(0xFF7C9A8E), Color(0xFF4E6B60)]
        : kering
            ? const [Color(0xFFE24B57), Color(0xFFB2202F)]
            : const [Color(0xFF2FA36A), Color(0xFF0E5A3F)];
    return RefreshIndicator(
      onRefresh: segarkan,
      child: ListView(
        physics: const AlwaysScrollableScrollPhysics(),
        padding: const EdgeInsets.only(bottom: 110),
        children: [
          kepalaGelombang(
            warna: warna,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                if (kering) ...[bannerKering(persen!), const SizedBox(height: 18)],
                Row(
                  children: [
                    const Text('Kelembapan tanah',
                        style: TextStyle(
                            fontSize: 15,
                            fontWeight: FontWeight.w700,
                            color: Color(0xFFFFE9EB))),
                    const SizedBox(width: 10),
                    tandaLangsung(gelap: true),
                  ],
                ),
                Row(
                  crossAxisAlignment: CrossAxisAlignment.end,
                  children: [
                    Text.rich(TextSpan(children: [
                      TextSpan(
                          text: persen == null ? '--' : '$persen',
                          style: const TextStyle(
                              fontSize: 72,
                              height: 1.1,
                              fontWeight: FontWeight.w800,
                              color: Colors.white)),
                      const TextSpan(
                          text: '%',
                          style: TextStyle(
                              fontSize: 34,
                              fontWeight: FontWeight.w800,
                              color: Colors.white)),
                    ])),
                    const Spacer(),
                    Sawi(ukuran: 96, layu: kering),
                  ],
                ),
                Text(
                  persen == null
                      ? 'Belum ada data dari alat tanah'
                      : '${kering ? 'Kering, perlu disiram' : 'Aman'} \u00B7 '
                          '${modeContoh ? 'data contoh' : keteranganWaktu().toLowerCase()}',
                  style: const TextStyle(
                      fontSize: 13.5,
                      fontWeight: FontWeight.w600,
                      color: Color(0xE6FFFFFF)),
                ),
              ],
            ),
          ),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 16),
            child: Column(
              children: [
                kartuKesimpulanBesar(),
                const SizedBox(height: 12),
                if (modeContoh) ...[kartuGeserContoh(), const SizedBox(height: 12)],
                kartuGrafikTanah(),
                const SizedBox(height: 12),
                kartuLayarAlat(),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget bannerKering(num persen) {
    return Container(
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: Colors.white,
        borderRadius: BorderRadius.circular(22),
        boxShadow: const [
          BoxShadow(
              color: Color(0x593C0A10), blurRadius: 32, offset: Offset(0, 14)),
        ],
      ),
      child: Row(
        children: [
          kotakIkon(Icons.notifications_none, warnaMerahTua,
              ukuran: 46, latar: const Color(0xFFFFE1E4)),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                    'Bu Tani \u00B7 ${modeContoh ? 'contoh' : keteranganWaktu().toLowerCase()}',
                    style: const TextStyle(
                        fontSize: 12,
                        fontWeight: FontWeight.w600,
                        color: warnaTeks2)),
                Text('Tanah kering $persen%',
                    style: const TextStyle(
                        fontSize: 17, fontWeight: FontWeight.w800)),
                const Text('Tanaman perlu disiram sekarang.',
                    style: TextStyle(fontSize: 13.5, color: warnaTeks2)),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget kartuKesimpulanBesar() {
    final k = kesimpulan();
    const pilihan = [
      'Siram sekarang',
      'Tunggu hujan',
      'Siram sore',
      'Tidak perlu'
    ];
    final aktif = switch (k.jawaban) {
      'Ya, siram sekarang' => 0,
      'Tunggu hujan dulu' => 1,
      'Siram sore nanti' => 2,
      'Belum bisa ditentukan' => -1,
      _ => 3,
    };
    final warna = warnaJawaban(k);
    return kartu(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    const Text('Perlu disiram hari ini?',
                        style: TextStyle(
                            fontSize: 14,
                            fontWeight: FontWeight.w600,
                            color: warnaTeks2)),
                    const SizedBox(height: 4),
                    Text(k.jawaban,
                        style: TextStyle(
                            fontSize: 24,
                            fontWeight: FontWeight.w800,
                            color: warna)),
                    const SizedBox(height: 4),
                    Text(k.alasan,
                        style: const TextStyle(
                            fontSize: 13.5, height: 1.4, color: warnaTeks2)),
                  ],
                ),
              ),
              if (aktif == 0) ...[
                const SizedBox(width: 10),
                GestureDetector(
                  onTap: () => pindahHalaman(4),
                  child: Container(
                    width: 56,
                    height: 56,
                    decoration: const BoxDecoration(
                      color: warnaKuningTerang,
                      shape: BoxShape.circle,
                      boxShadow: [
                        BoxShadow(
                            color: Color(0x80F4B544),
                            blurRadius: 14,
                            offset: Offset(0, 6)),
                      ],
                    ),
                    child: const Icon(Icons.chevron_right,
                        size: 32, color: Color(0xFF2A1B03)),
                  ),
                ),
              ],
            ],
          ),
          const SizedBox(height: 14),
          Row(
            children: [
              for (int i = 0; i < pilihan.length; i++) ...[
                if (i > 0) const SizedBox(width: 6),
                Expanded(
                  child: Container(
                    height: 42,
                    alignment: Alignment.center,
                    padding: const EdgeInsets.symmetric(horizontal: 4),
                    decoration: BoxDecoration(
                      color: i == aktif ? warna : const Color(0xFFEEF2EA),
                      borderRadius: BorderRadius.circular(11),
                    ),
                    child: Text(pilihan[i],
                        textAlign: TextAlign.center,
                        maxLines: 2,
                        style: TextStyle(
                            fontSize: 11,
                            height: 1.1,
                            fontWeight: FontWeight.w700,
                            color: i == aktif ? Colors.white : warnaTeks2)),
                  ),
                ),
              ],
            ],
          ),
        ],
      ),
    );
  }

  Widget kartuGeserContoh() {
    return kartu(
      warna: const Color(0xFFFFF3D6),
      child: Column(
        children: [
          Row(
            children: [
              const Icon(Icons.science_outlined, color: warnaKuning),
              const SizedBox(width: 8),
              const Expanded(
                child: Text('Mode Contoh: geser untuk mencoba',
                    style: TextStyle(fontWeight: FontWeight.w700)),
              ),
              Text('${persenContoh.round()}%',
                  style: const TextStyle(fontWeight: FontWeight.w800)),
            ],
          ),
          Slider(
            value: persenContoh,
            min: 0,
            max: 100,
            onChanged: (v) {
              setState(() => persenContoh = v);
              periksaPeringatan();
            },
          ),
        ],
      ),
    );
  }

  Widget kartuGrafikTanah() {
    final data = modeContoh ? riwayatContoh() : riwayat;
    final cukup = data.length >= 2;
    final nilai = data.map((t) => t.persen);
    final persen = persenTanah;
    final kering = persen != null && tanahKering;
    Widget garis(Color w) => Container(
        width: 16,
        height: 3,
        decoration:
            BoxDecoration(color: w, borderRadius: BorderRadius.circular(2)));
    return kartu(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          judulKartu('Grafik 12 jam',
              kanan: modeContoh
                  ? tandaContohAbu()
                  : pil('${data.length} data',
                      latar: const Color(0xFFEEF2EA), warna: warnaTeks2)),
          const SizedBox(height: 14),
          SizedBox(
            height: 150,
            child: cukup
                ? CustomPaint(
                    size: Size.infinite,
                    painter: GrafikGaris(data, batasKering, batasAman,
                        kering ? warnaMerah : warnaHijau))
                : const Center(
                    child: Text(
                      'Belum cukup data.\nGrafik muncul setelah alat tanah mengirim beberapa data.',
                      textAlign: TextAlign.center,
                      style: TextStyle(color: warnaTeks2),
                    ),
                  ),
          ),
          const SizedBox(height: 14),
          Row(
            children: [
              Expanded(
                  child: kotakAngka('Sekarang',
                      persen == null ? '--' : '$persen%',
                      kering ? warnaMerahTua : warnaHijauTua)),
              const SizedBox(width: 8),
              Expanded(
                  child: kotakAngka('Terendah',
                      cukup ? '${nilai.reduce(math.min)}%' : '--', warnaMerahTua)),
              const SizedBox(width: 8),
              Expanded(
                  child: kotakAngka('Tertinggi',
                      cukup ? '${nilai.reduce(math.max)}%' : '--', warnaHijauTua)),
            ],
          ),
          const SizedBox(height: 12),
          Row(
            children: [
              garis(warnaMerah),
              Text(' kering < $batasKering%     ',
                  style: const TextStyle(fontSize: 11.5, color: warnaTeks2)),
              garis(warnaHijau),
              Text(' aman lagi \u2265 $batasAman%',
                  style: const TextStyle(fontSize: 11.5, color: warnaTeks2)),
            ],
          ),
        ],
      ),
    );
  }

  Widget kotakAngka(String judul, String nilai, Color warna) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
      decoration: BoxDecoration(
          color: warnaLatar, borderRadius: BorderRadius.circular(16)),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(nilai,
              style: TextStyle(
                  fontSize: 22, fontWeight: FontWeight.w800, color: warna)),
          Text(judul,
              style: const TextStyle(
                  fontSize: 12,
                  fontWeight: FontWeight.w600,
                  color: warnaTeks2)),
        ],
      ),
    );
  }

  /// Tiruan layar OLED alat tanah (isi sama dengan showScreen() di soil_monitor.cpp).
  Widget kartuLayarAlat() {
    final persen = persenTanah;
    final kering = persen != null && tanahKering;
    const hijauLayar = Color(0xFF7CF2CB);
    const mono = 'monospace';
    return Container(
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
          color: const Color(0xFF0B1F1A),
          borderRadius: BorderRadius.circular(22)),
      child: Row(
        children: [
          Container(
            width: 124,
            padding: const EdgeInsets.symmetric(vertical: 8, horizontal: 6),
            decoration: BoxDecoration(
              color: Colors.black,
              borderRadius: BorderRadius.circular(10),
              border: Border.all(color: const Color(0xFF2A3A35), width: 2),
            ),
            child: Column(
              children: [
                const Text('KELEMBAPAN TANAH',
                    style: TextStyle(
                        fontFamily: mono, fontSize: 7.5, color: hijauLayar)),
                const SizedBox(height: 2),
                Text(persen == null ? '--' : '$persen%',
                    style: const TextStyle(
                        fontFamily: mono,
                        fontSize: 28,
                        fontWeight: FontWeight.w700,
                        color: hijauLayar)),
                const SizedBox(height: 2),
                Container(
                  width: double.infinity,
                  padding: const EdgeInsets.symmetric(vertical: 2),
                  color: kering ? const Color(0xFFF4B544) : Colors.transparent,
                  child: Text(kering ? 'KERING - SIRAM!' : 'KONDISI AMAN',
                      textAlign: TextAlign.center,
                      style: TextStyle(
                          fontFamily: mono,
                          fontSize: 8.5,
                          fontWeight: FontWeight.w700,
                          color: kering ? Colors.black : hijauLayar)),
                ),
              ],
            ),
          ),
          const SizedBox(width: 14),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const Text('Layar alat tanah',
                    style: TextStyle(
                        fontSize: 16,
                        fontWeight: FontWeight.w800,
                        color: Colors.white)),
                const SizedBox(height: 4),
                Text(
                  'Kirim data tiap 10 menit, dan langsung saat status berubah. '
                  'Kering di bawah $batasKering%, aman lagi mulai $batasAman%.',
                  style: const TextStyle(
                      fontSize: 12.5, height: 1.4, color: Color(0xFFA8CFC1)),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  // ================== 4. CUACA ==================

  Widget halamanCuaca() {
    final (sekarang, berikut) = cuacaSekarang();
    final data = modeContoh ? cuacaContoh() : cuaca;
    final kini = DateTime.now();
    final malam = kini.hour >= 18 || kini.hour < 6;
    return RefreshIndicator(
      onRefresh: segarkan,
      child: ListView(
        physics: const AlwaysScrollableScrollPhysics(),
        padding: const EdgeInsets.only(bottom: 110),
        children: [
          kepalaGelombang(
            warna: const [Color(0xFF58B8F0), Color(0xFF2E7FC7)],
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          const Text('Cuaca',
                              style: TextStyle(
                                  fontSize: 30,
                                  fontWeight: FontWeight.w800,
                                  color: Colors.white)),
                          Text(
                              'BMKG \u00B7 ${lokasiCuaca ?? 'Duwet, Panarukan'}',
                              style: const TextStyle(
                                  fontSize: 13,
                                  fontWeight: FontWeight.w700,
                                  color: Color(0xFFDDF0FF))),
                        ],
                      ),
                    ),
                    if (modeContoh) pilContoh(),
                  ],
                ),
                SizedBox(
                  height: 130,
                  child: Stack(
                    children: [
                      Positioned(
                        right: -6,
                        top: 0,
                        width: 190,
                        height: 130,
                        child: CustomPaint(
                            painter: LukisanCuaca(
                                sekarang?.keterangan ?? 'Cerah', malam)),
                      ),
                      Align(
                        alignment: Alignment.centerLeft,
                        child: Text.rich(TextSpan(children: [
                          TextSpan(
                              text: sekarang == null ? '--' : '${sekarang.suhu}',
                              style: const TextStyle(
                                  fontSize: 84,
                                  height: 1,
                                  fontWeight: FontWeight.w800,
                                  color: Colors.white)),
                          const TextSpan(
                              text: '\u00B0',
                              style: TextStyle(
                                  fontSize: 50,
                                  fontWeight: FontWeight.w800,
                                  color: Colors.white)),
                        ])),
                      ),
                    ],
                  ),
                ),
                Text(
                  sekarang?.keterangan ??
                      (cuacaGagal
                          ? 'Gagal memuat (periksa internet)'
                          : 'Memuat prakiraan...'),
                  style: const TextStyle(
                      fontSize: 20,
                      fontWeight: FontWeight.w800,
                      color: Colors.white),
                ),
              ],
            ),
          ),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 16),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                if (sekarang != null) ...[
                  kartuSaranSiram(berikut),
                  const SizedBox(height: 12),
                  kartuPerJam(sekarang, berikut),
                  const SizedBox(height: 12),
                ],
                if (data.isNotEmpty) kartuTigaHari(data),
                const SizedBox(height: 10),
                const Text(
                  'Sumber: prakiraan resmi BMKG (api.bmkg.go.id), diperbarui tiap 30 menit.',
                  style: TextStyle(fontSize: 11.5, color: warnaTeks2),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget kartuSaranSiram(List<CuacaJam> berikut) {
    final (isi, _) = saranSiram(berikut);
    final hujan = berikut.any((c) => c.hujan);
    final panas = berikut.any((c) => c.suhu >= 32);
    final judul = hujan
        ? 'Penyiraman bisa ditunda'
        : panas
            ? 'Siram pagi dan sore'
            : 'Aman menyiram sekarang';
    return Container(
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        color: const Color(0xFFE6F4EA),
        borderRadius: BorderRadius.circular(22),
        boxShadow: bayangan,
      ),
      child: Row(
        children: [
          kotakIkon(Icons.water_drop_outlined, warnaBiru,
              ukuran: 50, latar: Colors.white),
          const SizedBox(width: 14),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const Text('Saran siram',
                    style: TextStyle(
                        fontSize: 12.5,
                        fontWeight: FontWeight.w600,
                        color: warnaTeks2)),
                Text(judul,
                    style: const TextStyle(
                        fontSize: 18,
                        fontWeight: FontWeight.w800,
                        color: warnaHijauTua)),
                const SizedBox(height: 2),
                Text(isi,
                    style: const TextStyle(
                        fontSize: 12.5, height: 1.35, color: warnaTeks2)),
              ],
            ),
          ),
        ],
      ),
    );
  }

  (IconData, Color) ikonCuaca(CuacaJam c) {
    final k = c.keterangan.toLowerCase();
    final malam = c.waktu.hour >= 18 || c.waktu.hour < 6;
    if (k.contains('petir')) return (Icons.thunderstorm_outlined, warnaUngu);
    if (k.contains('hujan')) return (Icons.grain, warnaBiru);
    if (k.contains('kabut') || k.contains('asap') || k.contains('kabur')) {
      return (Icons.blur_on, warnaAbu);
    }
    if (k.contains('berawan') && !k.contains('cerah')) {
      return (Icons.cloud_outlined, const Color(0xFF6B7F8A));
    }
    if (malam) return (Icons.nightlight_outlined, const Color(0xFF4F5BD5));
    if (k.contains('berawan')) return (Icons.wb_cloudy_outlined, warnaKuning);
    return (Icons.wb_sunny_outlined, warnaKuning);
  }

  Widget kartuPerJam(CuacaJam sekarang, List<CuacaJam> berikut) {
    final daftar = [sekarang, ...berikut.take(5)];
    return kartu(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          judulKartu('Per 3 jam'),
          const SizedBox(height: 14),
          Row(
            children: [
              for (int i = 0; i < daftar.length; i++)
                Expanded(
                  child: Column(
                    children: [
                      Text(i == 0 ? 'Kini' : '${duaAngka(daftar[i].waktu.hour)}.00',
                          style: const TextStyle(
                              fontSize: 13,
                              fontWeight: FontWeight.w600,
                              color: warnaTeks2)),
                      const SizedBox(height: 8),
                      Icon(ikonCuaca(daftar[i]).$1,
                          color: ikonCuaca(daftar[i]).$2, size: 26),
                      const SizedBox(height: 8),
                      Text('${daftar[i].suhu}\u00B0',
                          style: const TextStyle(
                              fontSize: 17, fontWeight: FontWeight.w800)),
                    ],
                  ),
                ),
            ],
          ),
        ],
      ),
    );
  }

  Widget kartuTigaHari(List<CuacaJam> data) {
    final kini = DateTime.now();
    final hariIni = DateTime(kini.year, kini.month, kini.day);
    final kelompok = <DateTime, List<CuacaJam>>{};
    for (final c in data) {
      final d = DateTime(c.waktu.year, c.waktu.month, c.waktu.day);
      if (d.isBefore(hariIni)) continue;
      kelompok.putIfAbsent(d, () => []).add(c);
    }
    var hari = kelompok.keys.where((d) => d.isAfter(hariIni)).toList()..sort();
    if (hari.length < 3) hari = kelompok.keys.toList()..sort();
    hari = hari.take(3).toList();

    Widget baris(DateTime d) {
      final isi = kelompok[d]!;
      final suhu = isi.map((c) => c.suhu);
      final siang = isi.where((c) => c.waktu.hour >= 6 && c.waktu.hour < 18);
      final hitung = <String, int>{};
      for (final c in siang.isEmpty ? isi : siang) {
        hitung[c.keterangan] = (hitung[c.keterangan] ?? 0) + 1;
      }
      final utama = hitung.entries.reduce((a, b) => b.value > a.value ? b : a).key;
      final wakil = (siang.isEmpty ? isi : siang)
          .firstWhere((c) => c.keterangan == utama);
      final hujan = (isi.where((c) => c.hujan).length * 100 / isi.length).round();
      final (ikon, warna) = ikonCuaca(
          CuacaJam(DateTime(d.year, d.month, d.day, 12), 0, 0, wakil.keterangan));
      return Padding(
        padding: const EdgeInsets.symmetric(vertical: 12),
        child: Row(
          children: [
            Expanded(
              flex: 5,
              child: Text(
                  samaHari(d, kini)
                      ? 'Hari ini'
                      : '${namaHari[d.weekday - 1]}, ${d.day} ${namaBulan[d.month - 1].substring(0, 3)}',
                  style: const TextStyle(
                      fontSize: 14, fontWeight: FontWeight.w800)),
            ),
            Icon(ikon, color: warna, size: 22),
            const SizedBox(width: 8),
            Expanded(
              flex: 4,
              child: Text(utama,
                  style: const TextStyle(fontSize: 13, color: warnaTeks2)),
            ),
            Text('${suhu.reduce(math.min)}\u00B0/${suhu.reduce(math.max)}\u00B0',
                style:
                    const TextStyle(fontSize: 14, fontWeight: FontWeight.w800)),
            SizedBox(
              width: 46,
              child: Text('$hujan%',
                  textAlign: TextAlign.right,
                  style: const TextStyle(
                      fontSize: 13.5,
                      fontWeight: FontWeight.w800,
                      color: warnaBiru)),
            ),
          ],
        ),
      );
    }

    return kartu(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          judulKartu('Prakiraan ${hari.length} hari'),
          const SizedBox(height: 4),
          for (int i = 0; i < hari.length; i++) ...[
            if (i > 0) const Divider(height: 1, color: Color(0xFFEEF2EA)),
            baris(hari[i]),
          ],
          const Text('% biru = bagian waktu yang diperkirakan hujan (BMKG per 3 jam).',
              style: TextStyle(fontSize: 11, color: warnaTeks2)),
        ],
      ),
    );
  }

  // ================== 5. SIRAM ==================

  Widget halamanSiram() {
    final (lap, sumber) = laporanAktif;
    final hari = airTujuhHari(lap);
    final total7 = hari.fold<double>(0, (a, e) => a + e.$2);
    final airHariIni = lap?['airHariIni'];
    final sesi = daftarSesi();
    final bat = lap?['bat'];
    final kini = DateTime.now();
    return RefreshIndicator(
      onRefresh: segarkan,
      child: ListView(
        physics: const AlwaysScrollableScrollPhysics(),
        padding: const EdgeInsets.only(bottom: 110),
        children: [
          kepalaGelombang(
            warna: const [Color(0xFF2FA36A), Color(0xFF0E5A3F)],
            child: const Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                SizedBox(height: 20),
                Text('Siram',
                    style: TextStyle(
                        fontSize: 30,
                        fontWeight: FontWeight.w800,
                        color: Colors.white)),
                Text('Pemakaian air dan riwayat siram',
                    style: TextStyle(
                        fontSize: 14,
                        fontWeight: FontWeight.w600,
                        color: Color(0xFFD6F1E0))),
              ],
            ),
          ),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 16),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Row(
                  children: [
                    Expanded(
                      child: kartu(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(liter(airHariIni),
                                style: const TextStyle(
                                    fontSize: 26,
                                    fontWeight: FontWeight.w800,
                                    color: warnaBiru)),
                            const Text('Hari ini',
                                style: TextStyle(
                                    fontSize: 13,
                                    fontWeight: FontWeight.w600,
                                    color: warnaTeks2)),
                          ],
                        ),
                      ),
                    ),
                    const SizedBox(width: 12),
                    Expanded(
                      child: kartu(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(hari.isEmpty ? '--' : liter(total7),
                                style: const TextStyle(
                                    fontSize: 26,
                                    fontWeight: FontWeight.w800,
                                    color: warnaTeks)),
                            const Text('Total 7 hari',
                                style: TextStyle(
                                    fontSize: 13,
                                    fontWeight: FontWeight.w600,
                                    color: warnaTeks2)),
                          ],
                        ),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 12),
                kartu(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      judulKartu('Air per hari (liter)',
                          kanan: modeContoh ? tandaContohAbu() : null),
                      const SizedBox(height: 14),
                      SizedBox(
                        height: 140,
                        child: hari.isEmpty
                            ? Center(
                                child: Text(sumber,
                                    textAlign: TextAlign.center,
                                    style: const TextStyle(color: warnaTeks2)))
                            : CustomPaint(
                                size: Size.infinite,
                                painter: GrafikBatang(
                                  [for (final h in hari) h.$2],
                                  [
                                    for (final h in hari)
                                      hariPendek[tanggalDariKodeLengkap(h.$1, kini)
                                              .weekday -
                                          1]
                                  ],
                                ),
                              ),
                      ),
                      if (hari.isNotEmpty) ...[
                        const SizedBox(height: 8),
                        Text(sumber,
                            style: const TextStyle(
                                fontSize: 11.5, color: warnaTeks2)),
                      ],
                    ],
                  ),
                ),
                const SizedBox(height: 12),
                if (bat is num) ...[kartuBaterai(lap!), const SizedBox(height: 12)],
                kartu(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      judulKartu('Riwayat siram',
                          kanan: Text('${sesi.length} sesi terakhir',
                              style: const TextStyle(
                                  fontSize: 12,
                                  fontWeight: FontWeight.w700,
                                  color: warnaTeks2))),
                      const SizedBox(height: 6),
                      if (sesi.isEmpty)
                        const Padding(
                          padding: EdgeInsets.symmetric(vertical: 10),
                          child: Text(
                            'Belum ada penyiraman tercatat. Sesi tercatat otomatis '
                            'saat pompa mobil menyala.',
                            style: TextStyle(color: warnaTeks2),
                          ),
                        )
                      else
                        for (int i = 0; i < sesi.length; i++) ...[
                          if (i > 0)
                            const Divider(height: 1, color: Color(0xFFEEF2EA)),
                          barisSesiBaru(sesi[i]),
                        ],
                    ],
                  ),
                ),
                const SizedBox(height: 16),
                tombolGelap(
                    'Buat laporan PDF', Icons.description_outlined, bukaLaporan),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget barisSesiBaru(SesiSiram s) {
    final m = s.mulai;
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 10),
      child: Row(
        children: [
          kotakIkon(Icons.water_drop_outlined, warnaBiru,
              ukuran: 44, latar: const Color(0xFFDDF0FF)),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                    m == null
                        ? 'Waktu tidak diketahui'
                        : '${namaHariPendek(m)} \u00B7 ${jamTitik(m)}',
                    style: const TextStyle(
                        fontSize: 16, fontWeight: FontWeight.w800)),
                Text('Lama ${lamaPendek(s.detik)}',
                    style: const TextStyle(fontSize: 13, color: warnaTeks2)),
              ],
            ),
          ),
          pil(liter(s.liter),
              latar: const Color(0xFFDDF0FF),
              warna: const Color(0xFF1C6FA8),
              ukuran: 14),
        ],
      ),
    );
  }

  Widget kartuBaterai(Map<String, dynamic> lap) {
    final bat = lap['bat'] as num;
    final batV = lap['batV'];
    final lemah = lap['batLow'] == true;
    return kartu(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(lemah ? Icons.battery_alert : Icons.battery_std,
                  color: lemah ? warnaMerah : warnaHijau),
              const SizedBox(width: 8),
              const Expanded(
                child: Text('Baterai mobil',
                    style: TextStyle(fontWeight: FontWeight.w800)),
              ),
              Text(
                  '$bat%${batV is num ? '  (${batV.toStringAsFixed(1)} V)' : ''}',
                  style: TextStyle(
                      fontWeight: FontWeight.w800,
                      color: lemah ? warnaMerahTua : warnaTeks)),
            ],
          ),
          const SizedBox(height: 8),
          ClipRRect(
            borderRadius: BorderRadius.circular(6),
            child: LinearProgressIndicator(
              value: bat / 100,
              minHeight: 10,
              color: lemah ? warnaMerah : warnaHijau,
              backgroundColor: const Color(0xFFEEF2EA),
            ),
          ),
        ],
      ),
    );
  }

  // ================== 6. REMOTE ==================

  double? kecepatanGeser; // nilai slider saat sedang digeser

  Widget kaca({required Widget child, VoidCallback? onTap, EdgeInsets? padding}) {
    return Container(
      decoration: BoxDecoration(
        color: Colors.white.withValues(alpha: 0.07),
        borderRadius: BorderRadius.circular(22),
        border: Border.all(color: Colors.white.withValues(alpha: 0.08)),
      ),
      child: Material(
        color: Colors.transparent,
        borderRadius: BorderRadius.circular(22),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          onTap: onTap,
          child: Padding(
              padding: padding ?? const EdgeInsets.all(16), child: child),
        ),
      ),
    );
  }

  static const Color hijauKabur = Color(0xFFBFE3D5);
  static const Color hijauRedup = Color(0xFFA8CFC1);

  Widget halamanRemote() {
    final m = mobilAktif;
    return Container(
      decoration: const BoxDecoration(
        gradient: RadialGradient(
          center: Alignment.topCenter,
          radius: 1.4,
          colors: [Color(0xFF18735D), Color(0xFF0A2F28)],
          stops: [0, 0.72],
        ),
      ),
      child: SafeArea(
        bottom: false,
        child: LayoutBuilder(builder: (_, ukuran) {
          final lebar = ukuran.maxWidth - 32;
          final d = math.min(200.0, lebar * 0.56);
          return ListView(
            padding: const EdgeInsets.fromLTRB(16, 12, 16, 110),
            children: [
              Row(
                children: [
                  const Expanded(
                    child: Text('Remote mobil',
                        style: TextStyle(
                            fontSize: 26,
                            fontWeight: FontWeight.w800,
                            color: Colors.white)),
                  ),
                  chipKoneksiMobil(),
                ],
              ),
              const SizedBox(height: 14),
              if (m == null)
                kartuMobilPutus()
              else ...[
                kartuJarakPompa(m),
                const SizedBox(height: 12),
                kartuZona(m),
                const SizedBox(height: 12),
                Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    dpad(d),
                    const SizedBox(width: 12),
                    Expanded(
                      child: Column(
                        children: [
                          kartuPompa(m),
                          const SizedBox(height: 10),
                          kartuServo(m),
                        ],
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 12),
                kartuTangki(),
                const SizedBox(height: 12),
                kartuKecepatan(m),
              ],
            ],
          );
        }),
      ),
    );
  }

  Widget chipKoneksiMobil() {
    final (teks, warna) = modeContoh
        ? ('Mode contoh', const Color(0xFFFFE08A))
        : mobil == null
            ? ('Tidak tersambung', const Color(0xFFE5384B))
            : mobilLewatRumah
                ? ('WiFi rumah', const Color(0xFF22C55E))
                : ('WiFi mobil', const Color(0xFF5BC2F5));
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
      decoration: BoxDecoration(
        color: Colors.white.withValues(alpha: 0.08),
        borderRadius: BorderRadius.circular(20),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Container(
              width: 9,
              height: 9,
              decoration: BoxDecoration(color: warna, shape: BoxShape.circle)),
          const SizedBox(width: 7),
          Text(teks,
              style: const TextStyle(
                  fontSize: 13,
                  fontWeight: FontWeight.w700,
                  color: Colors.white)),
        ],
      ),
    );
  }

  Widget kartuMobilPutus() {
    return kaca(
      padding: const EdgeInsets.all(22),
      child: Column(
        children: [
          Container(
            width: 84,
            height: 84,
            decoration: BoxDecoration(
                color: Colors.white.withValues(alpha: 0.08),
                shape: BoxShape.circle),
            child: const Icon(Icons.wifi_off, size: 40, color: hijauKabur),
          ),
          const SizedBox(height: 14),
          const Text('Mobil tidak terjangkau',
              style: TextStyle(
                  fontSize: 19,
                  fontWeight: FontWeight.w800,
                  color: Colors.white)),
          const SizedBox(height: 6),
          const Text(
            'Nyalakan mobil, lalu sambungkan HP ke WiFi rumah yang sama dengan '
            'mobil, atau ke WiFi "Mobil-Pemupuk".',
            textAlign: TextAlign.center,
            style: TextStyle(height: 1.4, color: hijauRedup),
          ),
          const SizedBox(height: 16),
          Row(
            children: [
              Expanded(
                  child: pilihGelap('Coba lagi', true, periksaMobil)),
              const SizedBox(width: 10),
              Expanded(
                  child: pilihGelap(
                      'Coba Mode Contoh', false, () => ubahModeContoh(true))),
            ],
          ),
        ],
      ),
    );
  }

  /// Zona jarak: BERHENTI (<= 30 cm), PELAN (<= 60 cm), LANCAR.
  (String, Color) zonaJarak(Map<String, dynamic> m) {
    final jarak = (m['distance'] as num?)?.toDouble() ?? -1;
    if (jarak < 0) return ('TIDAK TERBACA', const Color(0xFF8FA9A0));
    if (m['obstacle'] == true) return ('BERHENTI', const Color(0xFFE5384B));
    if (m['slow'] == true) return ('PELAN', const Color(0xFFE0A030));
    return ('LANCAR', const Color(0xFF2FBF8C));
  }

  Widget kartuJarakPompa(Map<String, dynamic> m) {
    final jarak = (m['distance'] as num?)?.toDouble() ?? -1;
    final pompa = m['pump'] == true;
    final otomatis = m['autoSpray'] == true;
    final (zona, warnaZona) = zonaJarak(m);
    return kaca(
      child: Row(
        children: [
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const Text('Jarak depan',
                    style: TextStyle(
                        fontSize: 13,
                        fontWeight: FontWeight.w600,
                        color: hijauKabur)),
                Text.rich(TextSpan(children: [
                  TextSpan(
                      text: jarak < 0 ? '--' : '${jarak.round()}',
                      style: const TextStyle(
                          fontSize: 36,
                          fontWeight: FontWeight.w800,
                          color: Colors.white)),
                  const TextSpan(
                      text: ' cm',
                      style: TextStyle(fontSize: 15, color: hijauKabur)),
                ])),
                const SizedBox(height: 6),
                Container(
                  padding:
                      const EdgeInsets.symmetric(horizontal: 9, vertical: 4),
                  decoration: BoxDecoration(
                      color: warnaZona, borderRadius: BorderRadius.circular(8)),
                  child: Text(zona,
                      style: const TextStyle(
                          fontSize: 11.5,
                          fontWeight: FontWeight.w800,
                          color: Color(0xFF2A1B03))),
                ),
              ],
            ),
          ),
          SizedBox(
            width: 92,
            height: 104,
            child: CustomPaint(
                painter: LukisanMobil(
                    pompa: pompa, jalan: m['move'] != 'berhenti')),
          ),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.end,
              children: [
                const Text('Pompa',
                    style: TextStyle(
                        fontSize: 13,
                        fontWeight: FontWeight.w600,
                        color: hijauKabur)),
                Text(pompa ? 'Menyala' : 'Mati',
                    style: TextStyle(
                        fontSize: 24,
                        fontWeight: FontWeight.w800,
                        color: pompa ? const Color(0xFF7CD8FF) : Colors.white70)),
                const SizedBox(height: 6),
                Text(otomatis ? 'OTOMATIS' : 'MANUAL',
                    style: const TextStyle(
                        fontSize: 12,
                        fontWeight: FontWeight.w800,
                        letterSpacing: 0.5,
                        color: Colors.white)),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget kartuZona(Map<String, dynamic> m) {
    final jarak = (m['distance'] as num?)?.toDouble() ?? -1;
    const gerak = {
      'maju': 'Maju',
      'mundur': 'Mundur',
      'belok kiri': 'Belok kiri',
      'belok kanan': 'Belok kanan',
    };
    return kaca(
      padding: const EdgeInsets.fromLTRB(16, 14, 16, 12),
      child: Column(
        children: [
          Row(
            children: [
              const Expanded(
                child: Text('Zona sensor jarak',
                    style: TextStyle(
                        fontSize: 14,
                        fontWeight: FontWeight.w700,
                        color: Colors.white)),
              ),
              Text(
                  '${gerak[m['move']] ?? 'Berhenti'} \u00B7 '
                  '${jarak < 0 ? '-- cm' : '${jarak.round()} cm'}',
                  style: const TextStyle(
                      fontSize: 14,
                      fontWeight: FontWeight.w800,
                      color: Colors.white)),
            ],
          ),
          const SizedBox(height: 12),
          SizedBox(
            height: 20,
            child: CustomPaint(size: Size.infinite, painter: ZonaJarak(jarak)),
          ),
          const SizedBox(height: 6),
          Row(
            children: const [
              Expanded(
                flex: jarakRem,
                child: Text('Rem \u2264 $jarakRem',
                    style: TextStyle(fontSize: 11.5, color: hijauRedup)),
              ),
              Expanded(
                flex: jarakPelan - jarakRem,
                child: Text('Pelan \u2264 $jarakPelan',
                    style: TextStyle(fontSize: 11.5, color: hijauRedup)),
              ),
              Expanded(
                flex: 120 - jarakPelan,
                child: Text('Lancar',
                    textAlign: TextAlign.right,
                    style: TextStyle(fontSize: 11.5, color: hijauRedup)),
              ),
            ],
          ),
        ],
      ),
    );
  }

  Widget dpad(double d) {
    final b = d * 0.31;
    Widget tombol(String arah, IconData ikon, List<Color> warna) {
      final ditekan = arahTekan == arah;
      return Listener(
        onPointerDown: (_) => mulaiGerak(arah),
        onPointerUp: (_) => hentiGerak(),
        onPointerCancel: (_) => hentiGerak(),
        child: AnimatedScale(
          scale: ditekan ? 0.9 : 1,
          duration: const Duration(milliseconds: 80),
          child: Container(
            width: b,
            height: b,
            decoration: BoxDecoration(
              gradient: LinearGradient(
                  begin: Alignment.topCenter,
                  end: Alignment.bottomCenter,
                  colors: ditekan ? warna.reversed.toList() : warna),
              borderRadius: BorderRadius.circular(b * 0.28),
              border: Border.all(color: Colors.white.withValues(alpha: 0.12)),
              boxShadow: const [
                BoxShadow(
                    color: Color(0x59000000),
                    blurRadius: 16,
                    offset: Offset(0, 6)),
              ],
            ),
            child: Icon(ikon, color: Colors.white, size: b * 0.45),
          ),
        ),
      );
    }

    const terang = [Color(0xFF2FBF8C), Color(0xFF1E8A66)];
    const gelap = [Color(0xFF1F6B5C), Color(0xFF124B40)];
    return Container(
      width: d,
      height: d,
      decoration: BoxDecoration(
        shape: BoxShape.circle,
        gradient: const RadialGradient(
            colors: [Color(0xFF0C3B33), Color(0xFF0A2F28)]),
        border: Border.all(color: Colors.white.withValues(alpha: 0.1)),
      ),
      child: Stack(
        children: [
          Align(
              alignment: const Alignment(0, -0.98),
              child: tombol('forward', Icons.arrow_upward_rounded, terang)),
          Align(
              alignment: const Alignment(0, 0.98),
              child: tombol('backward', Icons.arrow_downward_rounded, terang)),
          Align(
              alignment: const Alignment(-0.98, 0),
              child: tombol('left', Icons.arrow_back_rounded, gelap)),
          Align(
              alignment: const Alignment(0.98, 0),
              child: tombol('right', Icons.arrow_forward_rounded, gelap)),
          Center(
            child: GestureDetector(
              onTap: tombolStop,
              child: Container(
                width: b,
                height: b,
                decoration: const BoxDecoration(
                  color: Color(0xFFE5384B),
                  shape: BoxShape.circle,
                  boxShadow: [
                    BoxShadow(
                        color: Color(0x66E5384B),
                        blurRadius: 16,
                        spreadRadius: 2),
                  ],
                ),
                child: const Center(
                  child: Text('STOP',
                      style: TextStyle(
                          fontSize: 14,
                          fontWeight: FontWeight.w800,
                          color: Colors.white)),
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget kartuPompa(Map<String, dynamic> m) {
    final pompa = m['pump'] == true;
    final otomatis = m['autoSpray'] == true;
    return kaca(
      onTap: bukaPompa,
      padding: const EdgeInsets.all(14),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Container(
                width: 10,
                height: 10,
                decoration: BoxDecoration(
                    color: pompa ? const Color(0xFF5BC2F5) : Colors.white38,
                    shape: BoxShape.circle),
              ),
              const SizedBox(width: 6),
              const Text('Pompa air',
                  style: TextStyle(
                      fontSize: 13,
                      fontWeight: FontWeight.w600,
                      color: hijauKabur)),
            ],
          ),
          const SizedBox(height: 4),
          Text(otomatis ? 'Otomatis' : 'Manual',
              style: const TextStyle(
                  fontSize: 20,
                  fontWeight: FontWeight.w800,
                  color: Colors.white)),
          Text(
              otomatis
                  ? 'Nyala saat mobil jalan, mati saat berhenti'
                  : pompa
                      ? 'Menyala. Ketuk untuk mengatur'
                      : 'Ketuk untuk menyalakan',
              style: const TextStyle(
                  fontSize: 12, height: 1.3, color: hijauRedup)),
        ],
      ),
    );
  }

  Widget pilihGelap(String teks, bool aktif, VoidCallback aksi,
      {bool kecil = false}) {
    return Material(
      color: aktif
          ? const Color(0xFFBDEBCB)
          : Colors.white.withValues(alpha: 0.08),
      borderRadius: BorderRadius.circular(12),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: aksi,
        child: Container(
          height: kecil ? 34 : 40,
          alignment: Alignment.center,
          padding: const EdgeInsets.symmetric(horizontal: 4),
          child: Text(teks,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                  fontSize: kecil ? 12 : 13.5,
                  fontWeight: FontWeight.w800,
                  color: aktif ? warnaHijauTua : Colors.white)),
        ),
      ),
    );
  }

  String posisiServo(Map<String, dynamic> m) {
    final sudut = (m['servo'] as num?)?.toInt() ?? 90;
    if (sudut >= 120) return 'kiri';
    if (sudut <= 60) return 'kanan';
    return 'tengah';
  }

  Widget kartuServo(Map<String, dynamic> m) {
    final otomatis = m['servoAuto'] == true;
    final pos = posisiServo(m);
    return kaca(
      padding: const EdgeInsets.all(12),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const Text('Servo sensor',
              style: TextStyle(
                  fontSize: 13, fontWeight: FontWeight.w600, color: hijauKabur)),
          const SizedBox(height: 8),
          pilihGelap('Otomatis', otomatis, () => perintahMobil('/servo?auto=1')),
          const SizedBox(height: 6),
          pilihGelap('Manual', !otomatis, () => perintahMobil('/servo?pos=tengah')),
          if (!otomatis) ...[
            const SizedBox(height: 6),
            Row(
              children: [
                for (final p in ['kiri', 'tengah', 'kanan'])
                  Expanded(
                    child: Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 2),
                      child: pilihGelap(
                          p == 'tengah' ? 'Tgh' : p[0].toUpperCase() + p.substring(1),
                          pos == p,
                          () => perintahMobil('/servo?pos=$p'),
                          kecil: true),
                    ),
                  ),
              ],
            ),
          ],
        ],
      ),
    );
  }

  void bukaPompa() {
    showModalBottomSheet<void>(
      context: context,
      showDragHandle: true,
      backgroundColor: Colors.white,
      builder: (_) => ValueListenableBuilder<int>(
        valueListenable: detak,
        builder: (c, _, __) {
          final m = mobilAktif;
          final pompa = m?['pump'] == true;
          final otomatis = m?['autoSpray'] == true;
          final debit = laporanAktif.$1?['debit'];
          return SafeArea(
            child: Padding(
              padding: const EdgeInsets.fromLTRB(20, 0, 20, 16),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  const Text('Pompa air',
                      style:
                          TextStyle(fontSize: 20, fontWeight: FontWeight.w800)),
                  Text(pompa ? 'Sedang menyala' : 'Sedang mati',
                      style: TextStyle(
                          fontWeight: FontWeight.w700,
                          color: pompa ? warnaBiru : warnaTeks2)),
                  const SizedBox(height: 6),
                  SwitchListTile(
                    contentPadding: EdgeInsets.zero,
                    value: otomatis,
                    activeTrackColor: warnaHijau,
                    onChanged: (v) =>
                        perintahMobil('/pump?state=auto&on=${v ? 1 : 0}'),
                    title: const Text('Siram otomatis saat jalan',
                        style: TextStyle(fontWeight: FontWeight.w800)),
                    subtitle: const Text(
                        'Pompa menyala saat mobil maju/mundur, mati saat mobil '
                        'berhenti (dari remote atau karena ada halangan).'),
                  ),
                  const SizedBox(height: 6),
                  Row(
                    children: [
                      Expanded(
                        child: FilledButton.icon(
                          style: FilledButton.styleFrom(
                              backgroundColor: warnaBiru,
                              minimumSize: const Size.fromHeight(48)),
                          onPressed: () => perintahMobil('/pump?state=on'),
                          icon: const Icon(Icons.water_drop),
                          label: const Text('Nyalakan'),
                        ),
                      ),
                      const SizedBox(width: 10),
                      Expanded(
                        child: FilledButton.icon(
                          style: FilledButton.styleFrom(
                              backgroundColor: warnaMerah,
                              minimumSize: const Size.fromHeight(48)),
                          onPressed: () => perintahMobil('/pump?state=off'),
                          icon: const Icon(Icons.block),
                          label: const Text('Matikan'),
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 16),
                  const Text('Semprot sebentar',
                      style: TextStyle(fontWeight: FontWeight.w800)),
                  const SizedBox(height: 8),
                  Wrap(
                    spacing: 8,
                    children: [
                      for (final d in [3, 5, 10, 20])
                        ActionChip(
                          label: Text('$d detik'),
                          onPressed: () =>
                              perintahMobil('/pump?state=dose&ms=${d * 1000}'),
                        ),
                    ],
                  ),
                  const SizedBox(height: 8),
                  Text(
                    'Air tercatat otomatis: debit pompa '
                    '${debit is num ? '$debit mL/menit' : ''} \u00D7 lama pompa menyala.',
                    style: const TextStyle(fontSize: 12, color: warnaTeks2),
                  ),
                ],
              ),
            ),
          );
        },
      ),
    );
  }

  /// "600 ml" atau "1,5 L"
  String volume(double l) => l < 1
      ? '${(l * 1000).round()} ml'
      : '${l.toStringAsFixed(1).replaceAll('.', ',')} L';

  Widget kartuTangki() {
    final kap = kapasitasTangki;
    final sisa = sisaTangki;
    final bagian = kap == null || sisa == null ? 0.0 : (sisa / kap).clamp(0.0, 1.0);
    return kaca(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              SizedBox(
                width: 34,
                height: 58,
                child: CustomPaint(painter: LukisanBotol(bagian)),
              ),
              const SizedBox(width: 14),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    const Text('Tangki air mobil (perkiraan)',
                        style: TextStyle(
                            fontSize: 13,
                            fontWeight: FontWeight.w600,
                            color: hijauKabur)),
                    Text(sisa == null ? '--' : volume(sisa),
                        style: const TextStyle(
                            fontSize: 28,
                            fontWeight: FontWeight.w800,
                            color: Colors.white)),
                  ],
                ),
              ),
              Text(
                  kap == null
                      ? 'Kapasitas\nbelum diatur'
                      : bagian >= 0.95
                          ? 'Kapasitas\npenuh'
                          : 'dari ${volume(kap)}\n(${(bagian * 100).round()}%)',
                  textAlign: TextAlign.right,
                  style: const TextStyle(
                      fontSize: 12.5,
                      fontWeight: FontWeight.w700,
                      color: hijauRedup)),
            ],
          ),
          const SizedBox(height: 12),
          Row(
            children: [
              Expanded(
                  child: pilihGelap('Tangki diisi penuh', false, tangkiDiisi,
                      kecil: true)),
              const SizedBox(width: 8),
              Expanded(
                  child: pilihGelap(
                      kap == null ? 'Atur kapasitas' : 'Ubah kapasitas',
                      kap == null,
                      aturKapasitas,
                      kecil: true)),
            ],
          ),
          const SizedBox(height: 8),
          Text(
            kap != null && simpanan['airSaatIsi'] == null && !modeContoh
                ? 'Tekan "Tangki diisi penuh" setiap selesai mengisi tangki.'
                : 'Mobil tidak punya sensor tangki: sisa = kapasitas dikurangi '
                    'air yang sudah dipompa.',
            style: const TextStyle(fontSize: 11.5, color: hijauRedup),
          ),
        ],
      ),
    );
  }

  Future<void> aturKapasitas() async {
    final isian = TextEditingController(
        text: kapasitasTangki == null || modeContoh
            ? ''
            : kapasitasTangki!.toString().replaceAll('.', ','));
    final hasil = await showDialog<double>(
      context: context,
      builder: (c) => AlertDialog(
        title: const Text('Kapasitas tangki'),
        content: TextField(
          controller: isian,
          autofocus: true,
          keyboardType: const TextInputType.numberWithOptions(decimal: true),
          decoration: const InputDecoration(
              suffixText: 'liter', hintText: 'contoh: 1,5'),
        ),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(c), child: const Text('Batal')),
          FilledButton(
            onPressed: () => Navigator.pop(
                c, double.tryParse(isian.text.replaceAll(',', '.').trim())),
            child: const Text('Simpan'),
          ),
        ],
      ),
    );
    isian.dispose();
    if (hasil == null || hasil <= 0) return;
    if (modeContoh) {
      pesan('Mode Contoh: kapasitas tidak disimpan.');
      return;
    }
    setState(() => simpanan['tangki'] = hasil);
    simpan();
    if (simpanan['airSaatIsi'] == null) tangkiDiisi();
  }

  Widget kartuKecepatan(Map<String, dynamic> m) {
    final min = (m['minSpeed'] as num?)?.toDouble() ?? 80;
    final max = (m['maxSpeed'] as num?)?.toDouble() ?? 150;
    final kecepatan =
        (kecepatanGeser ?? (m['speed'] as num?)?.toDouble() ?? min).clamp(min, max);
    final persen = max > min ? ((kecepatan - min) / (max - min) * 100).round() : 0;
    final label = persen < 34
        ? 'Pelan'
        : persen < 67
            ? 'Sedang'
            : 'Cepat';
    return kaca(
      padding: const EdgeInsets.fromLTRB(16, 14, 16, 12),
      child: Column(
        children: [
          Row(
            children: [
              const Expanded(
                child: Text('Kecepatan mobil',
                    style: TextStyle(
                        fontSize: 15,
                        fontWeight: FontWeight.w800,
                        color: Colors.white)),
              ),
              Text.rich(TextSpan(children: [
                TextSpan(
                    text: '$label ',
                    style: const TextStyle(
                        fontSize: 20,
                        fontWeight: FontWeight.w800,
                        color: Color(0xFF7CD8FF))),
                TextSpan(
                    text: '$persen%',
                    style: const TextStyle(
                        fontSize: 14,
                        fontWeight: FontWeight.w700,
                        color: Colors.white70)),
              ])),
            ],
          ),
          SliderTheme(
            data: SliderTheme.of(context).copyWith(
              trackHeight: 10,
              activeTrackColor: const Color(0xFF5BC2F5),
              inactiveTrackColor: const Color(0xFF1D5A4E),
              thumbColor: Colors.white,
              overlayColor: Colors.white24,
              thumbShape: const RoundSliderThumbShape(enabledThumbRadius: 13),
            ),
            child: Slider(
              value: kecepatan,
              min: min,
              max: max,
              onChanged: (v) => setState(() => kecepatanGeser = v),
              onChangeEnd: (v) {
                perintahMobil('/speed?val=${v.round()}');
                Future.delayed(const Duration(seconds: 2), () {
                  if (mounted) setState(() => kecepatanGeser = null);
                });
              },
            ),
          ),
          const Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [
              Text('Pelan', style: TextStyle(fontSize: 12, color: hijauRedup)),
              Text('Sedang', style: TextStyle(fontSize: 12, color: hijauRedup)),
              Text('Cepat', style: TextStyle(fontSize: 12, color: hijauRedup)),
            ],
          ),
          if (m['slow'] == true)
            const Padding(
              padding: EdgeInsets.only(top: 8),
              child: Text('Ada halangan dekat: mobil otomatis berjalan pelan.',
                  style: TextStyle(
                      fontSize: 12,
                      fontWeight: FontWeight.w700,
                      color: Color(0xFFE0A030))),
            ),
        ],
      ),
    );
  }

  // ================== 7. LAPORAN PDF ==================

  void bukaLaporan() => buka(halamanLaporan);

  Widget halamanLaporan(BuildContext c) {
    final k = kesimpulan();
    final kini = DateTime.now();
    final (sekarang, berikut) = cuacaSekarang();
    final (lap, _) = laporanAktif;
    final hari = airTujuhHari(lap);
    final total7 = hari.fold<double>(0, (a, e) => a + e.$2);
    final sesi = daftarSesi();
    final data = modeContoh ? riwayatContoh() : riwayat;
    final persen = persenTanah;
    final besok = berikut.where((x) => !samaHari(x.waktu, kini)).toList();

    Widget judulKecil(String t) => Padding(
          padding: const EdgeInsets.only(top: 10, bottom: 3),
          child: Text(t,
              style: const TextStyle(
                  fontSize: 10.5,
                  fontWeight: FontWeight.w800,
                  letterSpacing: 0.5,
                  color: warnaHijau)),
        );
    Widget isiKecil(String t) => Text(t,
        style: const TextStyle(
            fontSize: 11.5, height: 1.4, color: Color(0xFF2F4A41)));
    Widget tombolKirim(String nama, IconData ikon, Color warna, Color latar,
        VoidCallback aksi) {
      return Column(
        children: [
          Material(
            color: latar,
            borderRadius: BorderRadius.circular(22),
            clipBehavior: Clip.antiAlias,
            child: InkWell(
              onTap: aksi,
              child: SizedBox(
                  width: 68, height: 68, child: Icon(ikon, color: warna, size: 30)),
            ),
          ),
          const SizedBox(height: 8),
          Text(nama,
              style:
                  const TextStyle(fontSize: 14, fontWeight: FontWeight.w800)),
        ],
      );
    }

    return halamanAnak(
      c,
      'Laporan PDF',
      kanan: modeContoh ? pilContoh() : null,
      isi: [
        GestureDetector(
          onTap: () => laporanPdf('bukaBerkas'),
          child: Container(
            padding: const EdgeInsets.all(18),
            decoration: BoxDecoration(
              color: Colors.white,
              borderRadius: BorderRadius.circular(18),
              boxShadow: const [
                BoxShadow(
                    color: Color(0x290E4D36),
                    blurRadius: 30,
                    offset: Offset(0, 10)),
              ],
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    avatarMaskot(36),
                    const SizedBox(width: 10),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          const Text('Laporan Pemantauan Kebun Sawi',
                              style: TextStyle(
                                  fontSize: 15, fontWeight: FontWeight.w800)),
                          Text(
                              'BU TANI \u00B7 ${lokasiCuaca ?? 'Duwet, Panarukan'} \u00B7 '
                              '${kini.day} ${namaBulan[kini.month - 1].substring(0, 3)} ${kini.year}',
                              style: const TextStyle(
                                  fontSize: 10.5, color: warnaTeks2)),
                        ],
                      ),
                    ),
                  ],
                ),
                judulKecil('KESIMPULAN'),
                isiKecil('${k.jawaban}. ${k.alasan}'
                    '${modeContoh ? ' (data contoh)' : ''}'),
                judulKecil('GRAFIK KELEMBAPAN TANAH'),
                SizedBox(
                  height: 56,
                  child: data.length >= 2
                      ? CustomPaint(
                          size: Size.infinite,
                          painter: GrafikGaris(
                              data,
                              batasKering,
                              batasAman,
                              persen != null && tanahKering
                                  ? warnaMerah
                                  : warnaHijau,
                              kecil: true))
                      : isiKecil('Belum cukup data.'),
                ),
                Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          judulKecil('CUACA'),
                          isiKecil(sekarang == null
                              ? 'Belum tersedia'
                              : 'Sekarang: ${sekarang.suhu}\u00B0 ${sekarang.keterangan.toLowerCase()}'
                                  '${berikut.isEmpty ? '' : '\n${duaAngka(berikut.first.waktu.hour)}.00: ${berikut.first.suhu}\u00B0 ${berikut.first.keterangan.toLowerCase()}'}'
                                  '${besok.isEmpty ? '' : '\nBesok: ${besok.map((x) => x.suhu).reduce(math.min)}\u00B0/${besok.map((x) => x.suhu).reduce(math.max)}\u00B0'}'),
                        ],
                      ),
                    ),
                    const SizedBox(width: 10),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          judulKecil('AIR 7 HARI'),
                          isiKecil('Hari ini: ${liter(lap?['airHariIni'])}\n'
                              'Total: ${hari.isEmpty ? '--' : liter(total7)}\n'
                              'Sesi siram: ${sesi.length}'),
                        ],
                      ),
                    ),
                  ],
                ),
                judulKecil('RIWAYAT SIRAM'),
                isiKecil(sesi.isEmpty
                    ? 'Belum ada.'
                    : sesi
                        .take(2)
                        .map((s) =>
                            '${s.mulai == null ? '-' : '${namaHariPendek(s.mulai!)} ${jamTitik(s.mulai!)}'}'
                            ' \u00B7 ${lamaPendek(s.detik)} \u00B7 ${liter(s.liter)}')
                        .join('\n')),
                judulKecil('KETERANGAN ALAT'),
                isiKecil('ESP32-C3 + sensor kelembapan tanah + OLED; mobil '
                    'penyiram ESP32 dengan pompa dan sensor ultrasonik.'),
                const SizedBox(height: 12),
                Row(
                  children: [
                    const Spacer(),
                    Column(
                      children: [
                        const Text('Mengetahui,',
                            style: TextStyle(fontSize: 11, color: warnaTeks2)),
                        const SizedBox(height: 24),
                        Container(width: 120, height: 1, color: warnaTeks2),
                        const SizedBox(height: 3),
                        const Text('Dosen Pembimbing',
                            style: TextStyle(fontSize: 11, color: warnaTeks2)),
                      ],
                    ),
                  ],
                ),
                const SizedBox(height: 10),
                const Center(
                  child: Text('Ketuk untuk membuka PDF lengkap',
                      style: TextStyle(
                          fontSize: 11.5,
                          fontWeight: FontWeight.w700,
                          color: warnaHijau)),
                ),
              ],
            ),
          ),
        ),
        const SizedBox(height: 22),
        const Text('Kirim laporan',
            style: TextStyle(fontSize: 18, fontWeight: FontWeight.w800)),
        const SizedBox(height: 12),
        Row(
          mainAxisAlignment: MainAxisAlignment.spaceBetween,
          children: [
            tombolKirim('WhatsApp', Icons.chat_outlined, warnaHijau,
                const Color(0xFFDDF3E3),
                () => laporanPdf('bagikanBerkas', paket: 'com.whatsapp')),
            tombolKirim('Email', Icons.mail_outline, const Color(0xFFD9622B),
                const Color(0xFFFDE3D6),
                () => laporanPdf('bagikanBerkas',
                    paket: 'com.google.android.gm')),
            tombolKirim('Drive', Icons.folder_outlined, warnaKuning,
                const Color(0xFFFFF0C2),
                () => laporanPdf('bagikanBerkas',
                    paket: 'com.google.android.apps.docs')),
            tombolKirim('Lainnya', Icons.share_outlined, warnaBiru,
                const Color(0xFFDDF0FF), () => laporanPdf('bagikanBerkas')),
          ],
        ),
        const SizedBox(height: 18),
        kartu(
          onTap: lihatPesanPengantar,
          padding: const EdgeInsets.all(14),
          child: Row(
            children: [
              avatarMaskot(42),
              const SizedBox(width: 12),
              const Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text('Pesan pembuka otomatis ikut terkirim',
                        style: TextStyle(
                            fontSize: 12,
                            fontWeight: FontWeight.w600,
                            color: warnaTeks2)),
                    Text('Halo, saya BU TANI ...',
                        maxLines: 1,
                        style: TextStyle(
                            fontSize: 16, fontWeight: FontWeight.w700)),
                  ],
                ),
              ),
              const Icon(Icons.visibility_outlined, color: warnaTeks2),
            ],
          ),
        ),
        const SizedBox(height: 14),
        tombolGaris('Kirim ringkasan teks (tanpa PDF)',
            Icons.chat_bubble_outline, bagikanTeks),
        const SizedBox(height: 10),
        TextButton.icon(
          onPressed: () => laporanPdf('bukaBerkas'),
          icon: const Icon(Icons.open_in_new),
          label: const Text('Buka PDF di HP ini'),
        ),
      ],
    );
  }

  void lihatPesanPengantar() {
    showDialog<void>(
      context: context,
      builder: (c) => AlertDialog(
        title: const Text('Pesan pembuka'),
        content: SingleChildScrollView(child: Text(pesanPengantar())),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(c), child: const Text('Tutup')),
        ],
      ),
    );
  }

  // ================== 8. ALAT DAN UJI ==================

  void bukaAlatUji() => buka(halamanAlatUji);

  Widget labelBagian(String t) => Padding(
        padding: const EdgeInsets.only(top: 22, bottom: 10, left: 4),
        child: Text(t,
            style: const TextStyle(
                fontSize: 12.5,
                fontWeight: FontWeight.w800,
                letterSpacing: 1,
                color: warnaHijau)),
      );

  Widget itemAlat(IconData ikon, Color warna, Color latar, String judul,
      String sub,
      {Widget? lencana, required VoidCallback aksi}) {
    return kartu(
      onTap: aksi,
      child: Row(
        children: [
          kotakIkon(ikon, warna, ukuran: 52, latar: latar),
          const SizedBox(width: 14),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(judul,
                    style: const TextStyle(
                        fontSize: 18, fontWeight: FontWeight.w800)),
                const SizedBox(height: 2),
                Text(sub,
                    style: const TextStyle(
                        fontSize: 13.5, height: 1.35, color: warnaTeks2)),
                if (lencana != null) ...[const SizedBox(height: 8), lencana],
              ],
            ),
          ),
          const Icon(Icons.chevron_right, color: warnaTeks2),
        ],
      ),
    );
  }

  Widget halamanAlatUji(BuildContext c) {
    final uji = daftarUji;
    return halamanAnak(c, 'Alat dan Uji', isi: [
      Container(
        padding: const EdgeInsets.fromLTRB(18, 14, 12, 14),
        decoration: BoxDecoration(
            color: const Color(0xFFFFF3D6),
            borderRadius: BorderRadius.circular(22)),
        child: Row(
          children: [
            const Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text('Mode Contoh',
                      style:
                          TextStyle(fontSize: 17, fontWeight: FontWeight.w800)),
                  Text('Data tiruan untuk presentasi tanpa alat.',
                      style: TextStyle(fontSize: 13, color: warnaTeks2)),
                ],
              ),
            ),
            Switch(
                value: modeContoh,
                activeTrackColor: warnaHijau,
                onChanged: ubahModeContoh),
          ],
        ),
      ),
      labelBagian('PENGATURAN SENSOR'),
      itemAlat(
        Icons.gps_fixed,
        warnaKuning,
        const Color(0xFFFFF1CC),
        'Kalibrasi sensor',
        'Atur titik kering dan titik basah agar persen sesuai sensormu.',
        lencana: setelanTerbaca || modeContoh
            ? pil('ADC kering ${angkaTitik(adcKering)} \u00B7 basah ${angkaTitik(adcBasah)}',
                ukuran: 11)
            : pil('Alat belum terbaca',
                latar: const Color(0xFFFFE8C7),
                warna: const Color(0xFF8A5A00),
                ukuran: 11),
        aksi: () => bukaKalibrasi(),
      ),
      const SizedBox(height: 12),
      itemAlat(
        Icons.tune,
        warnaHijau,
        warnaHijauMuda,
        'Batas kelembapan',
        'Kering di bawah $batasKering%, aman mulai $batasAman%.',
        aksi: bukaBatas,
      ),
      labelBagian('DATA PENGUJIAN'),
      itemAlat(
        Icons.radio_button_checked,
        warnaBiru,
        const Color(0xFFDDF0FF),
        'Catat pengujian',
        'Rekam satu sesi uji: kelembapan awal, akhir, lama semprot, air.',
        lencana: ujiJalan != null
            ? pil('1 uji berjalan',
                latar: const Color(0xFFDDF0FF),
                warna: const Color(0xFF1C6FA8),
                ukuran: 11)
            : uji.isNotEmpty
                ? pil('${uji.length} uji tersimpan',
                    latar: const Color(0xFFEEF2EA),
                    warna: warnaTeks2,
                    ukuran: 11)
                : null,
        aksi: bukaCatatUji,
      ),
      const SizedBox(height: 12),
      itemAlat(
        Icons.download_outlined,
        warnaUngu,
        const Color(0xFFECE6FF),
        'Ekspor data',
        'Simpan data sebagai CSV atau Excel.',
        aksi: bukaEkspor,
      ),
      labelBagian('LAINNYA'),
      itemAlat(
        Icons.notifications_active_outlined,
        warnaMerah,
        const Color(0xFFFFE1E4),
        'Tes notifikasi',
        'Coba pop-up peringatan di HP ini.',
        aksi: tesNotifikasi,
      ),
    ]);
  }

  // ================== 9. KALIBRASI ==================

  void bukaKalibrasi() {
    setState(() {
      kalibrasiTerbuka = true;
      adcTerbaru.clear();
      waktuAdc = null;
      kalKering = null;
      kalBasah = null;
      kalDikirim = null;
    });
    timerKalibrasi?.cancel();
    if (modeContoh) {
      final acak = math.Random();
      timerKalibrasi = Timer.periodic(const Duration(seconds: 2), (_) {
        final dasar = kalKering == null ? 3200 : 1241;
        setState(() {
          adcTerbaru.add(dasar + acak.nextInt(24) - 12);
          if (adcTerbaru.length > 6) adcTerbaru.removeAt(0);
          waktuAdc = DateTime.now();
        });
      });
    } else {
      // Alat mengirim angka ADC tiap 4 detik selama 3 menit; diperpanjang selama layar terbuka
      kirimPerintahAlat('ukur 180');
      timerKalibrasi = Timer.periodic(
          const Duration(seconds: 150), (_) => kirimPerintahAlat('ukur 180'));
    }
    buka(halamanKalibrasi).then((_) {
      timerKalibrasi?.cancel();
      timerKalibrasi = null;
      if (!modeContoh) kirimPerintahAlat('ukur 0'); // hemat kuota internet
      if (mounted) setState(() => kalibrasiTerbuka = false);
    });
  }

  Widget nomorLangkah(int n, {bool aktif = true}) {
    return Container(
      width: 34,
      height: 34,
      alignment: Alignment.center,
      decoration: BoxDecoration(
          color: aktif ? warnaHijauTua : const Color(0xFFE3EAE3),
          shape: BoxShape.circle),
      child: Text('$n',
          style: TextStyle(
              fontWeight: FontWeight.w800,
              color: aktif ? Colors.white : warnaTeks2)),
    );
  }

  Widget halamanKalibrasi(BuildContext c) {
    final adc = adcTerbaru.isEmpty ? null : adcTerbaru.last;
    final waktu = waktuAdc;
    final basi = waktu == null ||
        DateTime.now().difference(waktu) > const Duration(seconds: 25);
    final tiga = adcTerbaru.length >= 3
        ? adcTerbaru.sublist(adcTerbaru.length - 3)
        : <int>[];
    final stabil =
        tiga.isNotEmpty && tiga.reduce(math.max) - tiga.reduce(math.min) <= 40;
    final langkah = kalKering == null
        ? 1
        : kalBasah == null
            ? 2
            : 3;

    Widget langkahAktif(int no, String judul, String ajakan, String tombol,
        VoidCallback simpanTitik) {
      return Container(
        padding: const EdgeInsets.all(18),
        decoration: BoxDecoration(
          color: Colors.white,
          borderRadius: BorderRadius.circular(24),
          border: Border.all(color: warnaHijau, width: 2),
          boxShadow: bayangan,
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                nomorLangkah(no),
                const SizedBox(width: 12),
                Text(judul,
                    style: const TextStyle(
                        fontSize: 18, fontWeight: FontWeight.w800)),
              ],
            ),
            const SizedBox(height: 10),
            Text(ajakan,
                style: const TextStyle(
                    fontSize: 14, height: 1.4, color: warnaTeks2)),
            const SizedBox(height: 12),
            Container(
              padding: const EdgeInsets.all(16),
              decoration: BoxDecoration(
                  color: const Color(0xFF0B1F1A),
                  borderRadius: BorderRadius.circular(18)),
              child: Row(
                children: [
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        const Text('Nilai ADC sekarang',
                            style: TextStyle(
                                fontSize: 12,
                                fontWeight: FontWeight.w600,
                                color: hijauRedup)),
                        const SizedBox(height: 4),
                        Text(adc == null ? '----' : angkaTitik(adc),
                            style: const TextStyle(
                                fontFamily: 'monospace',
                                fontSize: 36,
                                fontWeight: FontWeight.w700,
                                color: Color(0xFF7CF2CB))),
                      ],
                    ),
                  ),
                  Container(
                    padding:
                        const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
                    decoration: BoxDecoration(
                        color: Colors.white.withValues(alpha: 0.1),
                        borderRadius: BorderRadius.circular(20)),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Container(
                          width: 9,
                          height: 9,
                          decoration: BoxDecoration(
                              shape: BoxShape.circle,
                              color: basi
                                  ? warnaAbu
                                  : stabil
                                      ? const Color(0xFF22C55E)
                                      : warnaKuningTerang),
                        ),
                        const SizedBox(width: 6),
                        Text(
                            basi
                                ? 'Menunggu'
                                : stabil
                                    ? 'Stabil'
                                    : 'Belum stabil',
                            style: const TextStyle(
                                fontSize: 12,
                                fontWeight: FontWeight.w700,
                                color: Colors.white)),
                      ],
                    ),
                  ),
                ],
              ),
            ),
            if (basi && !modeContoh)
              const Padding(
                padding: EdgeInsets.only(top: 8),
                child: Text(
                  'Menunggu angka dari alat (±15 detik). Pastikan alat tanah '
                  'menyala dan tersambung ke WiFi rumah.',
                  style: TextStyle(fontSize: 12, color: warnaTeks2),
                ),
              ),
            const SizedBox(height: 12),
            tombolGelap(tombol, Icons.check,
                adc == null || basi ? null : simpanTitik),
          ],
        ),
      );
    }

    Widget langkahSelesai(int no, String judul, String ket, VoidCallback ulangi) {
      return Container(
        padding: const EdgeInsets.fromLTRB(14, 12, 6, 12),
        decoration: BoxDecoration(
            color: const Color(0xFFE3F4E8),
            borderRadius: BorderRadius.circular(20)),
        child: Row(
          children: [
            Container(
              width: 34,
              height: 34,
              decoration: const BoxDecoration(
                  color: warnaHijau, shape: BoxShape.circle),
              child: const Icon(Icons.check, color: Colors.white, size: 20),
            ),
            const SizedBox(width: 12),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text('$no. $judul',
                      style: const TextStyle(
                          fontSize: 15, fontWeight: FontWeight.w800)),
                  Text(ket,
                      style:
                          const TextStyle(fontSize: 12.5, color: warnaTeks2)),
                ],
              ),
            ),
            TextButton(onPressed: ulangi, child: const Text('Ulangi')),
          ],
        ),
      );
    }

    Widget langkahTunggu(int no, String judul) {
      return Opacity(
        opacity: 0.6,
        child: kartu(
          child: Row(
            children: [
              nomorLangkah(no, aktif: false),
              const SizedBox(width: 12),
              Text(judul,
                  style: const TextStyle(
                      fontSize: 17, fontWeight: FontWeight.w800)),
            ],
          ),
        ),
      );
    }

    final rd = kalKering, rw = kalBasah;
    final tersimpan = !modeContoh &&
        kalKirimRd != null &&
        rd == kalKirimRd &&
        rw == kalKirimRw &&
        adcKering == kalKirimRd &&
        adcBasah == kalKirimRw;
    final terkirim = kalDikirim != null && rd == kalKirimRd && rw == kalKirimRw;

    return halamanAnak(
      c,
      'Kalibrasi sensor',
      kanan: modeContoh ? pilContoh('Angka contoh') : null,
      isi: [
        const Text(
          'Dua titik ini membuat persen kelembapan sesuai dengan sensor dan '
          'tanah yang kamu pakai.',
          style: TextStyle(fontSize: 15, height: 1.4, color: warnaTeks2),
        ),
        const SizedBox(height: 6),
        Text(
            'Kalibrasi di alat sekarang: kering ${angkaTitik(adcKering)}, '
            'basah ${angkaTitik(adcBasah)}.',
            style: const TextStyle(fontSize: 12.5, color: warnaTeks2)),
        const SizedBox(height: 14),
        if (langkah == 1)
          langkahAktif(
              1,
              'Titik kering',
              'Angkat sensor dari tanah, lap sampai kering, lalu biarkan di '
                  'udara. Tunggu angka stabil.',
              'Simpan titik kering',
              () => setState(() => kalKering = adc))
        else
          langkahSelesai(
              1,
              'Titik kering tersimpan',
              'Sensor di udara kering \u00B7 nilai ADC ${angkaTitik(rd!)} = 0%',
              () => setState(() {
                    kalKering = null;
                    kalBasah = null;
                  })),
        const SizedBox(height: 12),
        if (langkah == 1)
          langkahTunggu(2, 'Titik basah')
        else if (langkah == 2)
          langkahAktif(
              2,
              'Titik basah',
              'Celupkan ujung sensor ke air atau tanah yang sudah dijenuhkan, '
                  'lalu tunggu angka stabil.',
              'Simpan titik basah',
              () => setState(() => kalBasah = adc))
        else
          langkahSelesai(
              2,
              'Titik basah tersimpan',
              'Sensor di air \u00B7 nilai ADC ${angkaTitik(rw!)} = 100%',
              () => setState(() => kalBasah = null)),
        const SizedBox(height: 12),
        kartu(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                children: [
                  nomorLangkah(3, aktif: langkah == 3),
                  const SizedBox(width: 12),
                  const Text('Hasil kalibrasi',
                      style:
                          TextStyle(fontSize: 18, fontWeight: FontWeight.w800)),
                ],
              ),
              const SizedBox(height: 14),
              Container(
                height: 12,
                decoration: BoxDecoration(
                  borderRadius: BorderRadius.circular(6),
                  gradient: const LinearGradient(colors: [
                    Color(0xFFE24B57),
                    Color(0xFFF4B544),
                    Color(0xFF1E8A55)
                  ]),
                ),
              ),
              const SizedBox(height: 6),
              Row(
                mainAxisAlignment: MainAxisAlignment.spaceBetween,
                children: [
                  Text('0% = ${rd == null ? '?' : angkaTitik(rd)}',
                      style: const TextStyle(fontWeight: FontWeight.w700)),
                  Text('100% = ${rw == null ? '?' : angkaTitik(rw)}',
                      style: const TextStyle(fontWeight: FontWeight.w700)),
                ],
              ),
              const SizedBox(height: 8),
              const Text(
                'Nilai di antaranya dihitung lurus (linear). Hasilnya dikirim ke '
                'alat tanah dan disimpan di memorinya, jadi layar OLED dan '
                'notifikasi ikut memakai angka baru.',
                style: TextStyle(fontSize: 12.5, height: 1.4, color: warnaTeks2),
              ),
              if (rd != null && rw != null) ...[
                const SizedBox(height: 12),
                if ((rd - rw).abs() < 100)
                  const Text(
                    'Selisih titik kering dan basah terlalu kecil (minimal 100). '
                    'Ulangi pengukuran.',
                    style: TextStyle(
                        color: warnaMerahTua, fontWeight: FontWeight.w700),
                  )
                else if (tersimpan)
                  pesanOk('Tersimpan di alat. Persen kelembapan sekarang memakai '
                      'kalibrasi baru.')
                else if (terkirim)
                  pesanTunggu(kalDikirim!, kirimKalibrasi)
                else
                  tombolGelap('Kirim ke alat', Icons.send, kirimKalibrasi),
              ],
            ],
          ),
        ),
      ],
    );
  }

  Future<void> kirimKalibrasi() async {
    final rd = kalKering, rw = kalBasah;
    if (rd == null || rw == null) return;
    if (modeContoh) {
      pesan('Mode Contoh: kalibrasi tidak dikirim ke alat.');
      return;
    }
    setState(() {
      kalDikirim = DateTime.now();
      kalKirimRd = rd;
      kalKirimRw = rw;
    });
    if (!await kirimPerintahAlat('kal rd=$rd rw=$rw')) {
      setState(() => kalDikirim = null);
      pesan('Gagal mengirim. Periksa internet HP.');
    }
  }

  // ================== 10. BATAS KELEMBAPAN ==================

  int? kirimKb, kirimAb;

  void bukaBatas() {
    setState(() {
      editKb = batasKering;
      editAb = batasAman;
      batasDikirim = null;
    });
    buka(halamanBatas);
  }

  Future<void> simpanBatas() async {
    if (modeContoh) {
      setState(() {
        contohKb = editKb;
        contohAb = editAb;
      });
      pesan('Mode Contoh: batas contoh diubah.');
      return;
    }
    setState(() {
      batasDikirim = DateTime.now();
      kirimKb = editKb;
      kirimAb = editAb;
    });
    if (!await kirimPerintahAlat('atur kb=$editKb ab=$editAb')) {
      setState(() => batasDikirim = null);
      pesan('Gagal mengirim. Periksa internet HP.');
    }
  }

  Widget halamanBatas(BuildContext c) {
    final samaAlat = editKb == batasKering && editAb == batasAman;
    final terkirim =
        batasDikirim != null && editKb == kirimKb && editAb == kirimAb;

    Widget tombolKecil(String t, VoidCallback aksi, {bool terang = false}) {
      return Material(
        color: terang ? const Color(0xFFE3F4E8) : warnaHijauTua,
        borderRadius: BorderRadius.circular(14),
        child: InkWell(
          borderRadius: BorderRadius.circular(14),
          onTap: aksi,
          child: SizedBox(
            width: 46,
            height: 46,
            child: Center(
              child: Text(t,
                  style: TextStyle(
                      fontSize: 22,
                      fontWeight: FontWeight.w800,
                      color: terang ? warnaHijauTua : Colors.white)),
            ),
          ),
        ),
      );
    }

    Widget barisAtur(String judul, String ket, int nilai, void Function(int) ubah) {
      return Row(
        children: [
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(judul,
                    style: const TextStyle(
                        fontSize: 17, fontWeight: FontWeight.w800)),
                Text(ket,
                    style: const TextStyle(fontSize: 13, color: warnaTeks2)),
              ],
            ),
          ),
          tombolKecil('\u2212', () => ubah(nilai - 5), terang: true),
          SizedBox(
            width: 64,
            child: Text('$nilai%',
                textAlign: TextAlign.center,
                style:
                    const TextStyle(fontSize: 20, fontWeight: FontWeight.w800)),
          ),
          tombolKecil('+', () => ubah(nilai + 5)),
        ],
      );
    }

    return halamanAnak(c, 'Batas kelembapan',
        kanan: modeContoh ? pilContoh() : null,
        isi: [
          kartu(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const Text('Zona kelembapan tanah',
                    style:
                        TextStyle(fontSize: 17, fontWeight: FontWeight.w800)),
                const SizedBox(height: 14),
                SizedBox(
                  height: 54,
                  child: CustomPaint(
                      size: Size.infinite,
                      painter: ZonaKelembapan(editKb, editAb)),
                ),
              ],
            ),
          ),
          const SizedBox(height: 12),
          kartu(
            child: Column(
              children: [
                barisAtur(
                    'Dianggap kering',
                    'Notifikasi muncul di bawah nilai ini.',
                    editKb,
                    (v) => setState(() {
                          editKb = v.clamp(5, 90);
                          if (editAb < editKb + 5) {
                            editAb = math.min(100, editKb + 5);
                          }
                        })),
                const Divider(height: 28, color: Color(0xFFEEF2EA)),
                barisAtur(
                    'Dianggap aman lagi',
                    'Status aman mulai nilai ini.',
                    editAb,
                    (v) => setState(() => editAb = v.clamp(editKb + 5, 100))),
              ],
            ),
          ),
          const SizedBox(height: 12),
          Container(
            padding: const EdgeInsets.all(16),
            decoration: BoxDecoration(
                color: const Color(0xFFE3F1FB),
                borderRadius: BorderRadius.circular(20)),
            child: const Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Icon(Icons.info_outline, color: Color(0xFF1C6FA8)),
                SizedBox(width: 10),
                Expanded(
                  child: Text(
                    'Jarak antara dua batas mencegah notifikasi bolak-balik saat '
                    'kelembapan naik turun di sekitar batas. Sesuaikan angkanya '
                    'dengan hasil kalibrasi dan kondisi tanaman di kebun.',
                    style: TextStyle(
                        fontSize: 13.5, height: 1.45, color: Color(0xFF1F4E6E)),
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(height: 12),
          kartu(
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const Icon(Icons.notifications_none, color: warnaHijau),
                const SizedBox(width: 10),
                Expanded(
                  child: Text.rich(TextSpan(
                    style: const TextStyle(fontSize: 14, height: 1.45),
                    children: [
                      const TextSpan(text: 'Notifikasi muncul saat kelembapan '),
                      TextSpan(
                          text: 'di bawah $editKb%',
                          style: const TextStyle(fontWeight: FontWeight.w800)),
                      const TextSpan(text: ', dan status kembali aman saat '),
                      TextSpan(
                          text: '$editAb% atau lebih',
                          style: const TextStyle(fontWeight: FontWeight.w800)),
                      const TextSpan(text: '.'),
                    ],
                  )),
                ),
              ],
            ),
          ),
          const SizedBox(height: 16),
          if (!modeContoh && samaAlat && setelanTerbaca && batasDikirim != null)
            pesanOk('Tersimpan di alat tanah.')
          else if (!modeContoh && terkirim && !samaAlat)
            pesanTunggu(batasDikirim!, simpanBatas)
          else
            tombolGelap('Simpan ke alat', Icons.check, simpanBatas),
          if (!modeContoh && !setelanTerbaca)
            const Padding(
              padding: EdgeInsets.only(top: 10),
              child: Text(
                'Angka di alat belum terbaca. Pastikan alat tanah menyala dan '
                'sudah memakai program terbaru.',
                style: TextStyle(fontSize: 12, color: warnaTeks2),
              ),
            ),
        ]);
  }

  // ================== 11. CATAT PENGUJIAN ==================

  void bukaCatatUji() => buka(halamanCatatUji);

  Widget halamanCatatUji(BuildContext c) {
    final u = ujiJalan;
    final daftar = daftarUji;
    return halamanAnak(
      c,
      'Catat pengujian',
      kanan: modeContoh ? pilContoh() : null,
      isi: [
        if (u != null) kartuUjiJalan(u) else kartuMulaiUji(),
        const SizedBox(height: 12),
        if (u != null) ...[
          kartu(
            padding: const EdgeInsets.fromLTRB(16, 12, 16, 4),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const Text('Catatan (opsional)',
                    style: TextStyle(
                        fontSize: 13,
                        fontWeight: FontWeight.w700,
                        color: warnaTeks2)),
                TextField(
                  controller: catatanUji,
                  decoration: const InputDecoration(
                      hintText: 'Misal: tanah liat, siang hari',
                      border: InputBorder.none),
                ),
              ],
            ),
          ),
          const SizedBox(height: 12),
        ],
        kartu(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              judulKartu('Uji sebelumnya',
                  kanan: Text('${daftar.length} uji',
                      style: const TextStyle(
                          fontSize: 12,
                          fontWeight: FontWeight.w700,
                          color: warnaTeks2))),
              const SizedBox(height: 10),
              if (daftar.isEmpty)
                const Text('Belum ada uji tersimpan.',
                    style: TextStyle(color: warnaTeks2))
              else
                tabelUji(daftar),
            ],
          ),
        ),
        const SizedBox(height: 10),
        const Text(
          'Air dan lama semprot dihitung dari catatan air mobil (debit pompa '
          '\u00D7 lama pompa menyala). Tekan lama sebuah baris untuk menghapus.',
          style: TextStyle(fontSize: 11.5, color: warnaTeks2),
        ),
      ],
    );
  }

  Widget kartuMulaiUji() {
    return kartu(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              kotakIkon(Icons.science_outlined, warnaBiru,
                  latar: const Color(0xFFDDF0FF)),
              const SizedBox(width: 12),
              const Text('Mulai uji baru',
                  style: TextStyle(fontSize: 18, fontWeight: FontWeight.w800)),
            ],
          ),
          const SizedBox(height: 10),
          const Text(
            '1. Tekan Mulai: kelembapan awal dicatat.\n'
            '2. Siram tanaman dengan mobil.\n'
            '3. Tunggu air meresap, lalu tekan Selesai: kelembapan akhir, '
            'lama semprot dan air terpakai ikut dicatat.',
            style: TextStyle(fontSize: 13.5, height: 1.5, color: warnaTeks2),
          ),
          const SizedBox(height: 14),
          tombolGelap('Mulai uji', Icons.play_arrow_rounded, mulaiUji),
        ],
      ),
    );
  }

  Widget kartuUjiJalan(Map<String, dynamic> u) {
    final mulai = waktuMs(u['mulai']) ?? DateTime.now();
    final (literUji, detikUji) = hasilUjiSementara();
    final persen = persenTanah;
    final debit = laporanAktif.$1?['debit'];
    Widget sel(String judul, String nilai, {Color warna = Colors.white}) {
      return Container(
        padding: const EdgeInsets.all(12),
        decoration: BoxDecoration(
            color: Colors.white.withValues(alpha: 0.12),
            borderRadius: BorderRadius.circular(16)),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(judul,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(
                    fontSize: 11.5,
                    fontWeight: FontWeight.w600,
                    color: Colors.white70)),
            const SizedBox(height: 2),
            Text(nilai,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                    fontSize: 18, fontWeight: FontWeight.w800, color: warna)),
          ],
        ),
      );
    }

    Widget tombolWarna(String t, Color latar, Color warna, VoidCallback aksi) {
      return Material(
        color: latar,
        borderRadius: BorderRadius.circular(18),
        child: InkWell(
          borderRadius: BorderRadius.circular(18),
          onTap: aksi,
          child: SizedBox(
            height: 54,
            child: Center(
              child: Text(t,
                  style: TextStyle(
                      fontSize: 17, fontWeight: FontWeight.w800, color: warna)),
            ),
          ),
        ),
      );
    }

    return Container(
      padding: const EdgeInsets.all(18),
      decoration: BoxDecoration(
        gradient: const LinearGradient(
            begin: Alignment.topLeft,
            end: Alignment.bottomRight,
            colors: [Color(0xFF1E8A55), Color(0xFF0E4D36)]),
        borderRadius: BorderRadius.circular(24),
        boxShadow: const [
          BoxShadow(
              color: Color(0x400E4D36), blurRadius: 24, offset: Offset(0, 10)),
        ],
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              const TitikDenyut(),
              const SizedBox(width: 8),
              Text('Uji ${u['no']} berjalan',
                  style: const TextStyle(
                      fontSize: 16,
                      fontWeight: FontWeight.w800,
                      color: Colors.white)),
              const Spacer(),
              StreamBuilder<int>(
                stream: Stream<int>.periodic(const Duration(seconds: 1), (i) => i),
                builder: (_, __) {
                  final d = DateTime.now().difference(mulai);
                  return Text(
                      '${duaAngka(d.inMinutes)}:${duaAngka(d.inSeconds % 60)}',
                      style: const TextStyle(
                          fontFamily: 'monospace',
                          fontSize: 28,
                          fontWeight: FontWeight.w700,
                          color: Colors.white));
                },
              ),
            ],
          ),
          const SizedBox(height: 14),
          Row(
            children: [
              Expanded(child: sel('Kelembapan awal', '${u['awal']}%')),
              const SizedBox(width: 10),
              Expanded(
                  child: sel('Sekarang', persen == null ? '--' : '$persen%',
                      warna: const Color(0xFF7CF2CB))),
            ],
          ),
          const SizedBox(height: 10),
          Row(
            children: [
              Expanded(
                  child: sel('Lama semprot',
                      detikUji == null ? '--' : lamaPendek(detikUji))),
              const SizedBox(width: 8),
              Expanded(
                  child: sel('Air terpakai',
                      literUji == null ? '--' : liter(literUji))),
              const SizedBox(width: 8),
              Expanded(
                  child: sel(
                      'Debit pompa',
                      debit is num
                          ? '${(debit / 1000).toStringAsFixed(1).replaceAll('.', ',')} L/mnt'
                          : '--')),
            ],
          ),
          if (u['airAwal'] == null)
            const Padding(
              padding: EdgeInsets.only(top: 8),
              child: Text(
                'Mobil tidak terbaca saat uji dimulai, jadi air terpakai tidak '
                'bisa dihitung.',
                style: TextStyle(fontSize: 11.5, color: Colors.white70),
              ),
            ),
          const SizedBox(height: 14),
          Row(
            children: [
              Expanded(
                flex: 3,
                child: tombolWarna('Selesai uji', warnaKuningTerang,
                    const Color(0xFF2A1B03), selesaiUji),
              ),
              const SizedBox(width: 10),
              Expanded(
                flex: 2,
                child: tombolWarna(
                    'Batal',
                    Colors.white.withValues(alpha: 0.15),
                    Colors.white,
                    () => konfirmasi('Batalkan uji?',
                        'Data uji ini tidak akan disimpan.', batalUji)),
              ),
            ],
          ),
        ],
      ),
    );
  }

  Widget tabelUji(List<Map<String, dynamic>> daftar) {
    const gaya = TextStyle(
        fontSize: 12, fontWeight: FontWeight.w700, color: warnaTeks2);
    const isi = TextStyle(fontSize: 15, fontWeight: FontWeight.w800);
    Widget baris(List<Widget> sel) => Row(children: [
          SizedBox(width: 34, child: sel[0]),
          Expanded(flex: 3, child: sel[1]),
          Expanded(flex: 3, child: sel[2]),
          Expanded(flex: 4, child: sel[3]),
          Expanded(flex: 3, child: sel[4]),
        ]);
    return Column(
      children: [
        baris(const [
          Text('No', style: gaya),
          Text('Awal', style: gaya),
          Text('Akhir', style: gaya),
          Text('Lama', style: gaya),
          Text('Air', style: gaya),
        ]),
        for (final u in daftar) ...[
          const Divider(height: 18, color: Color(0xFFEEF2EA)),
          GestureDetector(
            behavior: HitTestBehavior.opaque,
            onLongPress: modeContoh
                ? null
                : () => konfirmasi('Hapus uji ${u['no']}?',
                    'Catatan uji ini dihapus dari HP.', () => hapusUji(u)),
            child: baris([
              Text('${u['no']}',
                  style: const TextStyle(fontSize: 14, color: warnaTeks2)),
              Text(u['awal'] == null ? '--' : '${u['awal']}%', style: isi),
              Text(u['akhir'] == null ? '--' : '${u['akhir']}%',
                  style: isi.copyWith(
                      color: (u['akhir'] as num? ?? 0) > (u['awal'] as num? ?? 0)
                          ? warnaHijau
                          : warnaTeks)),
              Text(u['detik'] is num ? lamaPendek((u['detik'] as num).toInt()) : '--',
                  style: isi),
              Text(liter(u['liter']), style: isi),
            ]),
          ),
        ],
      ],
    );
  }

  // ================== 12. EKSPOR DATA ==================

  void bukaEkspor() {
    muatRiwayatHp();
    buka(halamanEkspor);
  }

  Widget pilihan(String teks, bool aktif, VoidCallback aksi) {
    return Material(
      color: aktif ? warnaHijauTua : const Color(0xFFEEF2EA),
      borderRadius: BorderRadius.circular(20),
      child: InkWell(
        borderRadius: BorderRadius.circular(20),
        onTap: aksi,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              if (aktif) ...[
                const Icon(Icons.check, size: 16, color: Colors.white),
                const SizedBox(width: 6),
              ],
              Text(teks,
                  style: TextStyle(
                      fontSize: 14,
                      fontWeight: FontWeight.w700,
                      color: aktif ? Colors.white : warnaTeks2)),
            ],
          ),
        ),
      ),
    );
  }

  Widget halamanEkspor(BuildContext c) {
    final jenis = eksporTerpilih;
    final contoh = jenis.isEmpty ? <List<Object?>>[] : tabelEkspor(jenis.first);
    Widget segmen(String t, bool aktif, VoidCallback aksi) {
      return GestureDetector(
        onTap: aksi,
        child: Container(
          height: 46,
          alignment: Alignment.center,
          decoration: BoxDecoration(
              color: aktif ? warnaHijauTua : Colors.transparent,
              borderRadius: BorderRadius.circular(13)),
          child: Text(t,
              style: TextStyle(
                  fontSize: 15,
                  fontWeight: FontWeight.w800,
                  color: aktif ? Colors.white : warnaTeks2)),
        ),
      );
    }

    const mono = TextStyle(fontFamily: 'monospace', fontSize: 12);
    return halamanAnak(
      c,
      'Ekspor data',
      kanan: modeContoh ? pilContoh() : null,
      isi: [
        kartu(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const Text('Pilih data',
                  style: TextStyle(fontSize: 17, fontWeight: FontWeight.w800)),
              const SizedBox(height: 12),
              Wrap(
                spacing: 8,
                runSpacing: 8,
                children: [
                  for (final e in namaData.entries)
                    pilihan(e.value, eksporData.contains(e.key), () {
                      setState(() {
                        if (!eksporData.remove(e.key)) eksporData.add(e.key);
                      });
                    }),
                ],
              ),
            ],
          ),
        ),
        const SizedBox(height: 12),
        kartu(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const Text('Rentang waktu',
                  style: TextStyle(fontSize: 17, fontWeight: FontWeight.w800)),
              const SizedBox(height: 12),
              Wrap(
                spacing: 8,
                runSpacing: 8,
                children: [
                  for (final e in namaRentang.entries)
                    pilihan(e.value, eksporRentang == e.key,
                        () => setState(() => eksporRentang = e.key)),
                ],
              ),
            ],
          ),
        ),
        const SizedBox(height: 12),
        kartu(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const Text('Format file',
                  style: TextStyle(fontSize: 17, fontWeight: FontWeight.w800)),
              const SizedBox(height: 12),
              Container(
                padding: const EdgeInsets.all(4),
                decoration: BoxDecoration(
                    color: const Color(0xFFEEF2EA),
                    borderRadius: BorderRadius.circular(16)),
                child: Row(
                  children: [
                    Expanded(
                        child: segmen('CSV', !eksporExcel,
                            () => setState(() => eksporExcel = false))),
                    Expanded(
                        child: segmen('Excel (.xlsx)', eksporExcel,
                            () => setState(() => eksporExcel = true))),
                  ],
                ),
              ),
            ],
          ),
        ),
        const SizedBox(height: 12),
        kartu(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  const Expanded(
                    child: Text('Pratinjau',
                        style: TextStyle(
                            fontSize: 17, fontWeight: FontWeight.w800)),
                  ),
                  Text(namaEkspor, style: mono.copyWith(color: warnaTeks2)),
                ],
              ),
              const SizedBox(height: 8),
              if (contoh.length <= 1)
                Text(
                    jenis.isEmpty
                        ? 'Pilih minimal satu data.'
                        : 'Belum ada data ${namaData[jenis.first]!.toLowerCase()} '
                            'pada rentang ini.',
                    style: const TextStyle(color: warnaTeks2))
              else
                for (int r = 0; r < math.min(4, contoh.length); r++) ...[
                  if (r > 0) const Divider(height: 14, color: Color(0xFFEEF2EA)),
                  Row(
                    children: [
                      for (int k = 0; k < math.min(3, contoh[r].length); k++)
                        Expanded(
                          flex: k == 0 ? 5 : 4,
                          child: Text(
                            selCsv(contoh[r][k]),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: mono.copyWith(
                              fontWeight:
                                  r == 0 ? FontWeight.w700 : FontWeight.w400,
                              color: r == 0
                                  ? warnaTeks2
                                  : contoh[r][k] == 'Kering'
                                      ? warnaMerahTua
                                      : warnaTeks,
                            ),
                          ),
                        ),
                    ],
                  ),
                ],
              if (contoh.length > 1)
                Padding(
                  padding: const EdgeInsets.only(top: 8),
                  child: Text('${contoh.length - 1} baris'
                      '${jenis.length > 1 ? ' (+ ${jenis.length - 1} data lain)' : ''}',
                      style: const TextStyle(fontSize: 12, color: warnaTeks2)),
                ),
            ],
          ),
        ),
        const SizedBox(height: 8),
        const Text(
          'Kelembapan tanah tersimpan di HP sejak aplikasi versi ini dipasang '
          '(paling lama 35 hari). Pemakaian air mengikuti catatan 7 hari dari mobil.',
          style: TextStyle(fontSize: 11.5, color: warnaTeks2),
        ),
        const SizedBox(height: 14),
        tombolGelap('Ekspor dan bagikan', Icons.ios_share, eksporSekarang),
      ],
    );
  }


  // ================== BAGIAN LAMA (logika laporan, cuaca, kesimpulan) ==================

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
    if (persen < batasKering || tanahKering) {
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
    if (persen < batasAman + 10) {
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
    b.writeln('- Batas kering: di bawah $batasKering%, aman lagi mulai $batasAman%');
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

  /// Pesan ramah yang ikut terkirim bersama PDF (WhatsApp, email, dll.).
  String pesanPengantar() {
    final w = DateTime.now();
    final salam = w.hour < 11
        ? 'Selamat pagi'
        : w.hour < 15
            ? 'Selamat siang'
            : w.hour < 18
                ? 'Selamat sore'
                : 'Selamat malam';
    final k = kesimpulan();
    final persen = persenTanah;
    final (lap, _) = laporanAktif;
    final airHariIni = lap?['airHariIni'];
    final airTotal = lap?['airTotal'];
    final sesi = daftarSesi();
    final (sekarang, _) = cuacaSekarang();

    final b = StringBuffer();
    b.writeln('$salam Bapak/Ibu \u{1F64F}\u{1F33E}');
    b.writeln();
    b.writeln('Halo, saya *BU TANI* \u{1F469}\u200D\u{1F33E}, asisten pintar '
        'penjaga kebun yang memantau tanah dan menyiram tanaman secara otomatis.');
    b.writeln();
    b.writeln('Berikut laporan kebun hari *${tanggalPanjang(w)}* '
        'pukul ${jamMenit(w)} WIB \u{1F4CB}');
    if (modeContoh) b.writeln('_(menggunakan data contoh)_');
    b.writeln();
    b.writeln('\u{1F331} *Kelembapan tanah:* '
        '${persen == null ? 'belum ada data' : '$persen% (${tanahKering ? 'kering' : 'aman'})'}');
    if (sekarang != null) {
      b.writeln('${sekarang.emoji} *Cuaca:* ${sekarang.keterangan}, '
          '${sekarang.suhu}\u00B0C');
    }
    if (airHariIni is num) {
      b.writeln('\u{1F4A7} *Air hari ini:* ${airHariIni.toStringAsFixed(2)} liter'
          '${airTotal is num ? ' (total ${airTotal.toStringAsFixed(2)} L)' : ''}');
    }
    if (sesi.isNotEmpty) {
      b.writeln('\u{1F697} *Penyiraman tercatat:* ${sesi.length} kali');
    }
    b.writeln('\u2705 *Kesimpulan:* ${k.jawaban}');
    b.writeln();
    b.writeln('Laporan lengkap berisi grafik kelembapan, prakiraan cuaca BMKG, '
        'pemakaian air dan riwayat penyiraman ada di file PDF terlampir \u{1F4CE}');
    b.writeln();
    b.writeln('Terima kasih \u{1F60A}');
    b.write('_Dikirim otomatis dari aplikasi BU TANI_');
    return b.toString();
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
                  // batas kering
                  canvas
                    ..setStrokeColor(pMerah)
                    ..setLineWidth(0.8)
                    ..moveTo(0, y(batasKering))
                    ..lineTo(w, y(batasKering))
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
                  t('Laporan Pemantauan Kebun Sawi - Pemantau Kelembapan Tanah '
                      '& Mobil Penyiram Otomatis',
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
                'Batas kering $batasKering%, aman lagi $batasAman%.',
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
            '${dataTanah.length} data. Garis merah = batas kering $batasKering%.',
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

      // ---- catatan pengujian ----
      if (daftarUji.isNotEmpty) ...[
        judul('Catatan pengujian'),
        tabel(
          ['Uji', 'Tanggal', 'Awal', 'Akhir', 'Lama semprot', 'Air', 'Catatan'],
          [
            for (final u in daftarUji)
              [
                '${u['no']}',
                waktuMs(u['mulai']) == null
                    ? '-'
                    : '${waktuMs(u['mulai'])!.day}/${waktuMs(u['mulai'])!.month} '
                        '${jamMenit(waktuMs(u['mulai'])!)}',
                u['awal'] == null ? '-' : '${u['awal']}%',
                u['akhir'] == null ? '-' : '${u['akhir']}%',
                u['detik'] is num ? lamaSiram((u['detik'] as num).toInt()) : '-',
                u['liter'] is num
                    ? '${(u['liter'] as num).toStringAsFixed(2)} L'
                    : '-',
                '${u['catatan'] ?? ''}',
              ],
          ],
          [0.5, 1.3, 0.7, 0.7, 1.2, 0.8, 1.8],
        ),
      ],

      // ---- keterangan sistem ----
      judul('Keterangan sistem'),
      t('- Alat tanah: ESP32-C3 + sensor kelembapan tanah + layar OLED, '
          'mengirim data lewat WiFi rumah setiap 10 menit dan langsung saat '
          'status kering/aman berubah. Kalibrasi ADC: kering $adcKering, '
          'basah $adcBasah.',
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
        mainAxisAlignment: pw.MainAxisAlignment.spaceBetween,
        crossAxisAlignment: pw.CrossAxisAlignment.end,
        children: [
          pw.Column(
            children: [
              t('Mengetahui,', size: 10),
              t('Dosen Pembimbing,', size: 10),
              pw.SizedBox(height: 46),
              t('(.................................)', size: 10),
            ],
          ),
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

/// Satu catatan kelembapan dari riwayat_tanah.csv (ditulis MainActivity.kt).
class CatatanTanah {
  final DateTime waktu;
  final int persen;
  final int adc;
  final bool kering;
  const CatatanTanah(this.waktu, this.persen, this.adc, this.kering);
}

// ================== GAMBAR & ANIMASI ==================

/// Tepi bawah bergelombang untuk kepala halaman.
class PotongGelombang extends CustomClipper<Path> {
  final double tinggi;
  final bool geser;
  const PotongGelombang(this.tinggi, {this.geser = false});

  @override
  Path getClip(Size s) {
    final h = s.height;
    final p = Path()..moveTo(0, 0);
    if (geser) {
      p.lineTo(0, h - tinggi);
      p.cubicTo(s.width * 0.3, h + tinggi * 0.1, s.width * 0.7, h - tinggi * 1.5,
          s.width, h - tinggi * 0.4);
    } else {
      p.lineTo(0, h - tinggi * 0.5);
      p.cubicTo(s.width * 0.28, h - tinggi * 1.5, s.width * 0.6, h + tinggi * 0.25,
          s.width, h - tinggi);
    }
    p.lineTo(s.width, 0);
    p.close();
    return p;
  }

  @override
  bool shouldReclip(PotongGelombang lama) =>
      lama.tinggi != tinggi || lama.geser != geser;
}

/// Maskot Bu Tani: petani perempuan bercaping dan berkerudung merah muda.
class LukisanMaskot extends CustomPainter {
  const LukisanMaskot();

  @override
  void paint(Canvas canvas, Size size) {
    // gambar asli berukuran 904 x 904 mulai dari titik (60, 40)
    final s = size.width / 904;
    canvas.save();
    canvas.scale(s);
    canvas.translate(-60, -40);
    Paint isi(Color w) => Paint()..color = w;
    Paint garis(Color w, double tebal) => Paint()
      ..color = w
      ..style = PaintingStyle.stroke
      ..strokeWidth = tebal
      ..strokeCap = StrokeCap.round;
    Rect elips(double cx, double cy, double rx, double ry) =>
        Rect.fromCenter(center: Offset(cx, cy), width: rx * 2, height: ry * 2);

    // baju
    canvas.drawPath(
        Path()
          ..moveTo(200, 1040)
          ..cubicTo(210, 790, 350, 745, 512, 745)
          ..cubicTo(674, 745, 814, 790, 824, 1040)
          ..close(),
        isi(Colors.white));
    canvas.drawPath(
        Path()
          ..moveTo(420, 760)
          ..quadraticBezierTo(512, 830, 604, 760)
          ..lineTo(604, 800)
          ..quadraticBezierTo(512, 880, 420, 800)
          ..close(),
        isi(const Color(0xE6E2E8F0)));
    canvas.drawRRect(
        RRect.fromRectAndRadius(
            const Rect.fromLTWH(472, 690, 80, 80), const Radius.circular(28)),
        isi(const Color(0xFFD9A06A)));
    // kerudung
    final kerudung = elips(512, 610, 170, 185);
    canvas.drawOval(
        kerudung,
        Paint()
          ..shader = const LinearGradient(
            begin: Alignment.topCenter,
            end: Alignment.bottomCenter,
            colors: [Color(0xFFFB7185), Color(0xFFE11D48)],
          ).createShader(kerudung));
    canvas.drawPath(
        Path()
          ..moveTo(362, 690)
          ..quadraticBezierTo(512, 770, 662, 690)
          ..quadraticBezierTo(676, 740, 636, 765)
          ..quadraticBezierTo(512, 815, 388, 765)
          ..quadraticBezierTo(348, 740, 362, 690)
          ..close(),
        isi(const Color(0xFFBE123C)));
    canvas.drawPath(
        Path()
          ..moveTo(372, 560)
          ..quadraticBezierTo(380, 470, 470, 440),
        garis(const Color(0xB3FDA4AF), 12));
    // wajah
    canvas.drawCircle(const Offset(512, 602), 132, isi(const Color(0xFFF3C894)));
    canvas.save();
    canvas.clipPath(Path()
      ..addOval(Rect.fromCircle(center: const Offset(512, 600), radius: 132)));
    canvas.drawOval(elips(512, 470, 190, 110), isi(const Color(0x80D9A06A)));
    canvas.restore();
    final alis = garis(const Color(0xFF5A3418), 9);
    canvas.drawPath(
        Path()
          ..moveTo(448, 590)
          ..quadraticBezierTo(466, 578, 484, 590),
        alis);
    canvas.drawPath(
        Path()
          ..moveTo(540, 590)
          ..quadraticBezierTo(558, 578, 576, 590),
        alis);
    canvas.drawOval(elips(466, 622, 13, 16), isi(const Color(0xFF3B2312)));
    canvas.drawOval(elips(558, 622, 13, 16), isi(const Color(0xFF3B2312)));
    canvas.drawCircle(const Offset(471, 616), 5, isi(Colors.white));
    canvas.drawCircle(const Offset(563, 616), 5, isi(Colors.white));
    canvas.drawPath(
        Path()
          ..moveTo(508, 640)
          ..quadraticBezierTo(512, 656, 520, 658),
        garis(const Color(0xFFC48A55), 7));
    canvas.drawPath(
        Path()
          ..moveTo(488, 684)
          ..quadraticBezierTo(512, 704, 536, 684),
        garis(const Color(0xFFB4443A), 9));
    canvas.drawOval(elips(436, 660, 20, 12), isi(const Color(0xB3F9A8A8)));
    canvas.drawOval(elips(588, 660, 20, 12), isi(const Color(0xB3F9A8A8)));
    // caping
    final caping = Path()
      ..moveTo(512, 115)
      ..lineTo(186, 490)
      ..quadraticBezierTo(512, 585, 838, 490)
      ..close();
    canvas.drawPath(
        caping,
        Paint()
          ..shader = const LinearGradient(
            begin: Alignment.topCenter,
            end: Alignment.bottomCenter,
            colors: [Color(0xFFF9D58C), Color(0xFFDE9A36)],
          ).createShader(caping.getBounds()));
    canvas.drawOval(elips(512, 498, 346, 66), isi(const Color(0xFFE8A940)));
    canvas.drawOval(elips(512, 490, 346, 60), isi(const Color(0xFFFBD38D)));
    final anyaman = garis(const Color(0x99C9822A), 8);
    for (final (x, y, cx) in const [
      (316.0, 478.0, 410.0),
      (436.0, 500.0, 468.0),
      (588.0, 500.0, 556.0),
      (708.0, 478.0, 614.0),
    ]) {
      canvas.drawPath(
          Path()
            ..moveTo(512, 120)
            ..quadraticBezierTo(cx, 300, x, y),
          anyaman);
    }
    canvas.drawLine(const Offset(512, 120), const Offset(512, 510), anyaman);
    canvas.drawPath(
        Path()
          ..moveTo(388, 290)
          ..quadraticBezierTo(512, 336, 636, 290),
        anyaman);
    canvas.drawPath(
        Path()
          ..moveTo(316, 390)
          ..quadraticBezierTo(512, 450, 708, 390),
        anyaman);
    canvas.drawPath(
        Path()
          ..moveTo(512, 115)
          ..lineTo(490, 150)
          ..lineTo(534, 150)
          ..close(),
        isi(const Color(0xFFB7721F)));
    canvas.restore();
  }

  @override
  bool shouldRepaint(LukisanMaskot lama) => false;
}

/// Tanaman sawi (layu = kekuningan saat tanah kering).
class LukisanSawi extends CustomPainter {
  final bool layu;
  const LukisanSawi(this.layu);

  @override
  void paint(Canvas canvas, Size size) {
    final s = size.width / 100;
    canvas.save();
    canvas.scale(s);
    final warna = layu
        ? const [Color(0xFFB8A93E), Color(0xFFCDBD52), Color(0xFFDCCD6A)]
        : const [Color(0xFF4A9D49), Color(0xFF66B95A), Color(0xFF86D274)];
    canvas.drawOval(
        Rect.fromCenter(center: const Offset(50, 94), width: 64, height: 12),
        Paint()..color = const Color(0xFF6E4526));
    final urat = Paint()
      ..color = const Color(0x73FFFFFF)
      ..strokeWidth = 1.6
      ..strokeCap = StrokeCap.round;
    void daun(double sudut, double cy, double rx, double ry, Color w) {
      canvas.save();
      canvas.translate(50, 92);
      canvas.rotate(sudut * math.pi / 180);
      canvas.translate(-50, -92);
      canvas.drawOval(
          Rect.fromCenter(center: Offset(50, cy), width: rx * 2, height: ry * 2),
          Paint()..color = w);
      canvas.drawLine(const Offset(50, 92), Offset(50, cy - ry + 10), urat);
      canvas.restore();
    }

    final miring = layu ? 1.25 : 1.0; // daun layu lebih terkulai
    daun(-44 * miring, 58, 15, 34, warna[0]);
    daun(44 * miring, 58, 15, 34, warna[0]);
    daun(-22 * miring, 52, 18, 40, warna[1]);
    daun(22 * miring, 52, 18, 40, warna[1]);
    daun(0, 48, 20, 44, warna[2]);
    canvas.drawRRect(
        RRect.fromRectAndRadius(
            const Rect.fromLTWH(42, 82, 16, 14), const Radius.circular(7)),
        Paint()..color = const Color(0xFFE9F3D2));
    canvas.restore();
  }

  @override
  bool shouldRepaint(LukisanSawi lama) => lama.layu != layu;
}

/// Sawi yang bergoyang pelan tertiup angin.
class Sawi extends StatefulWidget {
  final double ukuran;
  final bool layu;
  const Sawi({super.key, required this.ukuran, this.layu = false});

  @override
  State<Sawi> createState() => _SawiState();
}

class _SawiState extends State<Sawi> with SingleTickerProviderStateMixin {
  late final AnimationController gerak = AnimationController(
      vsync: this, duration: const Duration(milliseconds: 3400))
    ..repeat(reverse: true);

  @override
  void dispose() {
    gerak.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: gerak,
      builder: (_, anak) => Transform.rotate(
        angle: (Curves.easeInOut.transform(gerak.value) - 0.5) *
            (widget.layu ? 0.05 : 0.12),
        alignment: Alignment.bottomCenter,
        child: anak,
      ),
      child: SizedBox(
        width: widget.ukuran,
        height: widget.ukuran,
        child: CustomPaint(painter: LukisanSawi(widget.layu)),
      ),
    );
  }
}

/// Titik merah berkedip (uji sedang berjalan).
class TitikDenyut extends StatefulWidget {
  const TitikDenyut({super.key});

  @override
  State<TitikDenyut> createState() => _TitikDenyutState();
}

class _TitikDenyutState extends State<TitikDenyut>
    with SingleTickerProviderStateMixin {
  late final AnimationController denyut = AnimationController(
      vsync: this, duration: const Duration(milliseconds: 800))
    ..repeat(reverse: true);

  @override
  void dispose() {
    denyut.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return FadeTransition(
      opacity: Tween<double>(begin: 0.35, end: 1).animate(denyut),
      child: Container(
        width: 12,
        height: 12,
        decoration: const BoxDecoration(
            color: Color(0xFFFF6B6B), shape: BoxShape.circle),
      ),
    );
  }
}

/// Bukit di layar pembuka.
class LukisanBukit extends CustomPainter {
  const LukisanBukit();

  @override
  void paint(Canvas canvas, Size size) {
    final sx = size.width / 390, sy = size.height / 150;
    Offset t(double x, double y) => Offset(x * sx, y * sy);
    final belakang = Path()
      ..moveTo(t(0, 70).dx, t(0, 70).dy)
      ..cubicTo(t(70, 30).dx, t(70, 30).dy, t(140, 40).dx, t(140, 40).dy,
          t(210, 62).dx, t(210, 62).dy)
      ..cubicTo(t(280, 84).dx, t(280, 84).dy, t(340, 80).dx, t(340, 80).dy,
          t(390, 44).dx, t(390, 44).dy)
      ..lineTo(size.width, size.height)
      ..lineTo(0, size.height)
      ..close();
    canvas.drawPath(belakang, Paint()..color = const Color(0x999AD6AE));
    final depan = Path()
      ..moveTo(t(0, 100).dx, t(0, 100).dy)
      ..cubicTo(t(90, 70).dx, t(90, 70).dy, t(170, 90).dx, t(170, 90).dy,
          t(250, 100).dx, t(250, 100).dy)
      ..cubicTo(t(330, 110).dx, t(330, 110).dy, t(350, 100).dx,
          t(350, 100).dy, t(390, 84).dx, t(390, 84).dy)
      ..lineTo(size.width, size.height)
      ..lineTo(0, size.height)
      ..close();
    canvas.drawPath(depan, Paint()..color = const Color(0xCC6FBE8A));
  }

  @override
  bool shouldRepaint(LukisanBukit lama) => false;
}

/// Cincin putih kelembapan di kepala Beranda.
class CincinPutih extends CustomPainter {
  final double nilai; // 0..1
  const CincinPutih(this.nilai);

  @override
  void paint(Canvas canvas, Size size) {
    const tebal = 14.0;
    final kotak = Offset.zero & size;
    final lingkar = kotak.deflate(tebal / 2);
    canvas.drawArc(
        lingkar,
        0,
        math.pi * 2,
        false,
        Paint()
          ..color = const Color(0x40FFFFFF)
          ..style = PaintingStyle.stroke
          ..strokeWidth = tebal);
    if (nilai <= 0) return;
    canvas.drawArc(
        lingkar,
        -math.pi / 2,
        math.pi * 2 * nilai.clamp(0.0, 1.0),
        false,
        Paint()
          ..color = Colors.white
          ..style = PaintingStyle.stroke
          ..strokeCap = StrokeCap.round
          ..strokeWidth = tebal);
  }

  @override
  bool shouldRepaint(CincinPutih lama) => lama.nilai != nilai;
}

void tulisTeks(Canvas canvas, String teks, Offset tengahAtas,
    {double ukuran = 11,
    Color warna = warnaTeks2,
    FontWeight tebal = FontWeight.w600}) {
  final tp = TextPainter(
    text: TextSpan(
        text: teks,
        style: TextStyle(fontSize: ukuran, color: warna, fontWeight: tebal)),
    textDirection: TextDirection.ltr,
  )..layout();
  tp.paint(canvas, Offset(tengahAtas.dx - tp.width / 2, tengahAtas.dy));
}

/// Garis kelembapan 12 jam dengan garis putus-putus batas kering & aman.
class GrafikGaris extends CustomPainter {
  final List<TitikTanah> data;
  final int batasKering, batasAman;
  final Color warna;
  final bool kecil;
  GrafikGaris(this.data, this.batasKering, this.batasAman, this.warna,
      {this.kecil = false});

  @override
  void paint(Canvas canvas, Size size) {
    final bawah = kecil ? 0.0 : 20.0; // ruang label jam
    final h = size.height - bawah;
    final w = size.width - (kecil ? 8 : 10);
    final akhir = DateTime.now();
    final awal = akhir.subtract(const Duration(hours: 12));
    double x(DateTime t) =>
        (w * t.difference(awal).inSeconds / (12 * 3600)).clamp(0.0, w);
    double y(num p) => h - h * p / 100;

    void putus(double py, Color c) {
      final p = Paint()
        ..color = c
        ..strokeWidth = 1.4;
      for (double px = 0; px < size.width; px += 8) {
        canvas.drawLine(Offset(px, py), Offset(math.min(px + 4, size.width), py), p);
      }
    }

    putus(y(batasKering), const Color(0xFFE24B57));
    putus(y(batasAman), const Color(0xFF1E8A55));

    final titik = data.where((t) => !t.waktu.isBefore(awal)).toList();
    if (titik.length >= 2) {
      final garis = Path();
      for (int i = 0; i < titik.length; i++) {
        final o = Offset(x(titik[i].waktu), y(titik[i].persen));
        if (i == 0) {
          garis.moveTo(o.dx, o.dy);
        } else {
          garis.lineTo(o.dx, o.dy);
        }
      }
      final isi = Path.from(garis)
        ..lineTo(x(titik.last.waktu), h)
        ..lineTo(x(titik.first.waktu), h)
        ..close();
      canvas.drawPath(
          isi,
          Paint()
            ..shader = LinearGradient(
              begin: Alignment.topCenter,
              end: Alignment.bottomCenter,
              colors: [warna.withValues(alpha: 0.28), warna.withValues(alpha: 0.02)],
            ).createShader(Rect.fromLTWH(0, 0, size.width, h)));
      canvas.drawPath(
          garis,
          Paint()
            ..color = warna
            ..style = PaintingStyle.stroke
            ..strokeWidth = kecil ? 2.2 : 3
            ..strokeJoin = StrokeJoin.round
            ..strokeCap = StrokeCap.round);
      final ujung = Offset(x(titik.last.waktu), y(titik.last.persen));
      canvas.drawCircle(ujung, kecil ? 5 : 7, Paint()..color = Colors.white);
      canvas.drawCircle(
          ujung,
          kecil ? 5 : 7,
          Paint()
            ..color = warna
            ..style = PaintingStyle.stroke
            ..strokeWidth = kecil ? 2.2 : 3);
    }

    if (!kecil) {
      const label = ['-12j', '-9j', '-6j', '-3j', 'Kini'];
      for (int i = 0; i < label.length; i++) {
        final px = (w * i / 4).clamp(14.0, size.width - 14);
        tulisTeks(canvas, label[i], Offset(px, h + 5), ukuran: 11.5);
      }
    }
  }

  @override
  bool shouldRepaint(GrafikGaris lama) => true;
}

/// Grafik batang air per hari (hari terakhir = hari ini, tebal).
class GrafikBatang extends CustomPainter {
  final List<double> nilai;
  final List<String> label;
  GrafikBatang(this.nilai, this.label);

  @override
  void paint(Canvas canvas, Size size) {
    if (nilai.isEmpty) return;
    const atas = 18.0, bawah = 22.0;
    final h = size.height - atas - bawah;
    final maks = math.max(0.1, nilai.reduce(math.max));
    final kolom = size.width / nilai.length;
    final lebar = math.min(36.0, kolom * 0.62);
    for (int i = 0; i < nilai.length; i++) {
      final tengah = kolom * i + kolom / 2;
      final tinggi = h * nilai[i] / maks;
      final hariIni = i == nilai.length - 1;
      if (nilai[i] > 0) {
        canvas.drawRRect(
            RRect.fromRectAndCorners(
              Rect.fromLTWH(tengah - lebar / 2, atas + h - tinggi, lebar, tinggi),
              topLeft: const Radius.circular(10),
              topRight: const Radius.circular(10),
              bottomLeft: const Radius.circular(4),
              bottomRight: const Radius.circular(4),
            ),
            Paint()..color = const Color(0xFF2B9AD8));
      } else {
        // belum ada air: garis kecil
        final rr = RRect.fromRectAndRadius(
            Rect.fromLTWH(tengah - lebar / 2, atas + h - 6, lebar, 6),
            const Radius.circular(3));
        canvas.drawRRect(
            rr,
            Paint()
              ..color = hariIni ? const Color(0xFF8CC8EC) : const Color(0xFFBDEBCB)
              ..style = hariIni ? PaintingStyle.stroke : PaintingStyle.fill
              ..strokeWidth = 1.5);
      }
      final angka = nilai[i] == 0
          ? '0'
          : (nilai[i] < 1 ? nilai[i].toStringAsFixed(2) : nilai[i].toStringAsFixed(1))
              .replaceAll('.', ',');
      tulisTeks(canvas, angka, Offset(tengah, atas + h - tinggi - 16),
          ukuran: 11.5, warna: warnaTeks, tebal: FontWeight.w800);
      tulisTeks(canvas, i < label.length ? label[i] : '',
          Offset(tengah, atas + h + 6),
          ukuran: 12,
          warna: hariIni ? warnaTeks : warnaTeks2,
          tebal: hariIni ? FontWeight.w800 : FontWeight.w600);
    }
  }

  @override
  bool shouldRepaint(GrafikBatang lama) => true;
}

/// Ilustrasi cuaca: matahari / bulan, awan, dan hujan.
class LukisanCuaca extends CustomPainter {
  final String keterangan;
  final bool malam;
  const LukisanCuaca(this.keterangan, this.malam);

  @override
  void paint(Canvas canvas, Size size) {
    final k = keterangan.toLowerCase();
    final hujan = k.contains('hujan') || k.contains('petir');
    final berawan = k.contains('berawan') || hujan || k.contains('kabut');
    final cerah = k.contains('cerah');
    final pusat = Offset(size.width * 0.62, size.height * 0.42);
    if (cerah || !berawan) {
      if (malam) {
        canvas.drawCircle(pusat, 40, Paint()..color = const Color(0x33FFFFFF));
        canvas.drawCircle(pusat, 32, Paint()..color = const Color(0xFFFFF4C9));
        canvas.drawCircle(pusat.translate(14, -10), 28,
            Paint()..color = const Color(0xFF3E8DD3));
      } else {
        canvas.drawCircle(pusat, 66, Paint()..color = const Color(0x26FFE08A));
        canvas.drawCircle(pusat, 52, Paint()..color = const Color(0x4DFFE08A));
        canvas.drawCircle(pusat, 38, Paint()..color = const Color(0xFFFFE08A));
      }
    }
    if (berawan) {
      final awan = Paint()
        ..color = hujan ? const Color(0xFFE3EEF7) : Colors.white;
      final dasar = Offset(size.width * 0.42, size.height * 0.68);
      canvas.drawRRect(
          RRect.fromRectAndRadius(
              Rect.fromCenter(center: dasar, width: 150, height: 40),
              const Radius.circular(20)),
          awan);
      canvas.drawCircle(dasar.translate(-28, -16), 26, awan);
      canvas.drawCircle(dasar.translate(16, -24), 34, awan);
      canvas.drawCircle(dasar.translate(52, -8), 20, awan);
      if (hujan) {
        final tetes = Paint()
          ..color = const Color(0xFFDDF0FF)
          ..strokeWidth = 4
          ..strokeCap = StrokeCap.round;
        for (int i = 0; i < 5; i++) {
          final x = dasar.dx - 50 + i * 25;
          canvas.drawLine(Offset(x, dasar.dy + 28), Offset(x - 6, dasar.dy + 44), tetes);
        }
      }
    }
  }

  @override
  bool shouldRepaint(LukisanCuaca lama) =>
      lama.keterangan != keterangan || lama.malam != malam;
}

/// Mobil penyiram dilihat dari atas: mata sensor, tangki biru, roda, pipa semprot.
class LukisanMobil extends CustomPainter {
  final bool pompa;
  final bool jalan;
  const LukisanMobil({required this.pompa, required this.jalan});

  @override
  void paint(Canvas canvas, Size size) {
    final w = size.width, h = size.height;
    final cx = w / 2;
    // sinyal WiFi
    final sinyal = Paint()
      ..color = const Color(0xFFE0B04A)
      ..style = PaintingStyle.stroke
      ..strokeWidth = 3
      ..strokeCap = StrokeCap.round;
    for (int i = 0; i < 2; i++) {
      final r = 10.0 + i * 8;
      canvas.drawArc(Rect.fromCircle(center: Offset(cx, 22), radius: r),
          math.pi * 1.2, math.pi * 0.6, false, sinyal);
    }
    final badan = Rect.fromLTWH(cx - 26, 24, 52, h - 38);
    // roda
    final roda = Paint()..color = const Color(0xFF16332C);
    for (final y in [badan.top + 6, badan.bottom - 22]) {
      canvas.drawRRect(
          RRect.fromRectAndRadius(Rect.fromLTWH(badan.left - 9, y, 10, 18),
              const Radius.circular(4)),
          roda);
      canvas.drawRRect(
          RRect.fromRectAndRadius(Rect.fromLTWH(badan.right - 1, y, 10, 18),
              const Radius.circular(4)),
          roda);
    }
    canvas.drawRRect(RRect.fromRectAndRadius(badan, const Radius.circular(16)),
        Paint()..color = const Color(0xFFF2FBF6));
    // mata (sensor ultrasonik)
    for (final dx in [-11.0, 11.0]) {
      final o = Offset(cx + dx, badan.top + 13);
      canvas.drawCircle(o, 7.5, Paint()..color = const Color(0xFF2FBF8C));
      canvas.drawCircle(o, 3.5, Paint()..color = const Color(0xFF0B2B24));
    }
    // tangki air
    final tangki = Rect.fromLTWH(cx - 16, badan.top + 28, 32, badan.height - 38);
    canvas.drawRRect(RRect.fromRectAndRadius(tangki, const Radius.circular(8)),
        Paint()..color = const Color(0xFF8ED6F7));
    canvas.drawRRect(
        RRect.fromRectAndRadius(
            Rect.fromLTWH(tangki.left, tangki.top + tangki.height * 0.35,
                tangki.width, tangki.height * 0.65),
            const Radius.circular(8)),
        Paint()..color = const Color(0xFF5BC2F5));
    // pipa semprot kanan-kiri (sambungan T)
    final pipa = Paint()
      ..color = const Color(0xFFE0B04A)
      ..strokeWidth = 3
      ..strokeCap = StrokeCap.round;
    final yPipa = h - 8;
    canvas.drawLine(Offset(cx, badan.bottom), Offset(cx, yPipa), pipa);
    canvas.drawLine(Offset(cx - 22, yPipa), Offset(cx + 22, yPipa), pipa);
    if (pompa) {
      final air = Paint()
        ..color = const Color(0xFF7CD8FF)
        ..strokeWidth = 2.5
        ..strokeCap = StrokeCap.round;
      for (final arah in [-1.0, 1.0]) {
        for (int i = 0; i < 3; i++) {
          final ujung = Offset(cx + arah * 22, yPipa);
          canvas.drawLine(ujung.translate(arah * 4, (i - 1) * 4),
              ujung.translate(arah * 12, (i - 1) * 7), air);
        }
      }
    }
  }

  @override
  bool shouldRepaint(LukisanMobil lama) =>
      lama.pompa != pompa || lama.jalan != jalan;
}

/// Bilah zona sensor jarak 0-120 cm: merah (rem), kuning (pelan), hijau (lancar).
class ZonaJarak extends CustomPainter {
  final double jarak; // cm, < 0 = tidak terbaca
  const ZonaJarak(this.jarak);

  @override
  void paint(Canvas canvas, Size size) {
    const maks = 120.0;
    final y = size.height / 2;
    const t = 10.0;
    double x(double cm) => size.width * cm / maks;
    final bilah = RRect.fromRectAndRadius(
        Rect.fromLTWH(0, y - t / 2, size.width, t), const Radius.circular(5));
    canvas.save();
    canvas.clipRRect(bilah);
    canvas.drawRect(Rect.fromLTWH(0, y - t / 2, x(jarakRem.toDouble()), t),
        Paint()..color = const Color(0xFFE5384B));
    canvas.drawRect(
        Rect.fromLTWH(x(jarakRem.toDouble()), y - t / 2,
            x((jarakPelan - jarakRem).toDouble()), t),
        Paint()..color = const Color(0xFFE0A030));
    canvas.drawRect(
        Rect.fromLTWH(x(jarakPelan.toDouble()), y - t / 2,
            size.width - x(jarakPelan.toDouble()), t),
        Paint()..color = const Color(0xFF2FBF8C));
    canvas.restore();
    if (jarak >= 0) {
      final px = x(jarak.clamp(0.0, maks)).clamp(9.0, size.width - 9);
      canvas.drawCircle(Offset(px, y), 9, Paint()..color = Colors.white);
      canvas.drawCircle(Offset(px, y), 5, Paint()..color = const Color(0xFF0E3D2E));
    }
  }

  @override
  bool shouldRepaint(ZonaJarak lama) => lama.jarak != jarak;
}

/// Bilah zona kelembapan 0-100%: kering, peralihan, aman.
class ZonaKelembapan extends CustomPainter {
  final int kering, aman;
  const ZonaKelembapan(this.kering, this.aman);

  @override
  void paint(Canvas canvas, Size size) {
    const t = 14.0, y = 4.0;
    double x(int p) => size.width * p / 100;
    final bilah = RRect.fromRectAndRadius(
        Rect.fromLTWH(0, y, size.width, t), const Radius.circular(7));
    canvas.save();
    canvas.clipRRect(bilah);
    canvas.drawRect(Rect.fromLTWH(0, y, x(kering), t),
        Paint()..color = const Color(0xFFEB7680));
    canvas.drawRect(Rect.fromLTWH(x(kering), y, x(aman) - x(kering), t),
        Paint()..color = const Color(0xFFF2D27A));
    canvas.drawRect(Rect.fromLTWH(x(aman), y, size.width - x(aman), t),
        Paint()..color = const Color(0xFF7FCB94));
    canvas.restore();
    final penanda = Paint()..strokeWidth = 3;
    canvas.drawLine(Offset(x(kering), y - 3), Offset(x(kering), y + t + 3),
        penanda..color = warnaMerahTua);
    canvas.drawLine(Offset(x(aman), y - 3), Offset(x(aman), y + t + 3),
        penanda..color = warnaHijauTua);
    tulisTeks(canvas, '0%', const Offset(9, y + t + 6), ukuran: 11.5);
    tulisTeks(canvas, '100%', Offset(size.width - 16, y + t + 6), ukuran: 11.5);
    tulisTeks(canvas, 'Kering $kering%',
        Offset(x(kering).clamp(40.0, size.width - 40), y + t + 6),
        ukuran: 11.5, warna: warnaMerahTua, tebal: FontWeight.w800);
    tulisTeks(canvas, 'Aman $aman%',
        Offset(x(aman).clamp(34.0, size.width - 34), y + t + 21),
        ukuran: 11.5, warna: warnaHijauTua, tebal: FontWeight.w800);
  }

  @override
  bool shouldRepaint(ZonaKelembapan lama) =>
      lama.kering != kering || lama.aman != aman;
}

/// Botol tangki air dengan isi sesuai perkiraan sisa.
class LukisanBotol extends CustomPainter {
  final double isi; // 0..1
  const LukisanBotol(this.isi);

  @override
  void paint(Canvas canvas, Size size) {
    final w = size.width, h = size.height;
    final tutup = Rect.fromLTWH(w * 0.3, 0, w * 0.4, h * 0.12);
    canvas.drawRRect(RRect.fromRectAndRadius(tutup, const Radius.circular(3)),
        Paint()..color = const Color(0xFF5BC2F5));
    final badan = RRect.fromRectAndRadius(
        Rect.fromLTWH(0, h * 0.14, w, h * 0.86), const Radius.circular(9));
    canvas.drawRRect(badan, Paint()..color = Colors.white.withValues(alpha: 0.12));
    canvas.save();
    canvas.clipRRect(badan);
    final tinggi = h * 0.86 * isi.clamp(0.0, 1.0);
    canvas.drawRect(Rect.fromLTWH(0, h - tinggi, w, tinggi),
        Paint()..color = const Color(0xFF5BC2F5));
    canvas.restore();
    canvas.drawRRect(
        badan,
        Paint()
          ..color = Colors.white.withValues(alpha: 0.5)
          ..style = PaintingStyle.stroke
          ..strokeWidth = 2);
  }

  @override
  bool shouldRepaint(LukisanBotol lama) => lama.isi != isi;
}
