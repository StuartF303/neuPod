// SPDX-License-Identifier: MPL-2.0

package net.stuartfraser.neupod.neupod_audio

import android.net.Uri
import androidx.annotation.OptIn
import androidx.media3.common.util.UnstableApi
import androidx.media3.extractor.DefaultExtractorsFactory
import androidx.media3.extractor.Extractor
import androidx.media3.extractor.ExtractorsFactory
import androidx.media3.extractor.mp3.Mp3Extractor
import androidx.media3.extractor.ogg.OggExtractor

/**
 * The extractors [PlaybackService]'s media sources use: Media3's defaults, with two wrapped so
 * that lossy tracks start and end where the file declares (decision 0014, gapless):
 * - Ogg in [OggGaplessExtractor]: Vorbis and Opus end at their last granule;
 * - MP3 in [Mp3GaplessExtractor]: the LAME header's own delay and padding attached to the Format,
 *   which the renderer gives the sink when the MP3 decoder removes its own 529-sample delay
 *   ([Mp3Decoders], decision 0018).
 */
@OptIn(UnstableApi::class)
class NeupodExtractorsFactory : ExtractorsFactory {
    private val defaults = DefaultExtractorsFactory()

    override fun createExtractors(): Array<Extractor> = wrap(defaults.createExtractors())

    override fun createExtractors(uri: Uri, responseHeaders: Map<String, List<String>>): Array<Extractor> =
        wrap(defaults.createExtractors(uri, responseHeaders))

    private fun wrap(extractors: Array<Extractor>): Array<Extractor> =
        Array(extractors.size) { i ->
            val e = extractors[i]
            when (e.underlyingImplementation) {
                is OggExtractor -> OggGaplessExtractor(e)
                is Mp3Extractor -> Mp3GaplessExtractor(e)
                else -> e
            }
        }
}
