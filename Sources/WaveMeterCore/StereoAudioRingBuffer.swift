import Foundation
import os

/// Wait-minimal SPSC (Single-Producer, Single-Consumer) stereo Float32 ring buffer.
/// The producer (CoreAudio realtime IOProc) NEVER contends with DSP processing or UI snapshots:
/// sample copies happen completely outside the index lock, and the lock only guards two UInt64 counters (~5 ns).
public final class StereoAudioRingBuffer: @unchecked Sendable {
    public let capacity: Int
    private let mask: Int

    private let bufferL: UnsafeMutablePointer<Float>
    private let bufferR: UnsafeMutablePointer<Float>

    private struct Indices {
        var writePos: UInt64 = 0
        var readPos: UInt64 = 0
    }

    private let indexLock = OSAllocatedUnfairLock(initialState: Indices())

    /// Capacity is rounded up to a power of two. Default 131,072 frames (~2.73s at 48 kHz).
    public init(minimumCapacity: Int = 131_072) {
        var cap = 1024
        while cap < minimumCapacity {
            cap <<= 1
        }
        self.capacity = cap
        self.mask = cap - 1
        self.bufferL = .allocate(capacity: cap)
        self.bufferR = .allocate(capacity: cap)
        self.bufferL.initialize(repeating: 0, count: cap)
        self.bufferR.initialize(repeating: 0, count: cap)
    }

    deinit {
        bufferL.deallocate()
        bufferR.deallocate()
    }

    /// Resets read/write pointers to empty.
    public func clear() {
        indexLock.withLock { idx in
            idx.readPos = idx.writePos
        }
    }

    /// Producer (CoreAudio IOProc): writes interleaved Float32 frames (2ch or multi-channel e.g. 6ch interface)
    /// without holding any lock during sample copy, applying StereoChannelRouting at exact 0.0 dB unity gain.
    public func writeInterleaved(
        _ samples: UnsafePointer<Float>,
        frameCount: Int,
        strideChannels: Int,
        routing: StereoChannelRouting = .allPairsUnity
    ) {
        guard frameCount > 0, strideChannels > 0 else { return }

        let (startWrite, availableSpace) = indexLock.withLock { idx -> (UInt64, Int) in
            let used = Int(idx.writePos &- idx.readPos)
            return (idx.writePos, max(0, capacity - used))
        }

        let toWrite = min(frameCount, availableSpace)
        guard toWrite > 0 else { return }

        var w = Int(startWrite & UInt64(mask))

        if strideChannels == 1 {
            for f in 0..<toWrite {
                let v = samples[f]
                bufferL[w] = v
                bufferR[w] = v
                w = (w + 1) & mask
            }
        } else if strideChannels == 2 {
            for f in 0..<toWrite {
                let base = f &* 2
                bufferL[w] = samples[base]
                bufferR[w] = samples[base &+ 1]
                w = (w + 1) & mask
            }
        } else {
            let pairLeftIndex: Int
            let sumAllPairs: Bool
            switch routing {
            case .allPairsUnity:
                pairLeftIndex = 0
                sumAllPairs = true
            case .stereoPair(let leftIdx):
                pairLeftIndex = (leftIdx + 1 < strideChannels) ? leftIdx : 0
                sumAllPairs = false
            }

            if sumAllPairs {
                for f in 0..<toWrite {
                    let base = f &* strideChannels
                    var l = samples[base]
                    var r = samples[base &+ 1]
                    var c = 2
                    while c &+ 1 < strideChannels {
                        l += samples[base &+ c]
                        r += samples[base &+ c &+ 1]
                        c &+= 2
                    }
                    bufferL[w] = l
                    bufferR[w] = r
                    w = (w + 1) & mask
                }
            } else {
                for f in 0..<toWrite {
                    let base = f &* strideChannels
                    bufferL[w] = samples[base &+ pairLeftIndex]
                    bufferR[w] = samples[base &+ pairLeftIndex &+ 1]
                    w = (w + 1) & mask
                }
            }
        }

        indexLock.withLock { idx in
            idx.writePos &+= UInt64(toWrite)
        }
    }

    /// Producer (CoreAudio IOProc / Demo generator): writes planar Float32 frames without holding any lock during copy.
    public func writePlanar(left: UnsafePointer<Float>, right: UnsafePointer<Float>, frameCount: Int) {
        guard frameCount > 0 else { return }

        let (startWrite, availableSpace) = indexLock.withLock { idx -> (UInt64, Int) in
            let used = Int(idx.writePos &- idx.readPos)
            return (idx.writePos, max(0, capacity - used))
        }

        let toWrite = min(frameCount, availableSpace)
        guard toWrite > 0 else { return }

        let startIdx = Int(startWrite & UInt64(mask))
        let firstPart = min(toWrite, capacity - startIdx)
        let secondPart = toWrite - firstPart

        bufferL.advanced(by: startIdx).update(from: left, count: firstPart)
        bufferR.advanced(by: startIdx).update(from: right, count: firstPart)

        if secondPart > 0 {
            bufferL.update(from: left.advanced(by: firstPart), count: secondPart)
            bufferR.update(from: right.advanced(by: firstPart), count: secondPart)
        }

        indexLock.withLock { idx in
            idx.writePos &+= UInt64(toWrite)
        }
    }

    /// Consumer: drains all available frames into the callback in at most two contiguous chunks.
    /// Returns total frames drained.
    @discardableResult
    public func drain(handler: (_ left: UnsafePointer<Float>, _ right: UnsafePointer<Float>, _ count: Int) -> Void) -> Int {
        let (startRead, available) = indexLock.withLock { idx -> (UInt64, Int) in
            let used = Int(idx.writePos &- idx.readPos)
            return (idx.readPos, min(used, capacity))
        }

        guard available > 0 else { return 0 }

        let startIdx = Int(startRead & UInt64(mask))
        let firstPart = min(available, capacity - startIdx)
        let secondPart = available - firstPart

        handler(UnsafePointer(bufferL.advanced(by: startIdx)), UnsafePointer(bufferR.advanced(by: startIdx)), firstPart)
        if secondPart > 0 {
            handler(UnsafePointer(bufferL), UnsafePointer(bufferR), secondPart)
        }

        indexLock.withLock { idx in
            idx.readPos &+= UInt64(available)
        }
        return available
    }
}
