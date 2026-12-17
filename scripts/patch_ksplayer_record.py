#!/usr/bin/env python3
"""Patch KSPlayer 08d3150's MEPlayerItem recording finalize in CI's SPM checkout.

Root cause: upstream stopRecord() only writes the trailer; it never avio_closep
or frees the output AVFormatContext, and shutdown() closes the output context
with avformat_close_input (an input-context API). Result: mp4 moov atom is not
flushed and the saved file is invalid (observed on device: 1.6 MB file shows
29937 minutes duration for a 10s recording).

The patch adds finalizeRecord() (trailer -> avio_closep -> avformat_free_context
-> nil), runs it from shutdown's closeOperation after the read thread exits,
and makes stopRecord() a no-op so finalize happens exactly once.

Idempotent: if the marker is already present, exits 0 without touching the file.
"""
import sys
import os
from pathlib import Path

CHECKOUT = Path("build/SourcePackages/checkouts/KSPlayer/Sources/KSPlayer/MEPlayer/MEPlayerItem.swift")
MARKER = "private var recordFinalized = true"


def fail(msg):
    print("patch_ksplayer_record: ERROR: " + msg)
    sys.exit(1)


def main():
    if not CHECKOUT.is_file():
        fail("MEPlayerItem.swift not found at %s (run package resolve first)" % CHECKOUT)
    text = CHECKOUT.read_text(encoding="utf-8")
    if MARKER in text:
        print("patch_ksplayer_record: already patched, nothing to do")
        return

    replacements = [
        (
            "    private var outputPacket: UnsafeMutablePointer<AVPacket>?\n",
            "    private var outputPacket: UnsafeMutablePointer<AVPacket>?\n"
            "    // Local CI patch: avoid double finalize of the record output context.\n"
            "    private var recordFinalized = true\n"
            "    // Local CI patch: per-stream PTS base so recorded mp4 starts at 0.\n"
            "    // Game streams often start at a non-zero timestamp; without rebasing,\n"
            "    // the mp4 gets a long leading black segment (observed ~8s) or is rejected.\n"
            "    private var recordVideoBase: Int64?\n"
            "    private var recordAudioBase: Int64?\n",
        ),
        (
            "    func startRecord(url: URL) {\n        stopRecord()\n",
            "    func startRecord(url: URL) {\n        finalizeRecord()\n",
        ),
        (
            "        guard let outputFormatCtx, let formatCtx else {\n"
            "            KSLog(NSError(errorCode: .formatOutputCreate, avErrorCode: ret))\n"
            "            return\n"
            "        }\n",
            "        guard let outputFormatCtx, let formatCtx else {\n"
            "            KSLog(NSError(errorCode: .formatOutputCreate, avErrorCode: ret))\n"
            "            return\n"
            "        }\n"
            "        // Local CI patch: alloc succeeded, mark pending so write-header failure cleans up.\n"
            "        recordFinalized = false\n"
            "        recordVideoBase = nil\n"
            "        recordAudioBase = nil\n",
        ),
        (
            "                    av_packet_ref(outputPacket, corePacket)\n"
            "                    outputPacket.pointee.stream_index = Int32(outputIndex)\n"
            "                    av_packet_rescale_ts(outputPacket, inputTb, outputTb)\n"
            "                    outputPacket.pointee.pos = -1\n",
            "                    av_packet_ref(outputPacket, corePacket)\n"
            "                    outputPacket.pointee.stream_index = Int32(outputIndex)\n"
            "                    av_packet_rescale_ts(outputPacket, inputTb, outputTb)\n"
            "                    // Local CI patch: rebase per-stream timestamps to 0. Game streams often\n"
            "                    // start at non-zero PTS; without this the mp4 has a long leading black\n"
            "                    // segment (~8s observed) and some players reject the file entirely.\n"
            "                    let outStream = outputFormatCtx.pointee.streams[outputIndex]\n"
            "                    let isVideoOut = outStream?.pointee.codecpar.pointee.codec_type == AVMEDIA_TYPE_VIDEO\n"
            "                    if outputPacket.pointee.pts != Int64.min {\n"
            "                        let base: Int64\n"
            "                        if isVideoOut {\n"
            "                            if self.recordVideoBase == nil { self.recordVideoBase = outputPacket.pointee.pts }\n"
            "                            base = self.recordVideoBase!\n"
            "                        } else {\n"
            "                            if self.recordAudioBase == nil { self.recordAudioBase = outputPacket.pointee.pts }\n"
            "                            base = self.recordAudioBase!\n"
            "                        }\n"
            "                        outputPacket.pointee.pts -= base\n"
            "                        if outputPacket.pointee.dts != Int64.min {\n"
            "                            outputPacket.pointee.dts -= base\n"
            "                        }\n"
            "                    }\n"
            "                    outputPacket.pointee.pos = -1\n",
        ),
        (
            "            avformat_close_input(&self.outputFormatCtx)\n"
            "            return\n",
            "            finalizeRecord()\n"
            "            return\n",
        ),
        (
            "        state = .closed\n"
            "        av_packet_free(&outputPacket)\n"
            "        stopRecord()\n",
            "        state = .closed\n",
        ),
        (
            "            avformat_close_input(&self.outputFormatCtx)\n"
            "            self.duration = 0\n",
            "            // Local CI patch: output context finalized by finalizeRecord() in closeOperation.\n"
            "            self.duration = 0\n",
        ),
        (
            "    func stopRecord() {\n"
            "        if let outputFormatCtx {\n"
            "            av_write_trailer(outputFormatCtx)\n"
            "        }\n"
            "    }\n",
            "    func stopRecord() {\n"
            "        // Local CI patch: finalize is deferred to shutdown's closeOperation.\n"
            "    }\n"
            "\n"
            "    // Local CI patch: flush moov atom and release the output context correctly.\n"
            "    private func finalizeRecord() {\n"
            "        guard !recordFinalized else { return }\n"
            "        recordFinalized = true\n"
            "        if let outputFormatCtx {\n"
            "            av_write_trailer(outputFormatCtx)\n"
            "            if outputFormatCtx.pointee.pb != nil {\n"
            "                avio_closep(&outputFormatCtx.pointee.pb)\n"
            "            }\n"
            "            avformat_free_context(outputFormatCtx)\n"
            "            self.outputFormatCtx = nil\n"
            "        }\n"
            "        if outputPacket != nil {\n"
            "            av_packet_free(&outputPacket)\n"
            "        }\n"
            "        streamMapping.removeAll()\n"
            "    }\n",
        ),
        (
            "            self.allPlayerItemTracks.forEach { $0.shutdown() }\n"
            "            KSLog(\"清空formatCtx\")\n",
            "            // Local CI patch: wait until the read thread exits before finalizing recording.\n"
            "            self.finalizeRecord()\n"
            "            self.allPlayerItemTracks.forEach { $0.shutdown() }\n"
            "            KSLog(\"清空formatCtx\")\n",
        ),
    ]

    applied = 0
    for old, new in replacements:
        if old not in text:
            # Timestamp rebase is an enhancement; if upstream changed that block,
            # skip it rather than failing the whole build (finalize fix still applies).
            if "av_packet_ref(outputPacket" in old:
                print("patch_ksplayer_record: WARNING rebase anchor not found, skipping timestamp rebase")
                continue
            fail("anchor not found:\n---\n%s\n---" % old)
        text = text.replace(old, new, 1)
        applied += 1

    # SPM checkout files are read-only; grant write permission before patching.
    os.chmod(CHECKOUT, 0o644)
    CHECKOUT.write_text(text, encoding="utf-8")
    print("patch_ksplayer_record: patched %d anchors" % applied)


if __name__ == "__main__":
    main()
