package com.pemupuk.mobil_penyiram

import android.Manifest
import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.ActivityNotFoundException
import android.content.BroadcastReceiver
import android.content.ClipData
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.content.pm.ServiceInfo
import android.net.Uri
import android.os.Build
import android.os.IBinder
import android.os.PowerManager
import android.provider.Settings
import androidx.core.content.FileProvider
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import org.json.JSONObject
import java.io.File
import java.net.HttpURLConnection
import java.net.URL
import java.text.SimpleDateFormat
import java.util.Date
import java.util.Locale

// Harus sama dengan alamatInternet di main.dart dan SOIL_CLOUD_URL di ESP32-C3
const val ALAMAT_INTERNET = "https://ntfy.sh/mobil-penyiram-dde1aa2f5691"
const val KANAL_PERINGATAN = "peringatan_tanaman_v2" // kanal baru: pop-up penting
const val KANAL_PANTAU = "pantau_tanah"
const val ID_KERING = 1
const val ID_PANTAU = 100

fun buatKanalNotif(context: Context) {
    if (Build.VERSION.SDK_INT < Build.VERSION_CODES.O) return
    val manager = context.getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
    manager.createNotificationChannel(
        NotificationChannel(KANAL_PERINGATAN, "Peringatan tanaman", NotificationManager.IMPORTANCE_HIGH).apply {
            enableVibration(true)
            description = "Tanah kering / tanah kembali aman"
        }
    )
    manager.createNotificationChannel(
        NotificationChannel(KANAL_PANTAU, "Pemantauan tanah", NotificationManager.IMPORTANCE_LOW)
    )
}

fun buatNotif(
    context: Context,
    kanal: String,
    judul: String,
    isi: String,
    ikon: Int,
    tetap: Boolean = false
): Notification {
    val bukaAplikasi = PendingIntent.getActivity(
        context,
        0,
        Intent(context, MainActivity::class.java).addFlags(Intent.FLAG_ACTIVITY_SINGLE_TOP),
        PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT
    )
    val builder = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
        Notification.Builder(context, kanal)
    } else {
        @Suppress("DEPRECATION")
        Notification.Builder(context)
    }
    if (!tetap) {
        @Suppress("DEPRECATION")
        builder.setPriority(Notification.PRIORITY_HIGH).setDefaults(Notification.DEFAULT_ALL)
    }
    return builder
        .setSmallIcon(ikon)
        .setContentTitle(judul)
        .setContentText(isi)
        .setStyle(Notification.BigTextStyle().bigText(isi))
        .setContentIntent(bukaAplikasi)
        .setOngoing(tetap)
        .setAutoCancel(!tetap)
        .build()
}

/**
 * Satu-satunya tempat notifikasi tanah dibuat, dipakai oleh aplikasi (main.dart) dan
 * layanan latar belakang. Pop-up hanya muncul saat status berubah (aman <-> kering),
 * jadi tidak dobel walau keduanya menerima data yang sama.
 */
object PenjagaNotif {
    @Synchronized
    fun tanah(context: Context, persen: Int, kering: Boolean, waktu: Long) {
        if (System.currentTimeMillis() - waktu > 30 * 60 * 1000) return // data lama
        val pref = context.getSharedPreferences("pantau_tanah", Context.MODE_PRIVATE)
        if (waktu < pref.getLong("waktuNotif", 0)) return // sudah ada data yang lebih baru
        val sebelumnya = pref.getInt("statusNotif", -1) // -1 belum tahu, 0 aman, 1 kering
        val sekarang = if (kering) 1 else 0
        pref.edit().putInt("statusNotif", sekarang).putLong("waktuNotif", waktu).apply()
        if (sebelumnya == sekarang) return
        if (sebelumnya == -1 && !kering) return // pertama kali dan aman: tidak perlu pop-up

        val manager = context.getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
        if (!manager.areNotificationsEnabled()) return
        val notif = if (kering) {
            buatNotif(
                context, KANAL_PERINGATAN, "Tanah kering $persen%",
                "Tanaman perlu disiram. Buka BU TANI untuk menyalakan mobil penyiram.",
                android.R.drawable.ic_dialog_alert
            )
        } else {
            buatNotif(
                context, KANAL_PERINGATAN, "Tanah sudah lembap $persen%",
                "Kondisi tanah aman, tidak perlu disiram.",
                android.R.drawable.ic_dialog_info
            )
        }
        manager.notify(ID_KERING, notif)
    }
}

/**
 * Riwayat kelembapan tanah di memori HP (untuk grafik & ekspor data), ditulis oleh
 * layanan latar belakang. Satu baris: waktu(ms),persen,adc,kering(1/0)
 */
object RiwayatTanah {
    const val NAMA = "riwayat_tanah.csv"

    @Synchronized
    fun tambah(context: Context, waktu: Long, persen: Int, adc: Int, kering: Boolean) {
        try {
            val berkas = File(context.filesDir, NAMA)
            berkas.appendText("$waktu,$persen,$adc,${if (kering) 1 else 0}\n")
            if (berkas.length() > 600_000) {
                // simpan 35 hari terakhir saja
                val batas = System.currentTimeMillis() - 35L * 24 * 60 * 60 * 1000
                val sisa = berkas.readLines().filter {
                    (it.substringBefore(',').toLongOrNull() ?: 0L) >= batas
                }
                berkas.writeText(sisa.joinToString("\n", postfix = "\n"))
            }
        } catch (e: Exception) {
            // memori penuh: riwayat dilewati
        }
    }
}

// Menampilkan notifikasi HP atas permintaan main.dart dan menyalakan pemantauan latar belakang
class MainActivity : FlutterActivity() {

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)

        buatKanalNotif(this)
        PantauTanahService.mulai(this)
        val manager = getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager

        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "mobil_penyiram/notif")
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "izin" -> {
                        askPermission()
                        mintaBebasBatasBaterai()
                        result.success(null)
                    }
                    "kirim" -> {
                        if (manager.areNotificationsEnabled()) {
                            val id = call.argument<Int>("id") ?: 0
                            val title = call.argument<String>("judul") ?: ""
                            val text = call.argument<String>("isi") ?: ""
                            manager.notify(
                                id,
                                buatNotif(this, KANAL_PERINGATAN, title, text, android.R.drawable.ic_dialog_alert)
                            )
                            result.success(true)
                        } else {
                            result.success(false)
                        }
                    }
                    "bagikan" -> {
                        // Kirim ringkasan laporan lewat WhatsApp, email, dll.
                        val kirim = Intent(Intent.ACTION_SEND)
                            .setType("text/plain")
                            .putExtra(Intent.EXTRA_SUBJECT, "Laporan BU TANI")
                            .putExtra(Intent.EXTRA_TEXT, call.argument<String>("teks") ?: "")
                        bukaLangsung(kirim, call.argument<String>("paket"), "Kirim laporan lewat")
                        result.success(null)
                    }
                    "tanah" -> {
                        PenjagaNotif.tanah(
                            this,
                            call.argument<Int>("persen") ?: 0,
                            call.argument<Boolean>("kering") ?: false,
                            (call.argument<Number>("waktu") ?: 0).toLong()
                        )
                        result.success(null)
                    }
                    "folderCache" -> result.success(cacheDir.absolutePath)
                    "folderData" -> result.success(filesDir.absolutePath)
                    "bagikanBerkas", "bukaBerkas" -> {
                        // Berkas buatan main.dart (laporan PDF, ekspor CSV/Excel): dikirim atau dibuka.
                        // "paket" = aplikasi tujuan langsung (WhatsApp, Gmail, Drive); kosong = pilih sendiri
                        try {
                            val berkas = File(call.argument<String>("path") ?: "")
                            val jenis = call.argument<String>("jenis") ?: "application/pdf"
                            val uri = FileProvider.getUriForFile(this, "$packageName.berkas", berkas)
                            if (call.method == "bagikanBerkas") {
                                val kirim = Intent(Intent.ACTION_SEND)
                                    .setType(jenis)
                                    .putExtra(Intent.EXTRA_STREAM, uri)
                                    .putExtra(Intent.EXTRA_SUBJECT, call.argument<String>("judul") ?: "Laporan BU TANI")
                                    // pesan pengantar: jadi keterangan PDF di WhatsApp / isi email
                                    .putExtra(Intent.EXTRA_TEXT, call.argument<String>("teks") ?: "")
                                    .addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
                                kirim.clipData = ClipData.newRawUri(berkas.name, uri)
                                bukaLangsung(kirim, call.argument<String>("paket"), "Kirim berkas lewat")
                            } else {
                                startActivity(
                                    Intent(Intent.ACTION_VIEW)
                                        .setDataAndType(uri, jenis)
                                        .addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
                                )
                            }
                            result.success(true)
                        } catch (e: Exception) {
                            // misalnya tidak ada aplikasi pembaca PDF
                            result.success(false)
                        }
                    }
                    else -> result.notImplemented()
                }
            }
    }

    /** Buka aplikasi tujuan langsung; bila tidak terpasang, tampilkan pilihan aplikasi. */
    private fun bukaLangsung(intent: Intent, paket: String?, judulPilihan: String) {
        if (!paket.isNullOrEmpty()) {
            // WhatsApp biasa dulu, lalu WhatsApp Business
            val daftar = if (paket == "com.whatsapp") listOf("com.whatsapp", "com.whatsapp.w4b") else listOf(paket)
            for (p in daftar) {
                try {
                    startActivity(Intent(intent).setPackage(p))
                    return
                } catch (e: ActivityNotFoundException) {
                    // belum terpasang: coba berikutnya
                }
            }
        }
        startActivity(Intent.createChooser(intent, judulPilihan))
    }

    // Android 13 ke atas wajib meminta izin notifikasi
    private fun askPermission() {
        if (Build.VERSION.SDK_INT >= 33 &&
            checkSelfPermission(Manifest.permission.POST_NOTIFICATIONS) != PackageManager.PERMISSION_GRANTED
        ) {
            requestPermissions(arrayOf(Manifest.permission.POST_NOTIFICATIONS), 1)
        }
    }

    // Supaya pemantauan tidak dimatikan penghemat baterai
    private fun mintaBebasBatasBaterai() {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.M) return
        val power = getSystemService(Context.POWER_SERVICE) as PowerManager
        if (power.isIgnoringBatteryOptimizations(packageName)) return
        try {
            startActivity(
                Intent(Settings.ACTION_REQUEST_IGNORE_BATTERY_OPTIMIZATIONS, Uri.parse("package:$packageName"))
            )
        } catch (e: Exception) {
            // HP tertentu tidak punya layar ini: atur manual di Pengaturan > Baterai
        }
    }
}

/**
 * Berjalan terus walau aplikasi ditutup: mendengarkan kiriman alat tanah di internet
 * dan menampilkan notifikasi saat tanah berubah menjadi kering.
 */
class PantauTanahService : Service() {
    companion object {
        fun mulai(context: Context) {
            val intent = Intent(context, PantauTanahService::class.java)
            try {
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                    context.startForegroundService(intent)
                } else {
                    context.startService(intent)
                }
            } catch (e: Exception) {
                // Android menolak (misalnya dari latar belakang): dicoba lagi saat aplikasi dibuka
            }
        }
    }

    @Volatile
    private var jalan = true
    private var pendengar: Thread? = null

    override fun onBind(intent: Intent?): IBinder? = null

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        buatKanalNotif(this)
        val notif = notifPantau("Menunggu data dari alat tanah...")
        if (Build.VERSION.SDK_INT >= 34) {
            startForeground(ID_PANTAU, notif, ServiceInfo.FOREGROUND_SERVICE_TYPE_SPECIAL_USE)
        } else {
            startForeground(ID_PANTAU, notif)
        }
        if (pendengar == null) {
            jalan = true
            pendengar = Thread { ulangiDengarkan() }.apply {
                isDaemon = true
                start()
            }
        }
        return START_STICKY
    }

    override fun onDestroy() {
        jalan = false
        pendengar?.interrupt()
        pendengar = null
        super.onDestroy()
    }

    private fun notifPantau(isi: String) =
        buatNotif(this, KANAL_PANTAU, "Memantau tanah", isi, android.R.drawable.ic_dialog_info, tetap = true)

    private fun ulangiDengarkan() {
        while (jalan) {
            try {
                dengarkan()
            } catch (e: Exception) {
                // internet putus: coba lagi sebentar lagi
            }
            try {
                Thread.sleep(30_000)
            } catch (e: InterruptedException) {
                return
            }
        }
    }

    /** Sambungan terbuka ke internet; setiap kiriman alat tanah langsung masuk. */
    private fun dengarkan() {
        val pref = getSharedPreferences("pantau_tanah", Context.MODE_PRIVATE)
        val sejak = pref.getString("idTerakhir", null) ?: "12h"
        val sambungan = URL("$ALAMAT_INTERNET/json?since=$sejak").openConnection() as HttpURLConnection
        sambungan.connectTimeout = 15_000
        sambungan.readTimeout = 120_000 // ntfy mengirim tanda hidup tiap ±45 detik
        try {
            sambungan.inputStream.bufferedReader().use { pembaca ->
                while (jalan) {
                    val baris = pembaca.readLine() ?: break
                    proses(baris)
                }
            }
        } finally {
            sambungan.disconnect()
        }
    }

    private fun proses(baris: String) {
        val pesan = try {
            JSONObject(baris)
        } catch (e: Exception) {
            return
        }
        if (pesan.optString("event") != "message") return
        val nilai = try {
            JSONObject(pesan.optString("message"))
        } catch (e: Exception) {
            return
        }
        if (nilai.has("carIp")) {
            periksaBaterai(pesan, nilai)
            return
        }
        if (!nilai.has("soil")) return

        val pref = getSharedPreferences("pantau_tanah", Context.MODE_PRIVATE)
        pref.edit().putString("idTerakhir", pesan.optString("id")).apply()
        // kiriman mode kalibrasi (angka ADC untuk layar Kalibrasi): bukan data pemantauan
        if (nilai.optBoolean("kal")) return

        val persen = nilai.optInt("soil")
        val kering = nilai.optBoolean("dry")
        val waktu = pesan.optLong("time") * 1000
        val dataBaru = System.currentTimeMillis() - waktu < 30 * 60 * 1000
        RiwayatTanah.tambah(this, waktu, persen, nilai.optInt("raw"), kering)

        val manager = getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
        val jam = SimpleDateFormat("HH:mm", Locale.getDefault()).format(Date(waktu))
        val keadaan = if (kering) "KERING, perlu disiram" else "aman"
        manager.notify(ID_PANTAU, notifPantau("Tanah $persen% ($keadaan) - pukul $jam"))

        if (dataBaru) PenjagaNotif.tanah(this, persen, kering, waktu)
    }
}

/** Bagian dari PantauTanahService: peringatan baterai mobil dari kiriman internet. */
fun PantauTanahService.periksaBaterai(pesan: JSONObject, nilai: JSONObject) {
    val pref = getSharedPreferences("pantau_tanah", Context.MODE_PRIVATE)
    pref.edit().putString("idTerakhir", pesan.optString("id")).apply()
    if (nilai.isNull("bat")) return

    val persen = nilai.optInt("bat")
    val lemah = nilai.optBoolean("batLow")
    val waktu = pesan.optLong("time") * 1000
    val dataBaru = System.currentTimeMillis() - waktu < 2 * 60 * 60 * 1000
    val sebelumnyaLemah = pref.getBoolean("bateraiLemah", false)
    pref.edit().putBoolean("bateraiLemah", lemah).apply()

    if (lemah && !sebelumnyaLemah && dataBaru) {
        val manager = getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
        manager.notify(
            2,
            buatNotif(
                this,
                KANAL_PERINGATAN,
                "Baterai mobil lemah $persen%",
                "Segera isi ulang baterai mobil penyiram.",
                android.R.drawable.ic_lock_idle_low_battery
            )
        )
    }
}

/** Menyalakan pemantauan lagi setelah HP dinyalakan ulang. */
class MulaiSaatNyala : BroadcastReceiver() {
    override fun onReceive(context: Context, intent: Intent) {
        if (intent.action == Intent.ACTION_BOOT_COMPLETED) {
            PantauTanahService.mulai(context)
        }
    }
}
