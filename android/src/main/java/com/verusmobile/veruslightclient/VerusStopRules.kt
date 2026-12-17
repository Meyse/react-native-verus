package com.verusmobile.veruslightclient

import kotlinx.coroutines.Job
import kotlinx.coroutines.withTimeoutOrNull

/**
 * Valu: the pure decision of the bridge's `stop` for one alias, taken under the alias mutex (so every
 * earlier initialize of that alias has registered its wallet or failed). No Android types here.
 */
object VerusStopRules {
    enum class StopAction {
        /** Native holds no wallet of this alias and nothing of it still runs: resolve, change nothing. */
        NOTHING_OPEN,

        /** Close the wallet and join its processing (a join timeout stays STOP_ERROR, the entry stays). */
        CLOSE_AND_JOIN,
    }

    /**
     * [entryPresent]: the alias has a wallet entry. [retainedJobDraining]: a sync job of this alias kept
     * after an earlier stop timed out has not ended yet.
     */
    fun stopAction(entryPresent: Boolean, retainedJobDraining: Boolean): StopAction =
        if (!entryPresent && !retainedJobDraining) StopAction.NOTHING_OPEN else StopAction.CLOSE_AND_JOIN

    /**
     * Closes a wallet ([close]: the SDK's closeFlow, which ends after the shutdown job, when the synchronizer
     * scope is cancelled) and joins [processing] (that scope's job); both together at most [timeoutMs].
     * False: still running (the caller rejects and keeps the entry). D1: no wait for the STOPPED status;
     * SdkSynchronizer can write SYNCED after STOPPED (onScanComplete swallows the cancellation in
     * refreshUtxos), and a wait for STOPPED then never ended.
     */
    suspend fun closeAndJoin(close: suspend () -> Unit, processing: Job?, timeoutMs: Long): Boolean =
        withTimeoutOrNull(timeoutMs) {
            close()
            processing?.join()
            true
        } ?: false
}
