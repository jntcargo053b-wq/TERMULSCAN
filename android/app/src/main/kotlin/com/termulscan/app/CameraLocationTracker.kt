package com.termulscan.app

import android.location.Location
import android.location.LocationListener
import android.location.LocationManager
import android.os.Build
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import android.os.SystemClock
import kotlin.math.abs

internal data class CameraLocationFix(
    val location: Location,
    val ageMillis: Long,
    val isFallback: Boolean,
)

internal class CameraLocationTracker(private val manager: LocationManager) {
    private val handler = Handler(Looper.getMainLooper())
    private var active: Session? = null

    private class Session(
        val id: Int,
        val startedNanos: Long,
    ) {
        val samples = ArrayDeque<Location>()
        lateinit var listener: LocationListener
        var pending: PendingCapture? = null
    }

    private class PendingCapture(
        val shutterNanos: Long,
        val reply: (CameraLocationFix?) -> Unit,
        val timeout: Runnable,
    )

    fun start(id: Int, hasFineLocation: Boolean): Boolean {
        stop()
        val session = Session(id, SystemClock.elapsedRealtimeNanos())
        session.listener = object : LocationListener {
            override fun onLocationChanged(location: Location) {
                if (active !== session) return
                if (!remember(session, location, SystemClock.elapsedRealtimeNanos())) return
                session.pending?.let { pending ->
                    select(session, pending.shutterNanos)?.let { complete(session, it) }
                }
            }

            override fun onStatusChanged(provider: String?, status: Int, extras: Bundle?) {}
            override fun onProviderEnabled(provider: String) {}
            override fun onProviderDisabled(provider: String) {}
        }
        active = session
        val providers = buildList {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
                add(LocationManager.FUSED_PROVIDER)
            }
            if (hasFineLocation) add(LocationManager.GPS_PROVIDER)
            add(LocationManager.NETWORK_PROVIDER)
        }
        var listening = false
        for (provider in providers) {
            try {
                if (!manager.isProviderEnabled(provider)) continue
                manager.getLastKnownLocation(provider)?.let {
                    remember(session, it, SystemClock.elapsedRealtimeNanos())
                }
                manager.requestLocationUpdates(
                    provider, 750L, 0f, session.listener, Looper.getMainLooper(),
                )
                listening = true
            } catch (_: SecurityException) {
                // Permissions may change while the camera is open.
            } catch (_: IllegalArgumentException) {
                // Some devices do not provide both sources.
            }
        }
        val available = listening || session.samples.isNotEmpty()
        if (!available) stop(id)
        return available
    }

    fun current(id: Int): CameraLocationFix? {
        val session = active?.takeIf { it.id == id } ?: return null
        return select(session, SystemClock.elapsedRealtimeNanos())
    }

    fun capture(id: Int, reply: (CameraLocationFix?) -> Unit) {
        val session = active?.takeIf { it.id == id }
        if (session == null) {
            reply(null)
            return
        }
        val shutter = SystemClock.elapsedRealtimeNanos()
        val existing = select(session, shutter)
        complete(session, null)
        if (existing != null) {
            reply(existing)
            return
        }

        val timeout = Runnable { complete(session, select(session, shutter)) }
        session.pending = PendingCapture(shutter, reply, timeout)
        handler.postDelayed(timeout, AFTER_SHUTTER_MS)
    }

    fun stop(id: Int? = null) {
        val session = active ?: return
        if (id != null && session.id != id) return
        active = null
        try {
            manager.removeUpdates(session.listener)
        } catch (_: SecurityException) {
            // An already revoked permission needs no further action.
        }
        complete(session, null)
    }

    private fun complete(session: Session, fix: CameraLocationFix?) {
        val pending = session.pending ?: return
        session.pending = null
        handler.removeCallbacks(pending.timeout)
        pending.reply(fix)
    }

    private fun remember(session: Session, location: Location, now: Long): Boolean {
        val measured = location.elapsedRealtimeNanos
        if (measured <= 0 || measured > now || now - measured > LAST_LOCATION_NANOS ||
            !validCoordinates(location)
        ) {
            return false
        }
        if (session.samples.size >= 24) session.samples.removeFirst()
        session.samples.addLast(Location(location))
        return true
    }

    private fun select(session: Session, shutterNanos: Long): CameraLocationFix? {
        val recent = session.samples.filter {
            it.elapsedRealtimeNanos >= shutterNanos - LAST_LOCATION_NANOS &&
                it.elapsedRealtimeNanos <= shutterNanos + AFTER_SHUTTER_MS * NANOS_PER_MS
        }
        val live = recent.filter {
            it.elapsedRealtimeNanos >= session.startedNanos &&
                abs(it.elapsedRealtimeNanos - shutterNanos) <= LIVE_LOCATION_NANOS
        }
        val candidates = live.ifEmpty { recent }
        val closest = candidates.minOfOrNull { abs(it.elapsedRealtimeNanos - shutterNanos) }
            ?: return null
        val best = candidates
            .filter { abs(it.elapsedRealtimeNanos - shutterNanos) <= closest + SIMILAR_TIME_NANOS }
            .minWithOrNull(
                compareBy<Location> { accuracy(it) }
                    .thenBy { abs(it.elapsedRealtimeNanos - shutterNanos) }
                    .thenByDescending { it.elapsedRealtimeNanos },
            ) ?: return null
        return CameraLocationFix(
            best,
            abs(shutterNanos - best.elapsedRealtimeNanos) / NANOS_PER_MS,
            isFallback = live.isEmpty(),
        )
    }

    private fun validCoordinates(location: Location): Boolean =
        location.latitude.isFinite() && location.latitude in -90.0..90.0 &&
            location.longitude.isFinite() && location.longitude in -180.0..180.0

    private fun accuracy(location: Location): Float =
        if (location.hasAccuracy() && location.accuracy.isFinite() && location.accuracy > 0f) {
            location.accuracy
        } else {
            Float.POSITIVE_INFINITY
        }

    private companion object {
        const val NANOS_PER_MS = 1_000_000L
        const val LAST_LOCATION_NANOS = 15_000L * NANOS_PER_MS
        const val LIVE_LOCATION_NANOS = 3_000L * NANOS_PER_MS
        const val AFTER_SHUTTER_MS = 1_000L
        const val SIMILAR_TIME_NANOS = 750L * NANOS_PER_MS
    }
}
