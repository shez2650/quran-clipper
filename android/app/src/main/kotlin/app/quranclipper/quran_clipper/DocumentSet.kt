package app.quranclipper.quran_clipper

import java.io.IOException
import java.util.Locale

internal data class Document(val id: String, val name: String, val directory: Boolean)

/** Document IDs belong to one provider. Only verified new children are ours to remove. */
internal class DocumentSet(
    private val list: (String) -> List<Document>,
    private val create: (String, String, String) -> String,
    private val delete: (String) -> Boolean,
) {
    private var folder: Document? = null
    private val made = mutableListOf<Document>()
    private val seen = mutableSetOf<String>()
    private var uncertain: String? = null

    fun start(parent: String, requested: String, mime: String): Document {
        seen.add(parent)
        val before = list(parent)
        val taken = before.mapTo(HashSet()) { it.name.lowercase(Locale.ROOT) }
        val name = generateSequence(1) { it + 1 }.map { if (it == 1) requested else "$requested ($it)" }
            .first { it.lowercase(Locale.ROOT) !in taken }
        return add(parent, before, name, mime, true).also { folder = it }
    }

    fun file(name: String, mime: String): Document {
        val parent = checkNotNull(folder).id
        val before = list(parent)
        if (before.any { it.name.equals(name, ignoreCase = true) }) throw IOException("File already exists: $name")
        return add(parent, before, name, mime, false).also { made.add(it) }
    }

    private fun add(parent: String, before: List<Document>, name: String, mime: String, directory: Boolean): Document {
        before.forEach { seen.add(it.id) }
        uncertain = name
        val id = create(parent, name, mime)
        if (!seen.add(id)) {
            uncertain = null
            throw IOException("Storage reused an existing document")
        }
        val child = list(parent).singleOrNull { it.id == id && it.directory == directory }
            ?: throw IOException("Could not verify $name")
        if (directory && list(id).isNotEmpty()) throw IOException("Storage returned a non-empty folder")
        uncertain = null
        return child
    }

    /** A failed or unverified creation can leave a document we must not delete. */
    fun rollback(): Map<String, Any>? {
        val target = folder ?: return uncertain?.let { mapOf("folder" to it, "files" to emptyList<String>()) }
        val current = runCatching { list(target.id) }.getOrNull()
        val left = made.filter { doc ->
            current == null || (current.any { it.id == doc.id } &&
                (doc !in current || !runCatching { delete(doc.id) }.getOrDefault(false)))
        }.map { it.name }.toMutableList()
        if (left.isEmpty() && runCatching { list(target.id).isEmpty() && delete(target.id) }.getOrDefault(false)) return null
        uncertain?.let { left.add(it) }
        return mapOf("folder" to target.name, "files" to left)
    }
}
