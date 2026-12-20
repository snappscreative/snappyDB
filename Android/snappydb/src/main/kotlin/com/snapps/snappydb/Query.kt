package com.snapps.snappydb

import kotlinx.serialization.SerializationException
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonNull
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive

/** How a [Query] condition compares a stored value. */
enum class Comparison(internal val op: String, internal val sql: String) {
    EQUALS("eq", "="), NOT_EQUALS("ne", "!="),
    LESS_THAN("lt", "<"), LESS_THAN_OR_EQUAL("le", "<="),
    GREATER_THAN("gt", ">"), GREATER_THAN_OR_EQUAL("ge", ">="),
    /** A text field that contains the value, case-sensitive. */
    CONTAINS("contains", ""),
}

enum class SortOrder { FORWARD, REVERSE }

/**
 * Filters, order and paging over the stored JSON, by key as it is stored: `"done"`, or `"address.city"` for a nested one.
 * The same query gives the same results from a JSON file, a SQLite database and Supabase, on Android and iOS.
 */
class Query private constructor(internal val conditions: List<Condition>, internal val sorts: List<Sort>, internal val maxCount: Int?, internal val skipped: Int) {
    internal class Condition(val field: String, val comparison: Comparison, val value: Any?)
    internal class Sort(val field: String, val order: SortOrder)

    /** Everything, in id order. */
    constructor() : this(emptyList(), emptyList(), null, 0)

    /** Every condition has to match; null matches a missing key or `null`. */
    fun where(field: String, comparison: Comparison, value: Any?) = Query(conditions + Condition(field, comparison, value), sorts, maxCount, skipped)

    /** One key after another; objects that tie stay in id order, as do all of them without a sort. */
    fun sortedBy(field: String, order: SortOrder = SortOrder.FORWARD) = Query(conditions, sorts + Sort(field, order), maxCount, skipped)

    /** A page: at most [count] objects after skipping [offset]; `count()` ignores it. */
    fun limit(count: Int, offset: Int = 0) = Query(conditions, sorts, maxOf(0, count), maxOf(0, offset))
}

// A JSON value as SQLite compares it: null, then numbers, then text by its UTF-8 bytes.
// Booleans are the numbers 1 and 0; objects and arrays count as null
internal sealed interface Scalar : Comparable<Scalar> {
    data object Null : Scalar
    data class Integer(val value: Long) : Scalar
    data class Real(val value: Double) : Scalar
    data class Text(val value: String) : Scalar

    private val rank get() = when (this) { Null -> 0; is Integer, is Real -> 1; is Text -> 2 }
    private val double get() = when (this) { is Integer -> value.toDouble(); is Real -> value; else -> 0.0 }

    override fun compareTo(other: Scalar): Int = when {
        rank != other.rank -> rank.compareTo(other.rank)
        this is Text && other is Text -> bytes(value, other.value)
        this is Integer && other is Integer -> value.compareTo(other.value)
        double < other.double -> -1
        double > other.double -> 1
        else -> 0
    }

    // For a JSON body; Booleans are already 1 and 0
    val json: JsonElement get() = when (this) { Null -> JsonNull; is Integer -> JsonPrimitive(value); is Real -> JsonPrimitive(value); is Text -> JsonPrimitive(value) }

    companion object {
        fun of(element: JsonElement?): Scalar {
            val value = element as? JsonPrimitive ?: return Null
            if (value is JsonNull) return Null
            if (value.isString) return Text(value.content)
            return when (value.content) {
                "true" -> Integer(1)
                "false" -> Integer(0)
                else -> value.content.toLongOrNull()?.let(::Integer) ?: Real(value.content.toDouble())
            }
        }

        // Unsigned bytes, as SQLite and Postgres compare them; a Kotlin String compares UTF-16, which puts emoji elsewhere
        fun bytes(a: String, b: String): Int {
            val left = a.toByteArray()
            val right = b.toByteArray()
            for (i in 0 until minOf(left.size, right.size)) {
                val order = (left[i].toInt() and 0xff).compareTo(right[i].toInt() and 0xff)
                if (order != 0) return order
            }
            return left.size.compareTo(right.size)
        }
    }
}

// A query with its keys checked and its values encoded, ready for either backend
internal class CompiledQuery(val conditions: List<Condition>, val sorts: List<Sort>, val maxCount: Int?, val skipped: Int) {
    class Condition(val path: List<String>, val comparison: Comparison, val value: Scalar)
    class Sort(val path: List<String>, val order: SortOrder)

    // An object with its JSON and its id as stored
    class Row<T>(val value: T, val json: JsonObject, val id: String)

    constructor(query: Query) : this(
        query.conditions.map { condition ->
            val element = try { JsonFile.element(condition.value) } catch (_: SerializationException) { null }
            if (element !is JsonPrimitive) throw SnappyError.invalidQuery("a value must be text, a number, a Boolean or null")
            val value = Scalar.of(element)
            if (condition.comparison == Comparison.CONTAINS && value !is Scalar.Text) throw SnappyError.invalidQuery("contains needs a text value")
            Condition(path(condition.field), condition.comparison, value)
        },
        query.sorts.map { Sort(path(it.field), it.order) },
        query.maxCount,
        query.skipped,
    )

    // The same rules the database applies: a null key fails every comparison except with null
    fun matches(json: JsonObject): Boolean = conditions.all { condition ->
        val field = value(condition.path, json)
        if (condition.value == Scalar.Null) return@all when (condition.comparison) {
            Comparison.EQUALS -> field == Scalar.Null
            Comparison.NOT_EQUALS -> field != Scalar.Null
            else -> false
        }
        if (field == Scalar.Null) return@all false
        val order = field.compareTo(condition.value)
        when (condition.comparison) {
            Comparison.EQUALS -> order == 0
            Comparison.NOT_EQUALS -> order != 0
            Comparison.LESS_THAN -> order < 0
            Comparison.LESS_THAN_OR_EQUAL -> order <= 0
            Comparison.GREATER_THAN -> order > 0
            Comparison.GREATER_THAN_OR_EQUAL -> order >= 0
            Comparison.CONTAINS -> field is Scalar.Text && field.value.contains((condition.value as Scalar.Text).value)
        }
    }

    val rowOrder: Comparator<Row<*>> = Comparator { left, right ->
        for (sort in sorts) {
            val order = value(sort.path, left.json).compareTo(value(sort.path, right.json))
            if (order != 0) return@Comparator if (sort.order == SortOrder.FORWARD) order else -order
        }
        idOrder.compare(left.id, right.id)
    }

    // Runs the query over rows held in memory, each already encoded as it is stored
    fun <T> run(rows: List<Row<T>>): List<T> {
        val page = rows.filter { matches(it.json) }.sortedWith(rowOrder).drop(skipped)
        return (maxCount?.let(page::take) ?: page).map { it.value }
    }

    // As the snappy_query function reads them
    val remoteConditions: List<Map<String, Any?>> get() = conditions.map { mapOf("path" to it.path, "op" to it.comparison.op, "value" to it.value.json) }
    val remoteSorts: List<Map<String, Any?>> get() = sorts.map { mapOf("path" to it.path, "desc" to (it.order == SortOrder.REVERSE)) }

    companion object {
        // The order every backend stores and returns ids in: by the id's value, so integer ids run 1, 2, 10, then by its text
        val idOrder: Comparator<String> = Comparator { left, right -> idValue(left).compareTo(idValue(right)).takeIf { it != 0 } ?: Scalar.bytes(left, right) }

        // The id as stored in the database and in Supabase
        fun idText(id: Any): String = JsonFile.text(JsonFile.element(id))

        // The id's value for ordering, as the database's json_extract gives it; an object or array id orders by its text
        fun idValue(text: String): Scalar = JsonFile.parse(text).let { if (it is JsonPrimitive) Scalar.of(it) else Scalar.Text(text) }

        // A missing key, or a path through something that isn't an object, is null
        fun value(path: List<String>, json: JsonObject): Scalar =
            Scalar.of(path.fold(json as JsonElement?) { current, key -> (current as? JsonObject)?.get(key) })

        private val key = Regex("[A-Za-z0-9_]+")

        private fun path(field: String): List<String> = field.split('.').also { keys ->
            if (!keys.all(key::matches)) throw SnappyError.invalidQuery("\"$field\" isn't a key: use letters, digits and underscores, with dots between nested keys")
        }
    }
}
