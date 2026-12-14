package xyz.depollsoft.monkeyssh

import java.io.File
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
    fun resolveSafMimeTypeUsesConcreteMimeForKnownExtensions() {
        val lookup: (String) -> String? = { ext ->
            when (ext) {
                "pdf" -> "application/pdf"
                "txt" -> "text/plain"
                else -> null
            }
        }
        assertEquals("application/pdf", resolveSafMimeType("report.PDF", lookup))
        assertEquals("text/csv", resolveSafMimeType("data.csv", lookup))
        assertEquals("*/*", resolveSafMimeType("config.yaml", lookup))
        assertEquals("*/*", resolveSafMimeType("Makefile", lookup))
        assertEquals("*/*", resolveSafMimeType(".gitignore", lookup))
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
