package app.quranclipper.quran_clipper

import android.content.Context
import java.io.File
import java.io.IOException

/**
 * The app's private storage, where every file the native side may be asked
 * to read or write has to be.
 */
object AppStorage {
    /**
     * Files, the Flutter documents folder (`app_flutter`, where projects and
     * their exports live), cache and no-backup files.
     */
    fun roots(app: Context): List<File> = listOf(
        app.filesDir,
        app.getDir("flutter", Context.MODE_PRIVATE),
        app.cacheDir,
        app.noBackupFilesDir,
    )

    /**
     * [path] made canonical if it lies strictly inside one of [roots], else
     * null. Symbolic links and `..` are resolved first, so neither can lead
     * outside.
     */
    fun inside(app: Context, path: String?): File? {
        if (path.isNullOrBlank() || path.indexOf('\u0000') >= 0) return null
        val file = try {
            File(path).canonicalFile
        } catch (e: IOException) {
            return null
        }
        for (root in roots(app)) {
            val prefix = try {
                root.canonicalPath + File.separator
            } catch (e: IOException) {
                continue
            }
            if (file.path.startsWith(prefix)) return file
        }
        return null
    }
}
