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

  late final WebViewController remote;
  bool remoteGagal = false;

  // Mode Contoh: data tiruan untuk presentasi, tanpa alat dan tanpa mobil
  bool modeContoh = false;
  double persenContoh = 55;

  Timer? timerMobil;
  Timer? timerInternet;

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
    if (baru != null && remoteGagal && !modeContoh) muatUlangRemote();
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
      if (kering && !sudahNotifKering) {
        kirimNotif(1, '${modeContoh ? '[Contoh] ' : ''}Tanah kering $persen%',
            'Tanaman perlu disiram. Sambungkan ke WiFi mobil untuk menyiram.');
      }
      sudahNotifKering = kering;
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

  String keteranganWaktu() {
    final waktu = waktuTanah;
    if (waktu == null) return 'Belum ada kiriman dari alat tanah';
    final menit = DateTime.now().difference(waktu).inMinutes;
    if (menit < 1) return 'Data tanah: baru saja';
    if (menit < 60) return 'Data tanah: $menit menit lalu';
    return 'Data tanah: ${menit ~/ 60} jam lalu';
  }

  Widget halamanPantau() {
    final persen = persenTanah;

    String status;
    List<Color> warna;
    if (persen == null) {
      status = internetAktif || mobil != null
          ? 'Belum ada data dari alat tanah'
          : 'Tidak ada internet';
      warna = const [Color(0xFF78909C), Color(0xFF546E7A)];
    } else if (tanahKering) {
      status = 'KERING - perlu disiram';
      warna = const [Color(0xFFE53950), Color(0xFFB71C33)];
    } else {
      status = 'Tanah aman';
      warna = const [Color(0xFF14A596), Color(0xFF0A6F66)];
    }

    return ListView(
      padding: const EdgeInsets.all(16),
      children: [
        Row(
          children: [
            const Expanded(
              child: Text(
                'Mobil Penyiram',
                style: TextStyle(
                    fontSize: 24,
                    fontWeight: FontWeight.bold,
                    color: Color(0xFF0A4F49)),
              ),
            ),
            const Text('Mode Contoh'),
            const SizedBox(width: 6),
            Switch(value: modeContoh, onChanged: ubahModeContoh),
          ],
        ),
        const SizedBox(height: 8),
        Container(
          padding: const EdgeInsets.all(20),
          decoration: BoxDecoration(
            gradient: LinearGradient(
              colors: warna,
              begin: Alignment.topLeft,
              end: Alignment.bottomRight,
            ),
            borderRadius: BorderRadius.circular(24),
          ),
          child: Column(
            children: [
              const Text('Kelembapan tanah',
                  style: TextStyle(color: Colors.white, fontSize: 16)),
              const SizedBox(height: 16),
              SizedBox(
                width: 170,
                height: 170,
                child: Stack(
                  fit: StackFit.expand,
                  children: [
                    CircularProgressIndicator(
                      value: (persen ?? 0) / 100,
                      strokeWidth: 14,
                      color: Colors.white,
                      backgroundColor: const Color(0x40FFFFFF),
                    ),
                    Center(
                      child: Text(
                        persen == null ? '--' : '$persen%',
                        style: const TextStyle(
                            color: Colors.white,
                            fontSize: 48,
                            fontWeight: FontWeight.bold),
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(height: 16),
              Text(
                status,
                textAlign: TextAlign.center,
                style: const TextStyle(
                    color: Colors.white,
                    fontSize: 18,
                    fontWeight: FontWeight.bold),
              ),
              const SizedBox(height: 4),
              Text(
                modeContoh ? 'Data contoh, bukan dari sensor' : keteranganWaktu(),
                style: const TextStyle(color: Colors.white),
              ),
            ],
          ),
        ),
        if (modeContoh)
          Row(
            children: [
              const Text('Kering'),
              Expanded(
                child: Slider(
                  value: persenContoh,
                  max: 100,
                  onChanged: (v) => setState(() => persenContoh = v),
                  onChangeEnd: (_) => periksaPeringatan(),
                ),
              ),
              const Text('Basah'),
            ],
          ),
        const SizedBox(height: 12),
        Row(
          children: [
            kotak(Icons.public, 'Internet',
                internetAktif ? 'Terhubung' : 'Terputus'),
            const SizedBox(width: 12),
            kotak(
              Icons.directions_car,
              'Mobil',
              modeContoh
                  ? 'Contoh'
                  : mobil != null
                      ? 'Terhubung'
                      : 'Terputus',
            ),
          ],
        ),
        const SizedBox(height: 16),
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

  Widget kotak(IconData ikon, String judul, String nilai) {
    return Expanded(
      child: Container(
        padding: const EdgeInsets.all(14),
        decoration: BoxDecoration(
          color: Colors.white,
          borderRadius: BorderRadius.circular(18),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Icon(ikon, color: const Color(0xFF0F9D8F)),
            const SizedBox(height: 6),
            Text(judul, style: const TextStyle(fontSize: 13)),
            Text(nilai,
                style: const TextStyle(
                    fontSize: 20, fontWeight: FontWeight.bold)),
          ],
        ),
      ),
    );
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
