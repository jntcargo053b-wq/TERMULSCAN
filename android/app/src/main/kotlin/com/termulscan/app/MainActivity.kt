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
    private lateinit var cameraLocation: CameraLocationTracker

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        locationManager = getSystemService(LOCATION_SERVICE) as LocationManager
        cameraLocation = CameraLocationTracker(locationManager)

        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, CHANNEL)
            .setMethodCallHandler { call, result ->
                val sessionId = call.argument<Int>("sessionId")
                when (call.method) {
                    "getLocation" -> getCurrentLocation(result)
                    "getStorageInfo" -> getStorageInfo(result)
                    "startCameraLocation" -> {
                        val fine = hasFineLocation()
                        val permitted = fine || hasCoarseLocation()
                        result.success(
                            sessionId != null && permitted && cameraLocation.start(sessionId, fine),
                        )
                    }
                    "getCameraLocationStatus" ->
                        result.success(sessionId?.let(cameraLocation::current)?.toResult())
                    "captureCameraLocation" -> {
                        if (sessionId == null) result.success(null)
                        else cameraLocation.capture(sessionId) { result.success(it?.toResult()) }
                    }
                    "stopCameraLocation" -> {
                        if (sessionId != null) cameraLocation.stop(sessionId)
                        result.success(null)
                    }
                    else -> result.notImplemented()
                }
            }
    }

    override fun onStop() {
        if (::cameraLocation.isInitialized) cameraLocation.stop()
        super.onStop()
    }

    private fun CameraLocationFix.toResult() = locationMap(location, ageMillis, isFallback)

    private fun hasFineLocation() = checkSelfPermission(
        Manifest.permission.ACCESS_FINE_LOCATION,
    ) == PackageManager.PERMISSION_GRANTED

    private fun hasCoarseLocation() = checkSelfPermission(
        Manifest.permission.ACCESS_COARSE_LOCATION,
    ) == PackageManager.PERMISSION_GRANTED

    private fun locationMap(loc: Location, ageMillis: Long, isFallback: Boolean): Map<String, Any?> =
        mapOf(
            "lat" to loc.latitude,
            "lng" to loc.longitude,
            "accuracy" to if (loc.hasAccuracy() && loc.accuracy > 0f) loc.accuracy else null,
            "ageMillis" to ageMillis,
            "provider" to loc.provider,
            "isFallback" to isFallback,
        )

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

    private fun getCurrentLocation(result: Result) {
        val hasFineLocation = hasFineLocation()
        if (!hasFineLocation && !hasCoarseLocation()) {
            result.error("PERMISSION_DENIED", "Location permission not granted", null)
            return
        }

        fun ageMillis(loc: Location): Long {
            if (loc.elapsedRealtimeNanos <= 0L) return Long.MAX_VALUE
            return ((SystemClock.elapsedRealtimeNanos() - loc.elapsedRealtimeNanos) / 1_000_000L)
                .coerceAtLeast(0L)
        }

        val providers = if (hasFineLocation) {
            listOf(LocationManager.GPS_PROVIDER, LocationManager.NETWORK_PROVIDER)
        } else {
            listOf(LocationManager.NETWORK_PROVIDER)
        }
        val cached = providers.mapNotNull { provider ->
            try {
                locationManager.getLastKnownLocation(provider)
            } catch (_: SecurityException) {
                null
            } catch (_: IllegalArgumentException) {
                null
            }
        }.filter {
            ageMillis(it) <= 30_000L && it.latitude.isFinite() && it.longitude.isFinite()
        }.minWithOrNull(
            compareBy<Location> { ageMillis(it) / 2_000L }
                .thenBy { if (it.hasAccuracy() && it.accuracy > 0f) it.accuracy else Float.MAX_VALUE }
                .thenBy { ageMillis(it) }
        )
        if (cached != null) {
            val age = ageMillis(cached)
            result.success(locationMap(cached, age, age > 3_000L))
            return
        }

        val handler = Handler(Looper.getMainLooper())
        var resultSent = false
        lateinit var listener: LocationListener
        lateinit var timeout: Runnable

        fun finish(location: Location?) {
            if (resultSent) return
            resultSent = true
            handler.removeCallbacks(timeout)
            try {
                locationManager.removeUpdates(listener)
            } catch (_: SecurityException) {
                // Permission can be withdrawn while waiting.
            }
            result.success(location?.let { locationMap(it, ageMillis(it), false) })
        }

        timeout = Runnable { finish(null) }
        listener = object : LocationListener {
            override fun onLocationChanged(location: Location) {
                if (!location.latitude.isFinite() || !location.longitude.isFinite()) return
                if (ageMillis(location) <= 5_000L) finish(location)
            }

            override fun onStatusChanged(provider: String?, status: Int, extras: Bundle?) {}
            override fun onProviderEnabled(provider: String) {}
            override fun onProviderDisabled(provider: String) {}
        }

        var requested = false
        for (provider in providers) {
            try {
                if (!locationManager.isProviderEnabled(provider)) continue
                locationManager.requestLocationUpdates(
                    provider, 750L, 0f, listener, Looper.getMainLooper(),
                )
                requested = true
            } catch (_: SecurityException) {
                // Permission changed.
            } catch (_: IllegalArgumentException) {
                // Provider unavailable.
            }
        }
        if (requested) handler.postDelayed(timeout, 7_000L)
        else result.error("NO_PROVIDER", "No location provider enabled", null)
    }
}
