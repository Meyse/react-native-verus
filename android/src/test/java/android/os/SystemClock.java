package android.os;

/** Valu: test stand-in for the monotonic clock; the test sets the time. */
public final class SystemClock {
    private SystemClock() {}

    public static volatile long now = 1_000_000L;
    /** The thread of the first reading since the test set this to null. */
    public static volatile Thread firstReader = null;

    public static synchronized long elapsedRealtime() {
        if (firstReader == null) firstReader = Thread.currentThread();
        return now;
    }
}
