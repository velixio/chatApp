package org.example.app.live

import android.app.Activity
import android.app.Application
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.os.BatteryManager
import android.os.Build
import android.os.Bundle
import android.os.Debug
import android.os.PowerManager
import android.os.Process
import android.util.Log
import java.util.concurrent.Executor
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import org.example.app.AppGraph
import org.example.app.BuildConfig
import org.example.app.calls.android.CallsRuntime
import org.example.app.contracts.ServerException
import org.example.app.core.calls.CallState
import org.example.app.net.api.DeviceMetricsApi
import org.example.app.net.diagnostics.DeviceInfo
import org.example.app.net.diagnostics.DeviceMetricsPolicy
import org.example.app.net.diagnostics.MetricActivity
import org.example.app.net.diagnostics.MetricEvent
import org.example.app.net.diagnostics.PlatformReading

private const val TAG = "DeviceMetrics"
private const val ENGINE_POLL_MS = 2_000L

/**
 * Device health metrics (spec 2026-12-07-device-health-metrics). Reads the platform values and feeds
 * [DeviceMetricsPolicy], which decides what is kept and when it is sent. Nothing heavy runs at install: the graph is
 * only touched once the first activity starts.
 */
class DeviceMetricsWiring private constructor(
    private val app: Application,
    private val graph: () -> AppGraph,
    private val onCallEnd: () -> Unit,
) {
    private val policy = DeviceMetricsPolicy()
    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.Default)
    private val uploading = Mutex()
    private val power = app.getSystemService(Context.POWER_SERVICE) as PowerManager
    private val battery = app.getSystemService(Context.BATTERY_SERVICE) as BatteryManager
    private val lock = Any()
    private val policyLock = Any()
    private var started = 0
    private var tickJob: Job? = null
    private var callWatch: Job? = null
    private var call: CallState? = null
    private var thermalStatus = -1

    private fun install() {
        app.registerActivityLifecycleCallbacks(object : Application.ActivityLifecycleCallbacks {
            override fun onActivityStarted(activity: Activity) {
                val first = synchronized(lock) { ++started == 1 }
                if (first) onForeground()
            }

            override fun onActivityStopped(activity: Activity) {
                val last = synchronized(lock) { --started == 0 }
                if (last) onBackground()
            }

            override fun onActivityCreated(activity: Activity, savedInstanceState: Bundle?) {}
            override fun onActivityResumed(activity: Activity) {}
            override fun onActivityPaused(activity: Activity) {}
            override fun onActivitySaveInstanceState(activity: Activity, outState: Bundle) {}
            override fun onActivityDestroyed(activity: Activity) {}
        })
        val inline = Executor { it.run() }
        // Thermal status is optional telemetry: a device or test shadow that cannot register must not crash app start.
        try {
            power.addThermalStatusListener(inline) { status ->
                val changed = synchronized(lock) { (status != thermalStatus).also { thermalStatus = status } }
                if (changed && foreground()) scope.launch { record(MetricEvent.Thermal) }
            }
        } catch (e: RuntimeException) {
            Log.w(TAG, "thermal listener unavailable: ${e.javaClass.simpleName}")
        }
    }

    private fun foreground() = synchronized(lock) { started > 0 }

    private fun onForeground() {
        tickJob?.cancel()
        scope.launch { record(MetricEvent.Foreground) }
        tickJob = scope.launch {
            while (true) {
                delay(DeviceMetricsPolicy.TICK_MS)
                record(MetricEvent.Tick)
                upload(background = false)
            }
        }
        if (callWatch == null) callWatch = scope.launch { watchCalls() }
        scope.launch { upload(background = false) }
    }

    private fun onBackground() {
        tickJob?.cancel()
        tickJob = null
        scope.launch {
            record(MetricEvent.Background)
            upload(background = true)
        }
    }

    private suspend fun watchCalls() {
        try {
            // Wait for the graph to publish its engine instead of forcing it here (touching graph().callEngine
            // would replace the engine the call screens already hold in CallsRuntime).
            var engine = CallsRuntime.engine
            while (engine == null) {
                delay(ENGINE_POLL_MS)
                engine = CallsRuntime.engine
            }
            engine.state.collect { next ->
                val was = call?.takeIf { !it.isEnded }
                val now = next?.takeIf { !it.isEnded }
                call = now
                when {
                    was == null && now != null -> scope.launch { record(MetricEvent.CallStart) }
                    was != null && now == null -> {
                        scope.launch { record(MetricEvent.CallEnd) }
                        onCallEnd()
                    }
                }
            }
        } catch (e: CancellationException) {
            throw e
        } catch (e: Exception) {
            Log.w(TAG, "call watch stopped: ${e.javaClass.simpleName}")
        }
    }

    private fun activity(): MetricActivity {
        val c = call
        return when {
            c != null -> if (c.isVideoOn) MetricActivity.CallVideo else MetricActivity.CallAudio
            foreground() -> MetricActivity.Chat
            else -> MetricActivity.Idle
        }
    }

    /** Runs on [scope] (Default): reading Debug.getPss and registerReceiver must stay off the main thread. */
    private fun record(event: MetricEvent) {
        try {
            val reading = read()
            synchronized(policyLock) { policy.record(event, activity(), reading) }
        } catch (e: Exception) {
            Log.w(TAG, "sample failed: ${e.javaClass.simpleName}")
        }
    }

    private fun read(): PlatformReading {
        val status = power.currentThermalStatus
        synchronized(lock) { thermalStatus = status }
        val pct = battery.getIntProperty(BatteryManager.BATTERY_PROPERTY_CAPACITY)
        val sticky: Intent? = app.registerReceiver(null, IntentFilter(Intent.ACTION_BATTERY_CHANGED))
        val temp = sticky?.takeIf { it.hasExtra(BatteryManager.EXTRA_TEMPERATURE) }?.getIntExtra(BatteryManager.EXTRA_TEMPERATURE, 0)
        return PlatformReading(
            thermalStatus = status,
            batteryPct = pct,
            charging = battery.isCharging,
            lowPower = power.isPowerSaveMode,
            batteryTempTenthsC = temp,
            cpuTotalMs = Process.getElapsedCpuTime(),
            pssKb = Debug.getPss(),
        )
    }

    /** Sends queued samples in batches. Skips when not due or when nobody is signed in; failures stay queued. */
    private suspend fun upload(background: Boolean) {
        if (!synchronized(policyLock) { policy.uploadDue(background) }) return
        uploading.withLock {
            if (!synchronized(policyLock) { policy.uploadDue(background) }) return
            try {
                val client = graph().openSession()?.client ?: return
                val api = DeviceMetricsApi(client)
                val info = DeviceInfo(Build.MODEL, Build.VERSION.RELEASE, BuildConfig.VERSION_NAME, BuildConfig.VERSION_CODE.toString())
                while (true) {
                    val batch = synchronized(policyLock) { policy.nextBatch() }
                    if (batch.isEmpty()) return
                    try {
                        api.upload(synchronized(policyLock) { policy.body(info, batch) })
                        synchronized(policyLock) { policy.uploaded(batch.size) }
                    } catch (e: ServerException) {
                        // A rejected body (400) would be rejected again: drop it. Anything else stays queued.
                        if (e.status == 400) synchronized(policyLock) { policy.uploaded(batch.size) } else { synchronized(policyLock) { policy.uploadFailed() }; return }
                    }
                }
            } catch (e: CancellationException) {
                throw e
            } catch (e: Exception) {
                synchronized(policyLock) { policy.uploadFailed() }
                Log.w(TAG, "upload failed: ${e.javaClass.simpleName}")
            }
        }
    }

    companion object {
        fun install(app: Application, onCallEnd: () -> Unit = {}, graph: () -> AppGraph) {
            DeviceMetricsWiring(app, graph, onCallEnd).install()
        }
    }
}
