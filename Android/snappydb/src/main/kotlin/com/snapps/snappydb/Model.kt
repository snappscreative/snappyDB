package com.snapps.snappydb

import kotlinx.serialization.KSerializer
import kotlinx.serialization.json.JsonElement

/**
 * An object SnappyDB stores: `@Serializable`, with a stable [id], and a companion that says how it's stored.
 *
 * ```
 * @Serializable
 * data class Note(override val id: String, val title: String, val done: Boolean = false) : Storable {
 *     companion object : Model<Note>("Note", { Note.serializer() })
 * }
 * val notes = Service(Note)
 * ```
 */
interface Storable {
    /** Text, a number, or a [java.util.UUID] with [UUIDSerializer]. Stored under the JSON key `id`. */
    val id: Any
}

/** Stored JSON that can change shape: raise [version] and move older objects up one version at a time. */
interface Versioned {
    /** Raise it when the stored JSON shape changes. */
    val version: Int get() = 1

    /** Moves one stored object from version [from] to [from] + 1. Throw to stop and keep the stored data as it is. The id must stay the same. */
    fun migrate(json: MutableMap<String, JsonElement>, from: Int) {}
}

/**
 * How a [Storable] is stored, written as its companion object.
 * @param storageName the file, database or Supabase collection. Renaming the class never loses its data; keep this once shipped, and the same as on iOS.
 */
abstract class Model<T : Storable>(val storageName: String, serializer: () -> KSerializer<T>, final override val version: Int = 1) : Versioned {
    internal val codec: KSerializer<T> by lazy(serializer)

    /** The order `fetchAll()` and `changes()` return; without it, objects come in id order, as they are stored. */
    open val defaultSort: Comparator<in T>? get() = null

    internal fun sorted(objects: List<T>): List<T> = defaultSort?.let { objects.sortedWith(it) } ?: objects
}
