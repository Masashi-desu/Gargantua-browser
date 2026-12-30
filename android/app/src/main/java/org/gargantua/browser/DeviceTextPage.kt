package org.gargantua.browser

import java.io.File
import java.io.IOException
import java.io.InputStream
import java.io.RandomAccessFile

/** Byte offsets refer to one immutable, versioned download. Page navigation never
 * has to scan from the start, even for a file larger than 4 GiB. */
internal class DeviceTextPage private constructor(
    val index: Long, val count: Long, private val source: File,
    private val start: Long, private val end: Long, private val size: Long
) {
    companion object {
        const val WIDTH = 64 * 1024

        fun read(source: File, index: Long): LocalContent.Text? {
            val size = source.length()
            if (size == 0L || index < 0) return null
            val count = (size - 1) / WIDTH + 1
            if (index >= count) return null
            val start = index * WIDTH
            val end = start + minOf(WIDTH.toLong(), size - start)
            val base = maxOf(0, start - 3)
            val data = ByteArray((end - base).toInt() + if (end < size) 1 else 0)
            RandomAccessFile(source, "r").use {
                it.seek(base)
                it.readFully(data)
            }

            // Adjacent pages agree on the same boundary for UTF-8 and CRLF.
            fun boundary(position: Long): Int? {
                var i = (position - base).toInt()
                if (position == 0L || position == size) return i
                while (data[i].toInt() and 0xc0 == 0x80) {
                    if (i == 0 || position - base - i >= 3) return null
                    i--
                }
                if (i > 0 && data[i].toInt() == 10 && data[i - 1].toInt() == 13) i--
                return i
            }

            val lower = boundary(start) ?: return null
            val upper = boundary(end) ?: return null
            val value = runCatching { data.decodeToString(lower, upper, throwOnInvalidSequence = true) }.getOrNull()
                ?: return null
            if ('\u0000' in value || index == 0L && value.startsWith("%PDF-")) return null
            return LocalContent.Text(value, DeviceTextPage(index, count, source, base + lower, base + upper, size))
        }
    }

    /** Splice the edit into the outgoing stream without copying the whole document. */
    inner class Edited(private val bytes: ByteArray) : InputStream() {
        val length = Math.addExact(size - (end - start), bytes.size.toLong())
        private val input = RandomAccessFile(source, "r")
        private var offset = 0L

        override fun read(buffer: ByteArray, off: Int, len: Int): Int {
            if (len == 0) return 0
            if (offset == length) return -1
            val afterEdit = start + bytes.size
            val n = if (offset >= start && offset < afterEdit) {
                val pos = (offset - start).toInt()
                val n = minOf(len, bytes.size - pos)
                bytes.copyInto(buffer, off, pos, pos + n)
                n
            } else {
                if (offset == afterEdit) input.seek(end)
                val limit = if (offset < start) start else length
                input.read(buffer, off, minOf(len.toLong(), limit - offset).toInt())
                    .also { if (it < 0) throw IOException("Incomplete preview") }
            }
            offset += n
            return n
        }

        override fun read(): Int {
            val b = ByteArray(1)
            return if (read(b, 0, 1) < 0) -1 else b[0].toInt() and 0xff
        }

        override fun close() = input.close()
    }
}
