package com.termulscan.app

import android.Manifest
import android.content.pm.PackageManager
import android.location.Location
import android.location.LocationListener
import android.location.LocationManager
import android.os.Bundle
import android.os.SystemClock
import android.os.StatFs
import android.os.Handler
import android.os.Looper
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import io.flutter.plugin.common.MethodChannel.Result

class MainActivity : FlutterActivity() {
    private val CHANNEL = "com.termulscan.app/location"
    private lateinit var locationManager: LocationManager

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        locationManager = getSystemService(LOCATION_SERVICE) as LocationManager

        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, CHANNEL)
            .setMethodCallHandler { call, result ->
                if (call.method == "getLocation") {
                    getCurrentLocation(result, call.argument<Boolean>("forceFresh") == true)
                } else if (call.method == "getStorageInfo") {
                    getStorageInfo(result)
                } else {
                    result.notImplemented()
                }
            }
    }

    private fun getStorageInfo(result: Result) {
        val dir = getExternalFilesDir(null)
        if (dir == null) {
            result.error("STORAGE_UNAVAILABLE", "Storage directory unavailable", null)
            return
        }
        try {
            val stat = StatFs(dir.absolutePath)
            result.success(
                mapOf(
                    "availableBytes" to stat.availableBytes,
                    "totalBytes" to stat.totalBytes
                )
            )
        } catch (e: Exception) {
            result.error("STORAGE_CHECK_FAILED", "Unable to query storage", e.message)
        }
    }

    private fun getCurrentLocation(result: Result, forceFresh: Boolean = false) {
        val hasFineLocation = checkSelfPermission(
            Manifest.permission.ACCESS_FINE_LOCATION
        ) == PackageManager.PERMISSION_GRANTED
        val hasCoarseLocation = checkSelfPermission(
            Manifest.permission.ACCESS_COARSE_LOCATION
        ) == PackageManager.PERMISSION_GRANTED

        if (!hasFineLocation && !hasCoarseLocation) {
            result.error("PERMISSION_DENIED", "Location permission not granted", null)
            return
        }

        fun ageMillis(loc: Location): Long {
            if (loc.elapsedRealtimeNanos <= 0L) return Long.MAX_VALUE
            return ((SystemClock.elapsedRealtimeNanos() - loc.elapsedRealtimeNanos) / 1_000_000L)
                .coerceAtLeast(0L)
        }

        fun isUsable(loc: Location?): Boolean {
            return loc != null &&
                ageMillis(loc) <= 30_000L &&
                loc.latitude.isFinite() && loc.longitude.isFinite()
        }

        fun locationMap(loc: Location, isFallback: Boolean): Map<String, Any?> {
            return mapOf(
                "lat" to loc.latitude,
                "lng" to loc.longitude,
                "accuracy" to if (loc.hasAccuracy() && loc.accuracy > 0f) loc.accuracy else null,
                "ageMillis" to ageMillis(loc),
                "provider" to loc.provider,
                "isFallback" to isFallback
            )
        }

        val providers = listOf(LocationManager.GPS_PROVIDER, LocationManager.NETWORK_PROVIDER)
        if (!forceFresh) {
            val cachedBest = providers.mapNotNull { provider ->
                try {
                    locationManager.getLastKnownLocation(provider)
                } catch (_: SecurityException) { null }
            }.filter(::isUsable).minWithOrNull(
                compareBy<Location> { ageMillis(it) / 2_000L }
                    .thenBy { if (it.hasAccuracy() && it.accuracy > 0f) it.accuracy else Float.MAX_VALUE }
                    .thenBy { ageMillis(it) }
            )
            if (cachedBest != null) {
                result.success(locationMap(cachedBest, ageMillis(cachedBest) > 3_000L))
                return
            }
        }

        val handler = Handler(Looper.getMainLooper())
        val requestStartedNanos = SystemClock.elapsedRealtimeNanos()
        var resultSent = false
        var bestFresh: Location? = null
        var timeoutRunnable: Runnable? = null
        var locationListener: LocationListener? = null

        fun finish(location: Location?) {
            if (resultSent) return
            resultSent = true
            timeoutRunnable?.let(handler::removeCallbacks)
            try {
                locationListener?.let { locationManager.removeUpdates(it) }
            } catch (_: Exception) {}
            if (location != null) {
                result.success(locationMap(location, false))
            } else {
                result.success(mapOf(
                    "lat" to null, "lng" to null, "accuracy" to null,
                    "ageMillis" to null, "provider" to null, "isFallback" to false
                ))
            }
        }

        fun accuracyMeters(location: Location): Float {
            return if (location.hasAccuracy() && location.accuracy.isFinite() && location.accuracy > 0f) {
                location.accuracy
            } else {
                Float.POSITIVE_INFINITY
            }
        }

        locationListener = object : LocationListener {
            override fun onLocationChanged(location: Location) {
                if (resultSent || !location.latitude.isFinite() || !location.longitude.isFinite()) return
                if (ageMillis(location) > 5_000L) return
                // Provider dapat mengirim fix lama setelah listener didaftarkan.
                if (forceFresh && location.elapsedRealtimeNanos < requestStartedNanos) return

                if (!forceFresh || !hasFineLocation) {
                    finish(location)
                    return
                }
                val accuracy = accuracyMeters(location)
                val current = bestFresh
                if (current == null || accuracy < accuracyMeters(current) ||
                    (accuracy == accuracyMeters(current) &&
                        location.elapsedRealtimeNanos > current.elapsedRealtimeNanos)
                ) {
                    bestFresh = location
                }

                // Akurasi 10 m hanya mempercepat hasil. Saat waktu habis,
                // fix terbaik tetap dipakai meski akurasinya lebih rendah.
                if (location.provider == LocationManager.GPS_PROVIDER && accuracy <= 10f) {
                    finish(bestFresh)
                }
            }

            override fun onStatusChanged(provider: String?, status: Int, extras: Bundle?) {}
            override fun onProviderEnabled(provider: String) {}
            override fun onProviderDisabled(provider: String) {}
        }

        var requested = false
        for (provider in providers) {
            try {
                if (locationManager.isProviderEnabled(provider)) {
                    // Continuous updates diperlukan agar fix awal yang kasar
                    // dapat diperbaiki oleh sampel berikutnya.
                    locationManager.requestLocationUpdates(
                        provider, 750L, 0f, locationListener!!, Looper.getMainLooper()
                    )
                    requested = true
                }
            } catch (_: Exception) {
                // Provider unavailable or permission changed; try the other one.
            }
        }

        if (!requested) {
            result.error("NO_PROVIDER", "No location provider enabled", null)
            return
        }

        timeoutRunnable = Runnable { finish(bestFresh) }
            .also { handler.postDelayed(it, if (forceFresh) 4_000L else 7_000L) }
    }
}
