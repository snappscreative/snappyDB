package com.snapps.snappydb

import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.collectLatest
import kotlinx.coroutines.flow.produceIn
import kotlinx.coroutines.launch

/**
 * A [Service]'s objects, kept current for a list to show, usually in a ViewModel: `val notes = LiveCollection(service, viewModelScope)`.
 * Collect [state] in a view, or `collectAsStateWithLifecycle()` in Compose. It ends with its scope.
 * It works the same for a JSON file, a database and Supabase. Give a big collection a query with a limit.
 */
class LiveCollection<T : Storable>(private val service: ServiceProtocol<T>, scope: CoroutineScope, query: Query? = null) {

    /**
     * @property items the objects now, in the query's order; empty until the first read
     * @property isLoaded false until the first read finishes, to tell "still loading" from "empty"
     * @property error why the data couldn't be read; null again after the next successful read, such as after `reset()`
     */
    data class State<T>(val items: List<T> = emptyList(), val isLoaded: Boolean = false, val error: Throwable? = null)

    // A new one for every show(), so showing the same query reads it again
    private class Shown(val query: Query?)

    private val shown = MutableStateFlow(Shown(query))
    private val mutable = MutableStateFlow(State<T>())

    val state: StateFlow<State<T>> = mutable.asStateFlow()
    val items: List<T> get() = state.value.items

    /** What is shown; null shows everything. Change it with [show]. */
    val query: Query? get() = shown.value.query

    init {
        // collectLatest waits until the old query has stopped, so its last result never lands over the new one's
        scope.launch { shown.collectLatest { follow(it.query) } }
    }

    /** Shows another query's results, for searching, sorting, or a higher limit to load the next page. The current items stay until the new ones are read. */
    fun show(query: Query?) { shown.value = Shown(query) }

    private suspend fun follow(query: Query?) = try {
        coroutineScope {
            // The stream opens first, so no change is missed. It stays silent when a read fails, so the read is what reports why
            val changes = service.changes(query).produceIn(this)
            try {
                receive(if (query == null) service.fetchAll() else service.fetch(query))
            } catch (error: CancellationException) {
                throw error
            } catch (error: Exception) {
                report(error)
            }
            for (items in changes) receive(items)
        }
    } catch (error: CancellationException) {
        throw error
    } catch (error: Exception) {
        report(error)
    }

    private fun receive(items: List<T>) { mutable.value = State(items, isLoaded = true) }
    private fun report(error: Exception) { mutable.value = mutable.value.copy(error = error) }
}
