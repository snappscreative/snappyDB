package com.snapps.snappydb

import kotlinx.serialization.ExperimentalSerializationApi
import kotlinx.serialization.KSerializer
import kotlinx.serialization.SerializationException
import kotlinx.serialization.descriptors.PrimitiveKind
import kotlinx.serialization.descriptors.PrimitiveSerialDescriptor
import kotlinx.serialization.encoding.Decoder
import kotlinx.serialization.encoding.Encoder
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonNull
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import kotlinx.serialization.serializer
import java.math.BigDecimal
import java.math.MathContext
import java.math.RoundingMode
import java.time.Instant
import java.util.Base64
import java.util.UUID

// Serializers that write what Swift's JSONEncoder writes, for models synced with an iOS app

/** A UUID as Swift writes it, in capitals. Use it for ids: the text is the row's key, so another spelling would be another row. */
object UUIDSerializer : KSerializer<UUID> {
    override val descriptor = PrimitiveSerialDescriptor("com.snapps.snappydb.UUID", PrimitiveKind.STRING)
    override fun serialize(encoder: Encoder, value: UUID) = encoder.encodeString(text(value))
    override fun deserialize(decoder: Decoder): UUID = decoder.decodeString().let { text ->
        try { UUID.fromString(text) } catch (error: IllegalArgumentException) { throw SerializationException("not a UUID: $text", error) }
    }
    internal fun text(value: UUID) = value.toString().uppercase()
}

/** An Instant as Swift writes a Date: seconds since 1 January 2001. */
object DateSerializer : KSerializer<Instant> {
    private const val REFERENCE = 978_307_200L
    override val descriptor = PrimitiveSerialDescriptor("com.snapps.snappydb.Date", PrimitiveKind.DOUBLE)
    override fun serialize(encoder: Encoder, value: Instant) = encoder.encodeDouble(seconds(value))
    override fun deserialize(decoder: Decoder): Instant {
        val seconds = decoder.decodeDouble()
        val whole = Math.floor(seconds)
        return Instant.ofEpochSecond(whole.toLong() + REFERENCE, ((seconds - whole) * 1e9).toLong())
    }
    internal fun seconds(value: Instant) = (value.epochSecond - REFERENCE) + value.nano / 1e9
}

/** Bytes as Swift writes Data: Base64 text. */
object DataSerializer : KSerializer<ByteArray> {
    override val descriptor = PrimitiveSerialDescriptor("com.snapps.snappydb.Data", PrimitiveKind.STRING)
    override fun serialize(encoder: Encoder, value: ByteArray) = encoder.encodeString(Base64.getEncoder().encodeToString(value))
    override fun deserialize(decoder: Decoder): ByteArray = decoder.decodeString().let { text ->
        try { Base64.getDecoder().decode(text) } catch (error: IllegalArgumentException) { throw SerializationException("not Base64", error) }
    }
}

// The {type, schema, version, ...} files written for collections and single values, with the bytes Swift would write
internal object JsonFile {

    // A missing optional is left out and an unknown key is skipped, like Swift's Codable
    @OptIn(ExperimentalSerializationApi::class)
    val json = Json { ignoreUnknownKeys = true; encodeDefaults = true; explicitNulls = false }

    fun <T> element(codec: KSerializer<T>, value: T): JsonElement = json.encodeToJsonElement(codec, value)

    // An id or a query value, encoded the way it is inside an object
    fun element(value: Any?): JsonElement = when (value) {
        null -> JsonNull
        is JsonElement -> value
        is String -> JsonPrimitive(value)
        is Boolean -> JsonPrimitive(value)
        is Number -> JsonPrimitive(value)
        is UUID -> JsonPrimitive(UUIDSerializer.text(value))
        is Instant -> JsonPrimitive(DateSerializer.seconds(value))
        else -> json.encodeToJsonElement(json.serializersModule.serializer(value.javaClass), value)
    }

    fun parse(text: String): JsonElement = try { json.parseToJsonElement(text) } catch (error: SerializationException) { throw SnappyError.corrupted(error) }

    // Also refuses a value that breaks the model's own checks, such as a require in its init
    fun <T> decode(codec: KSerializer<T>, element: JsonElement): T? = try { json.decodeFromJsonElement(codec, element) } catch (_: IllegalArgumentException) { null }

    // Sorted keys, so the same objects always give the same text; the same text as Swift, since ids are keys in the database and in Supabase
    fun text(element: JsonElement): String = StringBuilder().also { write(element, it) }.toString()

    private fun write(element: JsonElement, out: StringBuilder) {
        when (element) {
            is JsonNull -> out.append("null")
            is JsonPrimitive -> if (element.isString) quote(element.content, out) else out.append(number(element.content))
            is JsonArray -> element.joinTo(out, ",", "[", "]") { text(it) }
            is JsonObject -> {
                out.append('{')
                element.keys.sortedWith(Scalar::bytes).forEachIndexed { index, key ->
                    if (index > 0) out.append(',')
                    quote(key, out)
                    out.append(':')
                    write(element.getValue(key), out)
                }
                out.append('}')
            }
        }
    }

    private fun quote(text: String, out: StringBuilder) {
        out.append('"')
        for (char in text) when (char) {
            '"' -> out.append("\\\"")
            '\\' -> out.append("\\\\")
            '/' -> out.append("\\/")
            '\n' -> out.append("\\n")
            '\r' -> out.append("\\r")
            '\t' -> out.append("\\t")
            '\b' -> out.append("\\b")
            '\u000C' -> out.append("\\f")
            else -> if (char < ' ') out.append("\\u%04x".format(char.code)) else out.append(char)
        }
        out.append('"')
    }

    // true, false and whole numbers as they are; 1.0 as 1, and an exponent as 1e+20 or 1e-07
    private fun number(content: String): String {
        if (content.none { it == '.' || it == 'e' || it == 'E' } || content == "true" || content == "false") return content
        val value = content.toDouble()
        if (value == 0.0) return if (1 / value < 0) "-0" else "0"
        val decimal = shortest(value)
        if (Math.abs(value) <= 9007199254740992.0 && Math.abs(value) >= 0.0001) return decimal.toPlainString()
        val digits = decimal.unscaledValue().abs().toString()
        val exponent = digits.length - 1 - decimal.scale()
        return (if (value < 0) "-" else "") + digits[0] + (if (digits.length > 1) "." + digits.substring(1) else "") +
            "e" + (if (exponent < 0) "-" else "+") + Math.abs(exponent).toString().padStart(2, '0')
    }

    // The fewest digits that read back as the same number, as Swift prints it. Java can print one more, depending on the phone's version
    private fun shortest(value: Double): BigDecimal {
        var best = BigDecimal(value.toString()).stripTrailingZeros()
        while (best.precision() > 1) {
            val shorter = BigDecimal(value).round(MathContext(best.precision() - 1, RoundingMode.HALF_EVEN)).stripTrailingZeros()
            if (shorter.toDouble() != value) break
            best = shorter
        }
        return best
    }

    // Checks the header before the body, so a newer schema or version is reported as that. Returns the stored version
    fun version(file: JsonElement, type: String, schema: Int, current: Int): Int {
        val header = file as? JsonObject ?: throw SnappyError.corrupted()
        if ((header["type"] as? JsonPrimitive)?.takeIf { it.isString }?.content != type) throw SnappyError.corrupted()
        val storedSchema = int(header["schema"]) ?: throw SnappyError.corrupted()
        if (storedSchema > schema) throw SnappyError.unsupportedSchema(storedSchema)
        val stored = int(header["version"]) ?: throw SnappyError.corrupted()
        if (stored > current) throw SnappyError.newerVersion(stored)
        return stored
    }

    private fun int(element: JsonElement?) = (element as? JsonPrimitive)?.takeIf { !it.isString }?.content?.toIntOrNull()

    fun file(type: String, schema: Int, version: Int, body: Pair<String, JsonElement>): ByteArray =
        text(JsonObject(mapOf("type" to JsonPrimitive(type), "schema" to JsonPrimitive(schema), "version" to JsonPrimitive(version), body))).toByteArray()
}

// The one place a stored object moves up through the model's steps, for files, values, the database and Supabase rows
internal object Migrator {

    // One adjacent step at a time; any error becomes migrationFailed with its text. A step may not change the id, which keys the object everywhere
    fun run(json: JsonObject, from: Int, model: Versioned, keepsId: Boolean = true): JsonObject {
        val moving = json.toMutableMap()
        try {
            for (version in from until model.version) model.migrate(moving, version)
        } catch (error: Exception) {
            throw SnappyError.migrationFailed(from, error.message ?: error.toString())
        }
        if (keepsId && json["id"] != null && Scalar.of(json["id"]).compareTo(Scalar.of(moving["id"])) != 0) {
            throw SnappyError.migrationFailed(from, "a migration step changed the id")
        }
        return JsonObject(moving)
    }

    // One object's JSON moved up to the current model and decoded
    fun <T : Storable> decode(element: JsonElement, from: Int, model: Model<T>): T {
        if (from >= model.version) return JsonFile.decode(model.codec, element) ?: throw SnappyError.corrupted()
        val json = element as? JsonObject ?: throw SnappyError.corrupted()
        return JsonFile.decode(model.codec, run(json, from, model)) ?: throw mismatch(from)
    }

    fun mismatch(stored: Int) = SnappyError.migrationFailed(stored, "the migrated data does not match the current model")
}
