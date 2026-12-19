package com.sutekihost.bookheaven

import android.content.ContentProvider
import android.content.ContentValues
import android.database.Cursor
import android.net.Uri
import android.os.ParcelFileDescriptor
import org.json.JSONObject
import java.io.File
import java.io.FileNotFoundException

/**
 * Book covers for Android Auto. The car's media browser runs in another app and
 * cannot open files in the library, so covers are handed out as
 * content://<applicationId>.covers/c?p=<absolute path>.
 *
 * Read-only, and only cover images inside the library folder: a file named
 * cover.<image ext> (the book folders) or a PNG in covers/thumbs (the thumbnail
 * cache). The provider is exported and the app can read all of shared storage,
 * so without the folder check any app could read any cover.jpg. Anything else is
 * "not found", so the provider cannot be used to read other library files.
 */
class CoverProvider : ContentProvider() {

    override fun onCreate() = true

    override fun openFile(uri: Uri, mode: String): ParcelFileDescriptor {
        if (mode != "r") throw SecurityException("Covers are read-only")
        val path = uri.getQueryParameter("p") ?: throw FileNotFoundException()
        val f = File(path).canonicalFile
        if (!f.isFile || !isCover(f) || !inLibrary(f)) throw FileNotFoundException()
        return ParcelFileDescriptor.open(f, ParcelFileDescriptor.MODE_READ_ONLY)
    }

    /** pointer.json is written by LibraryPointer (lib/core/settings.dart). */
    private fun inLibrary(f: File): Boolean = try {
        val root = JSONObject(File(context!!.filesDir, "pointer.json").readText()).getString("libraryPath")
        f.path.startsWith(File(root).canonicalPath + File.separator)
    } catch (e: Exception) {
        false
    }

    private fun isCover(f: File): Boolean {
        val name = f.name.lowercase()
        if (COVER_NAME.matches(name)) return true
        val dir = f.parentFile ?: return false
        return name.endsWith(".png") && dir.name == "thumbs" && dir.parentFile?.name == "covers"
    }

    override fun getType(uri: Uri): String {
        val p = uri.getQueryParameter("p")?.lowercase() ?: return "image/*"
        return when {
            p.endsWith(".png") -> "image/png"
            p.endsWith(".webp") -> "image/webp"
            p.endsWith(".gif") -> "image/gif"
            else -> "image/jpeg"
        }
    }

    override fun query(uri: Uri, projection: Array<out String>?, selection: String?, selectionArgs: Array<out String>?, sortOrder: String?): Cursor? = null
    override fun insert(uri: Uri, values: ContentValues?): Uri? = null
    override fun delete(uri: Uri, selection: String?, selectionArgs: Array<out String>?) = 0
    override fun update(uri: Uri, values: ContentValues?, selection: String?, selectionArgs: Array<out String>?) = 0

    private companion object {
        val COVER_NAME = Regex("""cover(\.[0-9a-z]+)?\.(jpe?g|png|webp|gif)""")
    }
}
