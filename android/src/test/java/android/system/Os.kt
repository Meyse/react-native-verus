@file:Suppress("PropertyName")

package android.system

import java.io.File

// Valu: test stand-ins for the file check of VerusBirthday (local unit tests run without Android). In
// Kotlin: the SDK's android.system belongs to a Java module, so javac refuses a second one.

class ErrnoException(functionName: String, @JvmField val errno: Int) : Exception(functionName)

class StructStat(@JvmField val st_size: Long)

object OsConstants {
    @JvmField
    val ENOENT: Int = 2
}

object Os {
    @JvmStatic
    fun stat(path: String): StructStat {
        val file = File(path)
        if (!file.exists()) throw ErrnoException("stat", OsConstants.ENOENT)
        return StructStat(file.length())
    }
}
