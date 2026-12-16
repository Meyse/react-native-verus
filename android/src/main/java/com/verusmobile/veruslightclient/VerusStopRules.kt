package com.verusmobile.veruslightclient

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
}
