package app.quranclipper.quran_clipper

import java.io.IOException
import org.junit.Assert.*
import org.junit.Test

class DocumentSetTest {
    private val old = Document("old", "Set", true)
    private val target = Document("new", "Set (provider)", true)
    private val root = mutableListOf(old)
    private val files = mutableListOf<Document>()
    private val removed = mutableListOf<String>()
    private var next = target
    private var canDelete = true
    private var unavailable = false
    private val docs = DocumentSet(
        list = { if (unavailable) throw IOException() else if (it == "root") root else files },
        create = { parent, name, _ ->
            if (parent == "root") assertEquals("Set (2)", name)
            val children = if (parent == "root") root else files
            if (next !in children) children.add(next)
            next.id
        },
        delete = { id ->
            removed.add(id)
            canDelete && (files.removeAll { it.id == id } || root.removeAll { it.id == id })
        },
    )

    @Test fun requiresListing() {
        unavailable = true
        assertThrows(IOException::class.java) { docs.start("root", "Set", "dir") }
        assertEquals(listOf(old), root)
    }

    @Test fun rejectsExistingFolder() {
        next = old
        assertThrows(IOException::class.java) { docs.start("root", "Set", "dir") }
        docs.rollback()
        assertTrue(removed.isEmpty())
    }

    @Test fun rejectsExistingFile() {
        docs.start("root", "Set", "dir")
        next = Document("foreign", "other", false)
        files.add(next)
        assertThrows(IOException::class.java) { docs.file("one", "audio") }
        docs.rollback()
        assertTrue(removed.isEmpty())
    }

    @Test fun reportsActualNamesAndFailedDeletes() {
        assertEquals(target.name, docs.start("root", "Set", "dir").name)
        next = Document("file", "renamed", false)
        docs.file("one", "audio")
        canDelete = false
        assertEquals(mapOf("folder" to target.name, "files" to listOf("renamed")), docs.rollback())
        assertEquals(listOf("file"), removed)
    }

    @Test fun removesOwnFilesAndEmptyFolder() {
        docs.start("root", "Set", "dir")
        next = Document("file", "one", false)
        docs.file("one", "audio")
        assertNull(docs.rollback())
        assertEquals(listOf("file", "new"), removed)
    }
}
