package com.snapps.snappydb

/**
 * What SnappyDB did or what went wrong, for the app's own reporting; off until the app passes a handler.
 * Anonymized: an event name, the collection's storageName, and details such as an error kind or a version, never objects, values, messages or paths.
 *
 * @property name for example "failed", "migrated", "reset", "wipe", "sync", "sync.failed", "fetch.cache"
 * @property collection the storageName, value name or blob folder, null for wipe
 * @property details for example "operation" to "save", "error" to "corrupted"
 */
data class SnappyEvent(val name: String, val collection: String? = null, val details: Map<String, String> = emptyMap()) {
    companion object {
        @Volatile private var handler: ((SnappyEvent) -> Unit)? = null

        /** Every event goes to the handler, called on whichever thread the work ran; keep it quick. Null stops reporting. */
        fun report(handler: ((SnappyEvent) -> Unit)?) { this.handler = handler }

        /** Also for libraries built on SnappyDB, so one handler sees everything; an error adds its kind and number, not its text. */
        fun send(name: String, collection: String? = null, error: Throwable? = null, details: Map<String, String> = emptyMap()) {
            val handler = handler ?: return
            val described = when (error) {
                null -> emptyMap()
                is SnappyError -> error.report
                else -> mapOf("error" to error.javaClass.name)
            }
            handler(SnappyEvent(name, collection, details + described))
        }
    }
}
