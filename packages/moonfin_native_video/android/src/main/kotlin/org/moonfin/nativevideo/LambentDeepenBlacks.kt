package org.moonfin.nativevideo

import android.opengl.GLES11Ext
import android.opengl.GLES30
import java.nio.ByteBuffer
import java.nio.ByteOrder
import java.nio.FloatBuffer

/**
 * Deepen blacks' black floor, as Lambent Server follows it (live-enhancer's upscaler.cpp `follow_floor`, the Apple players'
 * LambentDeepenBlacks.swift, the same constants): each picture's 1st percentile of luma, followed over 8 s so the picture never pumps
 * between scenes. [lift] is how far black is bent down so that the floor lands near black; 0 for a title with real blacks.
 */
internal class LambentBlackFloor {
    /** Normalised luma; negative: none yet. */
    var floor = -1f
        private set
    var lift = 0f
        private set
    private var floorTime = 0.0

    /** A picture's luma counted in [BINS] bins of 1/1024 (the last holds the rest), at `time` seconds. */
    fun follow(bins: IntArray, time: Double) {
        val total = bins.sum()
        if (total == 0) return
        val want = (total + 99) / 100
        var sum = 0
        var bin = 0
        while (bin < BINS - 1) {
            sum += bins[bin]
            if (sum >= want) break
            bin++
        }
        val p1 = (bin + 0.5f) / 1024f
        if (bin >= BINS - 1 || p1 >= NO_SHADOWS) return
        if (floor < 0) {
            floor = p1
        } else {
            val dt = (time - floorTime).coerceIn(0.0, 1.0)
            floor += (p1 - floor) * minOf(1.0, dt / FLOOR_SECONDS).toFloat()
        }
        floorTime = time
        // The floor (at most FLOOR_MOST) lands at BLACK_LANDS: lift (1 - floor / KNEE)^2 = floor - BLACK_LANDS.
        val f = minOf(floor, FLOOR_MOST)
        val t = 1 - f / KNEE
        lift = if (f > BLACK_LANDS) (f - BLACK_LANDS) / (t * t) else 0f
    }

    companion object {
        const val BINS = 256
        /** Luma above this is untouched. */
        const val KNEE = 0.5f
        /** A picture whose 1st percentile is above this has no dark parts to judge the black by: the floor is held. */
        private const val NO_SHADOWS = 0.15f
        private const val FLOOR_SECONDS = 8.0
        private const val FLOOR_MOST = 0.12f
        private const val BLACK_LANDS = 0.016f
    }
}

/**
 * Deepen blacks for the picture Auto HDR makes here ([LambentAutoHdrRenderer]): a title whose black is dark grey gets its black back before
 * the tables see it, as in the PC's picture; lifted as it is, the grey becomes a veil. [measure] draws a 256 x 144 grid of the decoded
 * picture's middle 60 % and reads it back without waiting (a picture or two late, against a floor followed over 8 s); [BEND] is the bend
 * itself, for the pass that copies the picture. Needs a current GLES 3 context.
 */
internal class LambentDeepenBlacks {
    val black = LambentBlackFloor()
    private val program = LambentAutoHdrBank.program(LambentAutoHdrBank.VS, GRID_FS)
    private val texture = LambentUpscaleEffect.newTexture(GLES30.GL_NEAREST)
    private val framebuffer: Int
    private val buffers = IntArray(RING)
    private val fences = LongArray(RING)
    private val times = DoubleArray(RING)
    /** The grid's shader did not build here: the picture is left as it is. */
    private val usable = IntArray(1).also { GLES30.glGetProgramiv(program, GLES30.GL_LINK_STATUS, it, 0) }[0] != 0
    private var next = 0
    private var oldest = 0
    private var first = true
    private val pixels = ByteArray(GRID_W * GRID_H * 4)
    private val bins = IntArray(LambentBlackFloor.BINS)

    init {
        GLES30.glTexStorage2D(GLES30.GL_TEXTURE_2D, 1, GLES30.GL_RGBA8, GRID_W, GRID_H)
        framebuffer = IntArray(1).also { GLES30.glGenFramebuffers(1, it, 0) }[0]
        GLES30.glBindFramebuffer(GLES30.GL_FRAMEBUFFER, framebuffer)
        GLES30.glFramebufferTexture2D(GLES30.GL_FRAMEBUFFER, GLES30.GL_COLOR_ATTACHMENT0, GLES30.GL_TEXTURE_2D, texture, 0)
        GLES30.glGenBuffers(RING, buffers, 0)
        for (b in buffers) {
            GLES30.glBindBuffer(GLES30.GL_PIXEL_PACK_BUFFER, b)
            GLES30.glBufferData(GLES30.GL_PIXEL_PACK_BUFFER, pixels.size, null, GLES30.GL_STREAM_READ)
        }
        GLES30.glBindBuffer(GLES30.GL_PIXEL_PACK_BUFFER, 0)
        GLES30.glBindFramebuffer(GLES30.GL_FRAMEBUFFER, 0)
    }

    /**
     * Looks at the decoder's `w` x `h` picture in the external texture `oes` (its transform `st`), shown at `timeNs`; `quad` is the
     * renderer's. Only a title's first picture is waited for, so it is already right when it shows.
     */
    fun measure(oes: Int, st: FloatArray, quad: FloatBuffer, w: Int, h: Int, timeNs: Long) {
        if (!usable) return
        read(0)
        if (fences[next] != 0L) return
        GLES30.glBindFramebuffer(GLES30.GL_FRAMEBUFFER, framebuffer)
        GLES30.glViewport(0, 0, GRID_W, GRID_H)
        GLES30.glUseProgram(program)
        GLES30.glActiveTexture(GLES30.GL_TEXTURE0)
        GLES30.glBindTexture(GLES11Ext.GL_TEXTURE_EXTERNAL_OES, oes)
        GLES30.glUniform1i(GLES30.glGetUniformLocation(program, "tex"), 0)
        GLES30.glUniformMatrix4fv(GLES30.glGetUniformLocation(program, "st"), 1, false, st, 0)
        GLES30.glUniform2f(GLES30.glGetUniformLocation(program, "size"), w.toFloat(), h.toFloat())
        val pos = GLES30.glGetAttribLocation(program, "pos")
        GLES30.glEnableVertexAttribArray(pos)
        GLES30.glVertexAttribPointer(pos, 2, GLES30.GL_FLOAT, false, 0, quad)
        GLES30.glDrawArrays(GLES30.GL_TRIANGLE_STRIP, 0, 4)
        GLES30.glBindBuffer(GLES30.GL_PIXEL_PACK_BUFFER, buffers[next])
        GLES30.glReadPixels(0, 0, GRID_W, GRID_H, GLES30.GL_RGBA, GLES30.GL_UNSIGNED_BYTE, 0)
        GLES30.glBindBuffer(GLES30.GL_PIXEL_PACK_BUFFER, 0)
        fences[next] = GLES30.glFenceSync(GLES30.GL_SYNC_GPU_COMMANDS_COMPLETE, 0)
        times[next] = timeNs / 1e9
        next = (next + 1) % RING
        if (first) {
            first = false
            read(FIRST_WAIT_NS)
        }
    }

    /** The grids the GPU has finished, oldest first, into the floor; waits at most `waitNs` for each. */
    private fun read(waitNs: Long) {
        while (fences[oldest] != 0L) {
            val state = GLES30.glClientWaitSync(fences[oldest], GLES30.GL_SYNC_FLUSH_COMMANDS_BIT, waitNs)
            if (state == GLES30.GL_TIMEOUT_EXPIRED) return
            GLES30.glDeleteSync(fences[oldest])
            fences[oldest] = 0
            GLES30.glBindBuffer(GLES30.GL_PIXEL_PACK_BUFFER, buffers[oldest])
            val mapped = GLES30.glMapBufferRange(GLES30.GL_PIXEL_PACK_BUFFER, 0, pixels.size, GLES30.GL_MAP_READ_BIT) as? ByteBuffer
            if (mapped != null) {
                mapped.order(ByteOrder.nativeOrder()).get(pixels)
                GLES30.glUnmapBuffer(GLES30.GL_PIXEL_PACK_BUFFER)
                bins.fill(0)
                for (i in 0 until GRID_W * GRID_H) {
                    // 16 bits of luma in two bytes ([GRID_FS]) to 1/1024 bins.
                    val y = (pixels[i * 4].toInt() and 0xff shl 8) or (pixels[i * 4 + 1].toInt() and 0xff)
                    bins[minOf((y * 1024L / 65535).toInt(), LambentBlackFloor.BINS - 1)]++
                }
                black.follow(bins, times[oldest])
            }
            GLES30.glBindBuffer(GLES30.GL_PIXEL_PACK_BUFFER, 0)
            oldest = (oldest + 1) % RING
        }
    }

    fun release() {
        for (i in fences.indices) if (fences[i] != 0L) { GLES30.glDeleteSync(fences[i]); fences[i] = 0 }
        GLES30.glDeleteBuffers(RING, buffers, 0)
        GLES30.glDeleteFramebuffers(1, intArrayOf(framebuffer), 0)
        GLES30.glDeleteTextures(1, intArrayOf(texture), 0)
        GLES30.glDeleteProgram(program)
    }

    companion object {
        private const val GRID_W = 256
        private const val GRID_H = 144
        private const val RING = 4
        private const val FIRST_WAIT_NS = 100_000_000L

        /** R'G'B' with its luma bent below the knee and scaled with it, so hue and saturation stay; `shadows`: the bend at black, the knee. */
        const val BEND = "uniform vec2 shadows;\n" +
            "vec3 deepened(vec3 rgb) { if (shadows.x <= 0.0) return rgb;\n" +
            "  float y = dot(rgb, vec3(0.2126, 0.7152, 0.0722)), t = clamp(1.0 - y / shadows.y, 0.0, 1.0);\n" +
            "  return rgb * (y > 1e-4 ? clamp((y - shadows.x * t * t) / y, 0.0, 1.0) : 0.0); }\n"

        /** The picture's own pixels at the grid's points over its middle 60 %, their luma in 16 bits over red and green. */
        private const val GRID_FS = "#version 300 es\n#extension GL_OES_EGL_image_external_essl3 : require\nprecision highp float;\n" +
            "uniform samplerExternalOES tex; uniform highp mat4 st; uniform vec2 size; out vec4 color;\n" +
            "void main() { vec2 n = floor(gl_FragCoord.xy), at = (floor(size * 0.2 + n * size * 0.6 / vec2($GRID_W.0, $GRID_H.0)) + 0.5) / size;\n" +
            "  vec3 rgb = clamp(texture(tex, (st * vec4(at.x, 1.0 - at.y, 0.0, 1.0)).xy).rgb, 0.0, 1.0);\n" +
            "  float y = floor(dot(rgb, vec3(0.2126, 0.7152, 0.0722)) * 65535.0 + 0.5), high = floor(y / 256.0);\n" +
            "  color = vec4(high / 255.0, (y - high * 256.0) / 255.0, 0.0, 1.0); }\n"
    }
}
