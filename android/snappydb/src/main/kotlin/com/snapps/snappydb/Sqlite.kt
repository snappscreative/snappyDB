package com.snapps.snappydb

import androidx.sqlite.SQLiteStatement
import androidx.sqlite.driver.bundled.BundledSQLiteDriver
import java.io.File

// The few SQLite calls SnappyDB makes
internal interface SqliteDriver {
    fun open(path: String): Connection

    interface Connection : AutoCloseable { fun prepare(sql: String): Statement }
    interface Statement : AutoCloseable {
        // From 1, as SQLite counts them
        fun bind(index: Int, value: Scalar)
        fun step(): Boolean
        fun reset()
        // From 0
        fun text(column: Int): String
        fun long(column: Int): Long
        fun isNull(column: Int): Boolean
    }
    class Failure(val code: Int, message: String?, cause: Throwable? = null) : Exception(message, cause)
}

// SQLite shipped with the app. Android's own is as old as the phone: JSON functions, upserts and VACUUM INTO are missing on many
internal object BundledSqlite : SqliteDriver {
    private val driver by lazy { BundledSQLiteDriver() }

    override fun open(path: String) = translating {
        val connection = driver.open(path)
        object : SqliteDriver.Connection {
            override fun prepare(sql: String) = translating { Prepared(connection.prepare(sql)) }
            override fun close() = translating { connection.close() }
        }
    }

    private class Prepared(private val statement: SQLiteStatement) : SqliteDriver.Statement {
        override fun bind(index: Int, value: Scalar) = translating {
            when (value) {
                Scalar.Null -> statement.bindNull(index)
                is Scalar.Integer -> statement.bindLong(index, value.value)
                is Scalar.Real -> statement.bindDouble(index, value.value)
                is Scalar.Text -> statement.bindText(index, value.value)
            }
        }
        override fun step() = translating { statement.step() }
        override fun reset() { translating { statement.reset(); statement.clearBindings() } }
        override fun text(column: Int) = statement.getText(column)
        override fun long(column: Int) = statement.getLong(column)
        override fun isNull(column: Int) = statement.isNull(column)
        override fun close() = statement.close()
    }

    // The driver puts SQLite's code in the text only: "Error code: 26, message: file is not a database". Its exception isn't named here:
    // it's another class on Android than on the JVM this file is compiled for, and the app would crash looking for it
    private val code = Regex("Error code: (\\d+)")
    private inline fun <R> translating(body: () -> R): R = try { body() } catch (error: RuntimeException) {
        val number = code.find(error.message.orEmpty())?.groupValues?.get(1)?.toInt() ?: throw error
        throw SqliteDriver.Failure(number, error.message, error)
    }
}

// One connection; not locked itself, its owner calls it one operation at a time
internal class SqliteDatabase(path: String, driver: SqliteDriver) : AutoCloseable {
    private val connection = translating { driver.open(path) }

    // WAL keeps reads from waiting on a write, and a busy file is retried for 5 seconds
    init {
        try {
            run("PRAGMA busy_timeout = 5000")
            run("PRAGMA journal_mode = WAL")
        } catch (error: Exception) {
            connection.close()
            throw error
        }
    }

    // Prepared once, then run many times, for writes in a loop
    fun prepare(sql: String) = Statement(translating { connection.prepare(sql) })

    // Runs a statement once, calling row for each result
    fun run(sql: String, vararg values: Scalar, row: (SqliteDriver.Statement) -> Unit = {}) = prepare(sql).use { it.run(*values, row = row) }

    // Commits only when the body succeeds
    inline fun <R> transaction(body: () -> R): R {
        run("BEGIN IMMEDIATE")
        try {
            return body().also { run("COMMIT") }
        } catch (error: Throwable) {
            try { run("ROLLBACK") } catch (_: Exception) {}
            throw error
        }
    }

    // SQLite's own check of the file's structure
    fun quickCheck() {
        val results = mutableListOf<String>()
        run("PRAGMA quick_check") { results += it.text(0) }
        if (results != listOf("ok")) throw SnappyError.corrupted()
    }

    // Moves every page from the WAL into the main file, so the file alone holds the data
    fun checkpoint() = run("PRAGMA wal_checkpoint(TRUNCATE)")

    override fun close() = translating { connection.close() }

    class Statement(private val statement: SqliteDriver.Statement) : AutoCloseable {
        // Binds the values, steps through every row, and resets for the next run
        fun run(vararg values: Scalar, row: (SqliteDriver.Statement) -> Unit = {}) = translating {
            try {
                values.forEachIndexed { index, value -> statement.bind(index + 1, value) }
                while (statement.step()) row(statement)
            } finally {
                statement.reset()
            }
        }
        override fun close() = statement.close()
    }

    companion object {
        private const val CORRUPT = 11
        private const val NOT_A_DATABASE = 26

        // A file that isn't a database is corrupted
        private inline fun <R> translating(body: () -> R): R = try { body() } catch (error: SqliteDriver.Failure) {
            val primary = error.code and 0xff
            throw when {
                primary == CORRUPT || primary == NOT_A_DATABASE -> SnappyError.corrupted(error)
                SnappyPlatform.isLocked() -> SnappyError.of(SnappyError.Kind.DEVICE_LOCKED, error)
                else -> SnappyError.database(primary, error.message)
            }
        }
    }
}

internal fun File.suffixed(suffix: String) = File(path + suffix)
