package xyz.depollsoft.monkeyssh

import java.io.File
import java.io.IOException
import java.nio.file.Files
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class SafFileExportTest {
    @Test
    fun sanitizeSafFileNameReplacesUnsafeCharactersAndTrailingDots() {
        assertEquals("a_b_c", sanitizeSafFileName("a/b:c"))
        assertEquals("notes", sanitizeSafFileName("notes...  "))
        assertEquals("file", sanitizeSafFileName(".."))
        assertEquals("file", sanitizeSafFileName("   "))
    }

    @Test
    fun chooseUniqueSafFileNameAvoidsCaseInsensitiveCollisions() {
        val taken = setOf("readme.md", "readme (2).md")
        assertEquals(
            "README (3).md",
            chooseUniqueSafFileName("README.md", taken),
        )
    }

    @Test
    fun chooseUniqueSafFileNameKeepsDotfilesAsStem() {
        val taken = setOf(".env")
        assertEquals(".env (2)", chooseUniqueSafFileName(".env", taken))
    }

    @Test
    fun chooseUniqueSafFileNameReturnsOriginalWhenFree() {
        assertEquals("report.pdf", chooseUniqueSafFileName("report.pdf", setOf("other.pdf")))
    }

    @Test
    fun resolveSafMimeTypeUsesConcreteMimeTypesOnly() {
        val lookup: (String) -> String? = { ext ->
            when (ext) {
                "pdf" -> "application/pdf"
                "txt" -> "text/plain"
                else -> null
            }
        }
        assertEquals("application/pdf", resolveSafMimeType("report.PDF", lookup))
        assertEquals("text/csv", resolveSafMimeType("data.csv", lookup))
        assertEquals(DEFAULT_SAF_MIME_TYPE, resolveSafMimeType("config.yaml", lookup))
        assertEquals(DEFAULT_SAF_MIME_TYPE, resolveSafMimeType("Makefile", lookup))
        assertEquals(DEFAULT_SAF_MIME_TYPE, resolveSafMimeType(".gitignore", lookup))
    }

    @Test
    fun runSafBatchExportReportsPartialFailuresAndContinues() {
        val taken = mutableSetOf("existing.txt")
        val exported = mutableListOf<Pair<String, String>>()
        val outcomes =
            runSafBatchExport(
                items = listOf("a.txt", "b.yaml", "c.txt"),
                fileNameOf = { it },
                takenNames = taken,
                lookupMimeTypeForExtension = { ext -> if (ext == "txt") "text/plain" else null },
            ) { item, targetName, mimeType ->
                if (item == "b.yaml") {
                    throw IOException("disk full")
                }
                exported.add(targetName to mimeType)
            }

        assertEquals(
            listOf(
                SafFileExportOutcome(saved = true),
                SafFileExportOutcome(saved = false, errorCode = "write_failed"),
                SafFileExportOutcome(saved = true),
            ),
            outcomes,
        )
        assertEquals(listOf("a.txt" to "text/plain", "c.txt" to "text/plain"), exported)
        assertTrue("a.txt" in taken)
        assertFalse("b.yaml" in taken)
        assertTrue("c.txt" in taken)
    }

    @Test
    fun runSafBatchExportStopsAfterPermissionDeniedPreservingEarlierSaves() {
        val taken = mutableSetOf<String>()
        var attempts = 0
        val outcomes =
            runSafBatchExport(
                items = listOf("first.txt", "second.txt", "third.txt"),
                fileNameOf = { it },
                takenNames = taken,
                lookupMimeTypeForExtension = { "text/plain" },
            ) { item, _, _ ->
                attempts++
                if (item == "second.txt") {
                    throw SecurityException("tree grant revoked")
                }
            }

        assertEquals(2, attempts)
        assertEquals(
            listOf(
                SafFileExportOutcome(saved = true),
                SafFileExportOutcome(saved = false, errorCode = "permission_denied"),
                SafFileExportOutcome(saved = false, errorCode = "permission_denied"),
            ),
            outcomes,
        )
    }

    @Test
    fun isFileWithinRootRejectsTraversalAndPrefixSiblings() {
        val tempRoot = Files.createTempDirectory("saf-export-root-test").toFile()
        try {
            val cache = File(tempRoot, "cache").apply { mkdirs() }
            val sibling = File(tempRoot, "cache-other").apply { mkdirs() }
            val inside = File(cache, "staged/a.txt").apply {
                parentFile?.mkdirs()
                writeText("ok")
            }
            val outsideSibling = File(sibling, "secret.txt").apply { writeText("no") }
            val traversal = File(cache, "../cache-other/secret.txt")

            assertTrue(isFileWithinRoot(inside, cache))
            assertFalse(isFileWithinRoot(outsideSibling, cache))
            assertFalse(isFileWithinRoot(traversal, cache))
            assertFalse(isFileWithinRoot(cache, cache))
        } finally {
            tempRoot.deleteRecursively()
        }
    }
}
