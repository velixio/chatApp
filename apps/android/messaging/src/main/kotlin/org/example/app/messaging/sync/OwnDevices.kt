package org.example.app.messaging.sync

import org.example.app.messaging.ports.Repository

/**
 * My own devices as the server last listed them (`GET /v1/devices`), kept in `kv`. A leaf of my own account counts as one
 * of my devices only when its device ID is on this list: any member of an MLS group can name a leaf `<myAccount>/<anything>`.
 * Written when the list is read by [DeviceSync.reconcileOwnDevices] (only when the list contains this device) or by the
 * inbox when it meets a device it does not know.
 */
object OwnDevices {
    private const val KEY = "ownDevices.listed"

    /** The device IDs last listed, or the empty set when no list has been stored yet. */
    fun known(repo: Repository): Set<String> =
        repo.get(KEY)?.decodeToString()?.split('\n')?.filter { it.isNotEmpty() }?.toSet().orEmpty()

    fun store(repo: Repository, deviceIds: Set<String>) = repo.set(KEY, deviceIds.sorted().joinToString("\n").encodeToByteArray())
}
