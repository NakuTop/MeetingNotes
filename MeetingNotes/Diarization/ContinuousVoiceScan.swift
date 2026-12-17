import Foundation

/// A short window is a change detector, never a name vote or an enrollment.
/// Only independent spans of real, uninterrupted speech reach both models.
struct ContinuousVoiceScan: Sendable {
    static let rate = 16_000
    static let width = 24_000
    static let hop = width / 2
    static let block = 10 * rate
    static let advance = 8 * rate

    struct Region: Sendable {
        let group: String
        let source: TranscriptAudioSource
        let begin: Int
        var end: Int
        var sentences = [Sentence]()
    }

    struct Sentence: Sendable {
        let ids: [UUID]
        let frames: Range<Int>
    }

    struct Sample: Sendable {
        let group: String
        let source: TranscriptAudioSource
        let frames: Range<Int>
        let primary: [Float]
        let secondary: [Float]
        var transcriptIDs: Set<UUID> = []
        var replay: [UUID:Range<Double>] = [:]
    }

    /// Mirrors the necessary conditions in ContinuousVoiceDecision. The
    /// second pass can refine an existing row, or attach multiple short
    /// phrases to a new ID while there is another row in this meeting.
    struct Scope: Sendable {
        let anchors: Set<String>
        let shortOnly: Set<String>

        init?(matches: [String:PreparedVoice], groups: [VoiceGroup], trials: [VoiceTrial]) {
            guard !matches.isEmpty else { return nil }
            let observed = Set(trials.map(\.group))
            let unmatched = groups.filter {
                $0.priorLabel == nil && $0.windows.isEmpty && !$0.shortWindows.isEmpty &&
                matches[$0.id] == nil && observed.contains($0.id)
            }
            guard !unmatched.isEmpty || matches.values.contains(where: { !$0.automatic }) else { return nil }
            anchors = Set(matches.keys)
            shortOnly = Set(unmatched.map(\.id))
        }

        /// Apply *after* the global distribution limits, so pruning an
        /// unrelated sample never changes which clips a speaker receives.
        func verificationRegions(_ selected: [Region]) -> [Region] {
            var counts = [String:Int]()
            for region in selected where region.end-region.begin < 5*rate {
                counts[region.group, default:0] += 1
            }
            return selected.filter { region in
                if region.end-region.begin >= 5*rate {
                    return anchors.contains(region.group) || shortOnly.contains(region.group)
                }
                return shortOnly.contains(region.group) && counts[region.group,default:0] >= 2
            }
        }
    }

    let key: String
    let track: AudioTrack
    let revision: UUID
    var windowCount = 0
    var validCount = 0
    var processedSeconds = 0
    var segmentCount = 0
    var samples = [Sample]()
    var phrases = [Sample]()
    var sampleCount: Int { samples.count }

    /// Start from all final transcript intervals, not the roster's playback
    /// shortlist. Overlap, manual labels, uncertain timing and gaps are fences.
    static func regions(entries: [CanonicalTranscriptEntry], excluding unsafe: Set<UUID>,
                        groups: [VoiceGroup], track: (TranscriptAudioSource) -> AudioTrack)
        -> [AudioTrack:[Region]] {
        let eligible = Set(groups.filter { $0.priorLabel == nil }.map(\.id))
        guard !eligible.isEmpty else { return [:] }
        var result = [AudioTrack:[Region]]()
        var previousEnd = 0.0
        var priorTrack: AudioTrack?
        for (i, entry) in entries.enumerated() {
            let left = previousEnd
            if entry.endTime.isFinite { previousEnd = max(previousEnd, entry.endTime) }
            guard let id = entry.speakerID, eligible.contains(id),
                  entry.attributionStatus == .attributed, entry.sourceEvidence != .possibleEcho,
                  !entry.transcriptIDs.isEmpty, unsafe.isDisjoint(with: entry.transcriptIDs),
                  entry.startTime >= left, entry.endTime > entry.startTime, entry.endTime < 1e10,
                  i+1 == entries.count || entries[i+1].startTime >= entry.endTime else {
                priorTrack = nil
                continue
            }
            let channel = track(entry.source)
            let begin = Int((entry.startTime * Double(rate)).rounded())
            let end = Int((entry.endTime * Double(rate)).rounded())
            guard end > begin else { priorTrack = nil; continue }
            if priorTrack == channel, let last = result[channel]?.last, last.group == id, last.source == entry.source,
               begin >= last.end, begin - last.end <= 4800, let n = result[channel]?.count {
                result[channel]?[n-1].end = end
            } else {
                result[channel,default:[]].append(.init(group:id, source:entry.source, begin:begin, end:end))
            }
            if let count = result[channel]?.count {
                result[channel]?[count-1].sentences.append(.init(ids:entry.transcriptIDs,frames:begin..<end))
            }
            priorTrack = channel
        }
        return result
    }

    /// A discontinuity clears the overlap buffer. Never glue a later chunk
    /// to an earlier partial phrase or read across a source boundary.
    struct Cursor {
        var buffer = [Float]()
        var start = 0
        var regionIndex = 0
        private var lastLimit = 0

        mutating func take(_ chunk: MeetingAudioSampleChunk, regions: [Region],
                           width: Int, hop: Int) throws -> [(Int, Int, [Float])] {
            guard chunk.startingAt >= 0, chunk.startingAt < 1e10 else { throw VoiceprintError.poorAudio }
            let base = Int((chunk.startingAt * Double(rate)).rounded())
            let limit = base + chunk.samples.count
            guard base >= lastLimit, width == 0 || (hop > 0 && hop <= width) else {
                throw VoiceprintError.poorAudio
            }
            lastLimit = limit
            var windows = [(Int,Int,[Float])]()
            while regionIndex < regions.count {
                let region = regions[regionIndex]
                if limit <= region.begin { break }
                let left = max(base,region.begin), right = min(limit,region.end)
                if left != start + buffer.count {
                    buffer.removeAll(keepingCapacity:true)
                    start = left
                }
                if left < right { buffer.append(contentsOf:chunk.samples[(left-base)..<(right-base)]) }
                var offset = 0
                let length = width == 0 ? region.end - region.begin : width
                while offset + length <= buffer.count {
                    let slice = Array(buffer[offset..<(offset+length)])
                    windows.append((regionIndex,start+offset,slice))
                    offset += width == 0 ? length : hop
                }
                if offset > 0 { buffer.removeFirst(offset); start += offset }
                if limit < region.end { break }
                // Keep a trailing partial block only if it covers new speech.
                if width > 0 && (buffer.count > width-hop || (start == region.begin && buffer.count >= rate)) {
                    windows.append((regionIndex,start,buffer))
                }
                buffer.removeAll(keepingCapacity:true)
                regionIndex += 1
            }
            return windows
        }
    }

    /// One neural pass supplies all overlapping 1.5 s windows in a block.
    /// Drop silence, overlap and uncertain changes. Between adjacent model
    /// blocks reserve one second of context on each side of the shared cut.
    struct Segmenter {
        var spans = [Region]()
        var windowCount = 0
        var validCount = 0
        var covered = 0

        mutating func add(_ mask: [Int], region: Region, start: Int, length: Int, final: Bool) {
            guard !mask.isEmpty, length > 0, length <= block else { return }
            let left = start == region.begin ? 0 : rate
            let right = final ? length : length-rate
            guard left < right else { return }
            covered += right - left
            var previous: Int?
            var pos = left
            while pos < right {
                let stop = min(right,pos+width)
                let a = pos*mask.count/block
                let b = stop*mask.count/block
                windowCount += 1
                let speaker = Self.single(mask[a..<b])
                if let speaker {
                    validCount += 1
                    if speaker == previous, !spans.isEmpty {
                        spans[spans.count-1].end = start+stop
                    } else {
                        var cut = start+pos
                        if previous != nil, let last = spans.last, last.end > cut {
                            cut = (cut+last.end)/2
                            spans[spans.count-1].end = cut
                        }
                        spans.append(Region(group:region.group,source:region.source,begin:cut,end:start+stop))
                    }
                } else if previous != nil, let last = spans.last {
                    spans[spans.count-1].end = min(last.end,start+pos+hop/2)
                }
                previous = speaker
                if stop == right { break }
                pos += hop
            }
        }

        static func single(_ frames: ArraySlice<Int>) -> Int? {
            guard !frames.isEmpty else { return nil }
            var counts = [Int](repeating:0,count:4)
            var overlap = 0
            for c in frames {
                if (0...3).contains(c) { counts[c] += 1 }
                else { overlap += 1 }
            }
            guard let winner = (1...3).max(by:{ counts[$0] < counts[$1] }),
                  counts[winner]*5 >= frames.count*2,
                  overlap*10 <= frames.count,
                  (frames.count-counts[0]-counts[winner])*8 <= frames.count else { return nil }
            return winner
        }

        /// Partition long turns into independent intervals, then sample
        /// throughout the meeting rather than stopping after the first N.
        func verificationRegions() -> [Region] {
            var byID = [String:[Region]]()
            for span in spans where span.end - span.begin >= 5 * rate {
                let length = span.end - span.begin
                let count = max(1, length / (6 * rate))
                let width = min(length/count, 9 * rate)
                for i in 0..<count {
                    let start = span.begin + (length - count*width)/2 + i*width
                    byID[span.group,default:[]].append(.init(group:span.group, source:span.source,
                                                             begin:start, end:start+width))
                }
            }
            let limit = min(20, max(2, 240 / max(1,byID.count)))
            return byID.values.flatMap { spans -> [Region] in
                if spans.count <= limit { return spans }
                return (0..<limit).map { spans[(2*$0+1)*spans.count/(2*limit)] }
            }.sorted { $0.begin < $1.begin }
        }
    }
}

extension VoiceprintClipReader {
    func scanContinuous(meetingID: UUID, track: AudioTrack, regions: [ContinuousVoiceScan.Region],
                        library: LocalVoiceprintLibrary, scope: ContinuousVoiceScan.Scope? = nil) async throws -> ContinuousVoiceScan {
        typealias Scan = ContinuousVoiceScan
        let revision = await library.currentRevision()
        var scan = Scan(key:ProjectHash.key("voice-source",meetingID.uuidString),track:track,revision:revision)
        // No disjoint region shorter than 1.5 s can produce even a single
        // eligible phrase. Do not run a padded ten-second prediction for it.
        let regions = scope == nil ? regions : regions.filter { $0.end - $0.begin >= Scan.width }
        guard !regions.isEmpty, try await library.canSeparateVoices(excluding:meetingID) else { return scan }
        try Task.checkCancellation()
        let rate = Double(Scan.rate)
        var cursor = Scan.Cursor()
        var segmenter = Scan.Segmenter()
        let chunks = try await reader.chunks(meetingID:meetingID,track:track,
            intersecting:regions.map { Double($0.begin)/rate ..< Double($0.end)/rate })
        for try await chunk in chunks {
            try Task.checkCancellation()
            let windows = try cursor.take(chunk,regions:regions,width:Scan.block,hop:Scan.advance)
            for (index,start,samples) in windows {
                try Task.checkCancellation()
                let region = regions[index]
                let mask = try await library.separationMask(samples,revision:revision)
                segmenter.add(mask,region:region,start:start,length:samples.count,
                              final:start+samples.count == region.end)
                await Task.yield()
            }
            if cursor.regionIndex == regions.count { break }
        }
        scan.processedSeconds = segmenter.covered / Scan.rate
        scan.windowCount = segmenter.windowCount
        scan.validCount = segmenter.validCount
        scan.segmentCount = segmenter.spans.count
        var selected = segmenter.verificationRegions()
        let longGroups = Set(selected.map(\.group))
        // Only search for additional short turns when that original number
        // otherwise has no long sample. Cap both per-person and total work.
        let short = segmenter.spans.filter {
            !longGroups.contains($0.group) && (Scan.width..<(5*Scan.rate)).contains($0.end-$0.begin)
        }
        let candidates = Dictionary(grouping:short,by:\.group).values.flatMap { batch in
            batch.sorted { a,b in
                let x = a.end-a.begin, y = b.end-b.begin
                return x == y ? a.begin < b.begin : x > y
            }.prefix(6)
        }
        selected += candidates.sorted { a,b in
            let x = a.end-a.begin, y = b.end-b.begin
            return x == y ? a.begin < b.begin : x > y
        }.prefix(48)
        try Task.checkCancellation()
        if let scope { selected = scope.verificationRegions(selected) }
        selected.sort { $0.begin < $1.begin }
        var r = 0
        for i in selected.indices {
            let span = selected[i]
            while r < regions.count && regions[r].end <= span.begin { r += 1 }
            guard r < regions.count, regions[r].begin <= span.begin, span.end <= regions[r].end,
                  regions[r].group == span.group else { throw VoiceprintError.poorAudio }
            selected[i].sentences = regions[r].sentences.filter {
                $0.frames.lowerBound >= span.begin && $0.frames.upperBound <= span.end
            }
        }
        guard !selected.isEmpty else { return scan }
        // Reopen the track once for the selected real spans only. No copy of
        // the recording, long-lived PCM cache or per-window file seeks.
        cursor = Scan.Cursor()
        let ranges = selected.map { Double($0.begin)/rate ..< Double($0.end)/rate }
        let stream = try await reader.chunks(meetingID:meetingID,track:track,intersecting:ranges)
        for try await chunk in stream {
            try Task.checkCancellation()
            for (i,start,pcm) in try cursor.take(chunk,regions:selected,width:0,hop:0) {
                try Task.checkCancellation()
                let region = selected[i]
                guard start == region.begin && start + pcm.count == region.end else { continue }
                do {
                    if pcm.count < 5*Scan.rate {
                        guard let short = try await library.observeForGrouping(samples:pcm,excludingMeeting:meetingID),
                              short.revision == revision, short.speechSeconds >= Double(pcm.count)/rate*0.70,
                              let verifier = try await library.phraseComparison(pcm,revision:revision) else { continue }
                        scan.phrases.append(.init(group:region.group,source:region.source,frames:start..<region.end,
                                                  primary:short.primary,secondary:verifier))
                        continue
                    }
                    guard let o = try await library.observe(samples:pcm, excludingMeeting:meetingID),
                          let second = o.secondary, o.speechSeconds >= Double(pcm.count)/rate * 0.70 else { continue }
                    guard o.revision == revision else { throw VoiceprintError.staleOperation }
                    var playback = [UUID:Range<Double>]()
                    for item in region.sentences {
                        let interval = Double(item.frames.lowerBound)/rate ..< Double(item.frames.upperBound)/rate
                        for id in item.ids { playback[id] = interval }
                    }
                    scan.samples.append(.init(group:region.group,source:region.source,frames:start..<region.end,
                                              primary:o.primary,secondary:second,
                                              transcriptIDs:Set(playback.keys),replay:playback))
                } catch VoiceprintError.poorAudio { continue }
                  catch VoiceprintError.multipleSpeakers { continue }
                  catch VoiceprintError.incompatibleModel { continue }
            }
            if cursor.regionIndex == selected.count { break }
        }
        try Task.checkCancellation()
        return scan
    }
}
