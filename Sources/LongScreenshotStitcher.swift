import Cocoa

extension CGImage {
    /// 裁切并实体化为独立的紧凑位图，彻底释放对原始 4K 全屏 CGDataProvider 的强引用
    func materializedCropping(to rect: CGRect) -> CGImage? {
        guard let sub = self.cropping(to: rect) else { return nil }
        let w = sub.width
        let h = sub.height
        guard w > 0, h > 0 else { return nil }

        let cs = sub.colorSpace ?? CGColorSpaceCreateDeviceRGB()
        let info = CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        guard let ctx = CGContext(
            data: nil,
            width: w,
            height: h,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: cs,
            bitmapInfo: info
        ) else {
            return sub
        }
        ctx.interpolationQuality = .none
        ctx.draw(sub, in: CGRect(x: 0, y: 0, width: w, height: h))
        return ctx.makeImage() ?? sub
    }
}

// MARK: - 垂直滚动长截图核心拼接引擎（Actor 隔离，彻底消除并发读写竞争）

/// 负责将连续滚动截取的画面无缝拼接为一张高清长图
/// 特性：
/// 1. Actor 串行隔离所有帧缓冲读写，避免后台拼接与主线程合成并发崩溃
/// 2. 所有增量切片均实体化为紧凑小位图，不滞留原始全屏 CGImage 像素缓冲
/// 3. 自动避开右侧滚动条，并支持吸顶/吸底栏动态检测与误锁自愈
/// 4. 两阶段（1D 行特征粗搜 + 2D 灰度梯度精搜 + 全分辨率 ±scaleY 微调）高精度对准
actor LongScreenshotStitcher {
    enum AppendStatus: Sendable {
        case appended(addedPixels: Int, totalHeightPixels: Int, frameCount: Int)
        case noChange
        case scrollTooFastOrReversed
        case reachedMaxHeight(totalHeightPixels: Int)
    }

    private struct GrayFrame {
        let width: Int
        let height: Int
        let scaleY: Int          // 原图高度 / 灰度图高度 的整数步长
        let pixels: [UInt8]      // width * height
        let rowMean: [Float]     // 每行有效列均值
        let rowGrad: [Float]     // 每行有效列水平梯度均值（衡量纹理丰富度）
        let colStart: Int        // 有效内容起始列（避开左边框）
        let colEnd: Int          // 有效内容结束列（避开右侧滚动条）
    }

    nonisolated let frameWidth: Int
    nonisolated let frameHeight: Int
    nonisolated let maxTotalHeight: Int

    private var bodySlices: [CGImage] = []
    private var footerSlice: CGImage?
    private var lastFullFrame: CGImage
    private var lastGray: GrayFrame

    private var lockedTopStaticGray: Int = 0
    private var lockedBottomStaticGray: Int = 0
    private var hasDetectedStaticFooter: Bool = false

    private var frameCount: Int = 1
    private var totalBodyHeight: Int

    var totalHeight: Int {
        totalBodyHeight + (footerSlice?.height ?? 0)
    }

    var currentFrameCount: Int {
        frameCount
    }

    init(initialFrame: CGImage, maxTotalHeight: Int = 32000) {
        self.frameWidth = initialFrame.width
        self.frameHeight = initialFrame.height
        self.maxTotalHeight = maxTotalHeight
        self.lastFullFrame = initialFrame
        self.bodySlices = [initialFrame]
        self.totalBodyHeight = initialFrame.height
        self.lastGray = Self.makeGrayFrame(from: initialFrame)
    }

    /// 尝试将新截取的一帧拼接到长图底部
    func append(frame: CGImage) -> AppendStatus {
        guard frame.width == frameWidth, frame.height == frameHeight else {
            return .scrollTooFastOrReversed
        }
        if totalHeight >= maxTotalHeight {
            return .reachedMaxHeight(totalHeightPixels: totalHeight)
        }

        let currGray = Self.makeGrayFrame(from: frame)
        let h = currGray.height
        let w = currGray.width
        let cStart = currGray.colStart
        let cEnd = currGray.colEnd
        let validCols = max(1, cEnd - cStart)

        // 1. 逐行差分，判断是否为静止帧，同时探测固定吸顶/吸底栏
        var rowDiff = [Float](repeating: 0, count: h)
        var totalDiff: Float = 0
        var changedRows = 0

        for y in 0..<h {
            let rowOffset = y * w
            var sum: Int = 0
            for x in cStart..<cEnd {
                sum += abs(Int(lastGray.pixels[rowOffset + x]) - Int(currGray.pixels[rowOffset + x]))
            }
            let avg = Float(sum) / Float(validCols)
            rowDiff[y] = avg
            totalDiff += avg
            if avg > 2.2 {
                changedRows += 1
            }
        }

        let overallAvgDiff = totalDiff / Float(max(1, h))
        if overallAvgDiff < 1.1 || changedRows < max(4, h / 60) {
            return .noChange
        }

        // 探测当前帧与上一帧之间的上下静止区域（吸顶导航 / 吸底输入框）
        let maxTopStatic = Int(Float(h) * 0.28)
        var detectedTop = 0
        var topHasTexture = false
        for y in 0..<maxTopStatic {
            if rowDiff[y] < 1.4 {
                detectedTop = y + 1
                if currGray.rowGrad[y] > 2.0 { topHasTexture = true }
            } else {
                break
            }
        }
        if !topHasTexture { detectedTop = 0 }

        let maxBottomStatic = Int(Float(h) * 0.26)
        var detectedBottom = 0
        var bottomHasTexture = false
        for offset in 0..<maxBottomStatic {
            let y = h - 1 - offset
            if rowDiff[y] < 1.4 {
                detectedBottom = offset + 1
                if currGray.rowGrad[y] > 2.0 { bottomHasTexture = true }
            } else {
                break
            }
        }
        if !bottomHasTexture { detectedBottom = 0 }

        // 动态校验已锁定的固定栏：若之前误判、而当前帧该区域实际开始滚动，则自动收缩或解除锁定
        if lockedTopStaticGray > 0 && detectedTop < lockedTopStaticGray {
            lockedTopStaticGray = detectedTop
        }
        if hasDetectedStaticFooter && detectedBottom == 0 {
            // 原以为是固定底栏的区域实际在滚动：把暂存尾栏归还正文并解锁
            if let restoredFooter = footerSlice {
                bodySlices.append(restoredFooter)
                totalBodyHeight += restoredFooter.height
                footerSlice = nil
            }
            hasDetectedStaticFooter = false
            lockedBottomStaticGray = 0
        }

        let topStatic = max(lockedTopStaticGray, detectedTop)
        let bottomStatic = hasDetectedStaticFooter ? min(lockedBottomStaticGray, max(detectedBottom, lockedBottomStaticGray - 4)) : detectedBottom

        let scrollTop = min(topStatic, Int(Float(h) * 0.30))
        let scrollBottom = max(scrollTop + 24, h - min(bottomStatic, Int(Float(h) * 0.28)))
        let scrollH = scrollBottom - scrollTop

        guard scrollH >= max(32, h / 3) else {
            return .scrollTooFastOrReversed
        }

        // 2. 阶段一：1D 行特征粗搜（寻找向下滚动偏移 dy）
        let minDy = 3
        let maxDy = Int(Float(scrollH) * 0.78)
        guard maxDy > minDy else { return .scrollTooFastOrReversed }

        var coarseCandidates: [(dy: Int, score: Float)] = []
        coarseCandidates.reserveCapacity(maxDy - minDy + 1)

        for dy in minDy...maxDy {
            let overlapH = scrollH - dy
            if overlapH < 18 { break }

            var diffSum: Float = 0
            var texturedRows = 0
            let stepY = overlapH > 120 ? 2 : 1
            var sampled = 0

            var y = 0
            while y < overlapH {
                let py = scrollTop + dy + y
                let cy = scrollTop + y
                let meanDiff = abs(lastGray.rowMean[py] - currGray.rowMean[cy])
                let gradDiff = abs(lastGray.rowGrad[py] - currGray.rowGrad[cy])
                diffSum += meanDiff + gradDiff * 1.4
                if currGray.rowGrad[cy] > 1.8 || lastGray.rowGrad[py] > 1.8 {
                    texturedRows += 1
                }
                sampled += 1
                y += stepY
            }

            if sampled > 0 && texturedRows >= max(4, sampled / 12) {
                let score = diffSum / Float(sampled)
                coarseCandidates.append((dy, score))
            }
        }

        guard !coarseCandidates.isEmpty else {
            return .scrollTooFastOrReversed
        }

        coarseCandidates.sort { $0.score < $1.score }
        let topK = coarseCandidates.prefix(12)

        // 3. 阶段二：2D 灰度像素精搜
        var testedDys = Set<Int>()
        var bestDy = -1
        var bestMad: Float = Float.greatestFiniteMagnitude
        var secondBestMad: Float = Float.greatestFiniteMagnitude

        for cand in topK {
            for delta in -2...2 {
                let dy = cand.dy + delta
                guard dy >= minDy && dy <= maxDy, !testedDys.contains(dy) else { continue }
                testedDys.insert(dy)

                let mad = compute2DMAD(
                    prev: lastGray,
                    curr: currGray,
                    scrollTop: scrollTop,
                    scrollBottom: scrollBottom,
                    dy: dy
                )
                if mad < bestMad {
                    if bestDy != -1 && abs(dy - bestDy) > 6 {
                        secondBestMad = bestMad
                    }
                    bestMad = mad
                    bestDy = dy
                } else if abs(dy - bestDy) > 6 && mad < secondBestMad {
                    secondBestMad = mad
                }
            }
        }

        let isStrongAbsoluteMatch = bestMad < 6.5
        let isClearRelativeMatch = bestMad < 15.0 && (secondBestMad > bestMad * 1.25)
        guard bestDy > 0, (isStrongAbsoluteMatch || isClearRelativeMatch) else {
            return .scrollTooFastOrReversed
        }

        // 4. 阶段三：映射回原图 Retina 像素坐标并做 ±scaleY 微调
        let approxRawDy = bestDy * currGray.scaleY
        let scrollTopPx = scrollTop * currGray.scaleY
        let scrollBottomPx = min(frameHeight, scrollBottom * currGray.scaleY)
        let rawDy = refineRawOffset(
            prev: lastFullFrame,
            curr: frame,
            scrollTopPx: scrollTopPx,
            scrollBottomPx: scrollBottomPx,
            approxDy: approxRawDy,
            searchRadius: max(2, currGray.scaleY)
        )

        guard rawDy >= 4, rawDy < (scrollBottomPx - scrollTopPx) else {
            return .noChange
        }

        // 5. 锁定稳定检测到的吸顶/吸底高度，并切出实体化的增量切片
        if detectedTop > 0 && lockedTopStaticGray == 0 {
            lockedTopStaticGray = detectedTop
        }

        let bottomStaticPx = max(0, frameHeight - scrollBottomPx)
        if bottomStaticPx > 0 && !hasDetectedStaticFooter {
            hasDetectedStaticFooter = true
            lockedBottomStaticGray = bottomStatic
            if let lastBody = bodySlices.popLast(), lastBody.height > bottomStaticPx {
                let trimmedRect = CGRect(x: 0, y: 0, width: frameWidth, height: lastBody.height - bottomStaticPx)
                if let trimmed = lastBody.materializedCropping(to: trimmedRect) {
                    bodySlices.append(trimmed)
                    totalBodyHeight -= bottomStaticPx
                } else {
                    bodySlices.append(lastBody)
                }
            }
        }

        let actualFooterPx = hasDetectedStaticFooter ? (lockedBottomStaticGray * currGray.scaleY) : 0
        let contentBottomPx = max(rawDy + 1, frameHeight - actualFooterPx)
        let sliceY = max(0, contentBottomPx - rawDy)
        let sliceH = min(rawDy, frameHeight - sliceY)

        let allowedAdd = max(0, maxTotalHeight - totalBodyHeight - actualFooterPx)
        let finalSliceH = min(sliceH, allowedAdd)
        guard finalSliceH > 0 else {
            return .reachedMaxHeight(totalHeightPixels: totalHeight)
        }

        let sliceRect = CGRect(x: 0, y: sliceY, width: frameWidth, height: finalSliceH)
        guard let newSlice = frame.materializedCropping(to: sliceRect) else {
            return .scrollTooFastOrReversed
        }

        bodySlices.append(newSlice)
        totalBodyHeight += finalSliceH

        if actualFooterPx > 0 {
            let footerRect = CGRect(x: 0, y: frameHeight - actualFooterPx, width: frameWidth, height: actualFooterPx)
            footerSlice = frame.materializedCropping(to: footerRect)
        }

        lastFullFrame = frame
        lastGray = currGray
        frameCount += 1

        return .appended(addedPixels: finalSliceH, totalHeightPixels: totalHeight, frameCount: frameCount)
    }

    /// 一次性合成最终高清长图（全分辨率）
    func composeFinalImage() -> CGImage? {
        let finalH = totalHeight
        guard frameWidth > 0, finalH > 0 else { return nil }

        let colorSpace = lastFullFrame.colorSpace ?? CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue

        guard let ctx = CGContext(
            data: nil,
            width: frameWidth,
            height: finalH,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: bitmapInfo
        ) else {
            return nil
        }

        ctx.interpolationQuality = .high
        var currentTopY = 0

        for slice in bodySlices {
            let h = slice.height
            let drawY = finalH - currentTopY - h
            ctx.draw(slice, in: CGRect(x: 0, y: drawY, width: frameWidth, height: h))
            currentTopY += h
        }

        if let footer = footerSlice {
            let h = footer.height
            let drawY = finalH - currentTopY - h
            ctx.draw(footer, in: CGRect(x: 0, y: drawY, width: frameWidth, height: h))
        }

        return ctx.makeImage()
    }

    /// 生成轻量实时预览 CGImage（限制最大宽度，保证滚动时渲染丝滑且可跨并发域传递）
    func makePreviewCGImage(maxWidth: Int = 220) -> CGImage? {
        let finalH = totalHeight
        guard frameWidth > 0, finalH > 0 else { return nil }

        let scale = min(1.0, Double(maxWidth) / Double(frameWidth))
        let outW = max(1, Int((Double(frameWidth) * scale).rounded()))
        let outH = max(1, Int((Double(finalH) * scale).rounded()))

        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        guard let ctx = CGContext(
            data: nil,
            width: outW,
            height: outH,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: bitmapInfo
        ) else {
            return nil
        }

        ctx.interpolationQuality = .medium
        var currentTopY = 0
        for slice in bodySlices {
            let h = slice.height
            let drawTop = Double(currentTopY) * scale
            let drawH = Double(h) * scale
            let drawY = Double(outH) - drawTop - drawH
            ctx.draw(slice, in: CGRect(x: 0, y: drawY, width: Double(outW), height: drawH))
            currentTopY += h
        }
        if let footer = footerSlice {
            let h = footer.height
            let drawTop = Double(currentTopY) * scale
            let drawH = Double(h) * scale
            let drawY = Double(outH) - drawTop - drawH
            ctx.draw(footer, in: CGRect(x: 0, y: drawY, width: Double(outW), height: drawH))
        }

        return ctx.makeImage()
    }

    // MARK: - 内部灰度降采样与误差计算

    private static func makeGrayFrame(from cgImage: CGImage) -> GrayFrame {
        let srcW = cgImage.width
        let srcH = cgImage.height

        // 宽降采样到 ~160px；纵向 1400px 以内保持 1:1 原生分辨率，彻底消除半像素相位差
        let outW = max(32, min(160, srcW))
        let scaleY = srcH > 1400 ? 2 : 1
        let outH = max(16, srcH / scaleY)

        var pixels = [UInt8](repeating: 0, count: outW * outH)
        let colorSpace = CGColorSpaceCreateDeviceGray()
        pixels.withUnsafeMutableBytes { buf in
            if let ctx = CGContext(
                data: buf.baseAddress,
                width: outW,
                height: outH,
                bitsPerComponent: 8,
                bytesPerRow: outW,
                space: colorSpace,
                bitmapInfo: CGImageAlphaInfo.none.rawValue
            ) {
                ctx.interpolationQuality = .medium
                ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: outW, height: outH))
            }
        }

        // 左裁 4%，右裁 12%（避开 macOS / 浏览器 / 微信滚动条）
        let colStart = max(0, Int(Float(outW) * 0.04))
        let colEnd = max(colStart + 16, Int(Float(outW) * 0.88))
        let validCols = max(1, colEnd - colStart)

        var rowMean = [Float](repeating: 0, count: outH)
        var rowGrad = [Float](repeating: 0, count: outH)

        for y in 0..<outH {
            let base = y * outW
            var mSum: Int = 0
            var gSum: Int = 0
            var prevVal = Int(pixels[base + colStart])
            for x in colStart..<colEnd {
                let v = Int(pixels[base + x])
                mSum += v
                gSum += abs(v - prevVal)
                prevVal = v
            }
            rowMean[y] = Float(mSum) / Float(validCols)
            rowGrad[y] = Float(gSum) / Float(validCols)
        }

        return GrayFrame(
            width: outW,
            height: outH,
            scaleY: scaleY,
            pixels: pixels,
            rowMean: rowMean,
            rowGrad: rowGrad,
            colStart: colStart,
            colEnd: colEnd
        )
    }

    private func compute2DMAD(
        prev: GrayFrame,
        curr: GrayFrame,
        scrollTop: Int,
        scrollBottom: Int,
        dy: Int
    ) -> Float {
        let overlapH = (scrollBottom - scrollTop) - dy
        guard overlapH >= 12 else { return Float.greatestFiniteMagnitude }

        let w = curr.width
        let cStart = curr.colStart
        let cEnd = curr.colEnd
        let stepY = overlapH > 160 ? 2 : 1
        let stepX = (cEnd - cStart) > 90 ? 2 : 1

        var weightedDiffSum: Float = 0
        var weightSum: Float = 0

        var y = 0
        while y < overlapH {
            let py = scrollTop + dy + y
            let cy = scrollTop + y
            let pBase = py * w
            let cBase = cy * w
            let rowWeight: Float = (curr.rowGrad[cy] > 2.0 || prev.rowGrad[py] > 2.0) ? 2.5 : 0.4

            var rowSum: Int = 0
            var cols = 0
            var x = cStart
            while x < cEnd {
                rowSum += abs(Int(prev.pixels[pBase + x]) - Int(curr.pixels[cBase + x]))
                cols += 1
                x += stepX
            }
            if cols > 0 {
                weightedDiffSum += (Float(rowSum) / Float(cols)) * rowWeight
                weightSum += rowWeight
            }
            y += stepY
        }

        return weightSum > 0 ? (weightedDiffSum / weightSum) : Float.greatestFiniteMagnitude
    }

    /// 在全分辨率下做 ±searchRadius 像素级微调，消除 1px 重影
    private func refineRawOffset(
        prev: CGImage,
        curr: CGImage,
        scrollTopPx: Int,
        scrollBottomPx: Int,
        approxDy: Int,
        searchRadius: Int
    ) -> Int {
        guard searchRadius > 0 else { return approxDy }
        let overlapApprox = (scrollBottomPx - scrollTopPx) - approxDy
        guard overlapApprox > 40 else { return approxDy }

        let stripH = min(48, max(16, overlapApprox / 2))
        let sampleW = min(120, max(32, frameWidth / 3))
        let startX = Int(Float(frameWidth) * 0.08)
        let endX = Int(Float(frameWidth) * 0.86)
        let cropW = max(sampleW, endX - startX)

        let currStripTop = scrollTopPx + (overlapApprox - stripH) / 2
        let currRect = CGRect(x: startX, y: currStripTop, width: cropW, height: stripH)
        guard let currCrop = curr.cropping(to: currRect),
              let currBuf = extractGrayStrip(currCrop, width: sampleW, height: stripH) else {
            return approxDy
        }

        var bestDy = approxDy
        var bestScore = Float.greatestFiniteMagnitude

        for candDy in (approxDy - searchRadius)...(approxDy + searchRadius) {
            let prevStripTop = currStripTop + candDy
            guard candDy >= 1, prevStripTop >= scrollTopPx, prevStripTop + stripH <= scrollBottomPx else {
                continue
            }
            let prevRect = CGRect(x: startX, y: prevStripTop, width: cropW, height: stripH)
            guard let prevCrop = prev.cropping(to: prevRect),
                  let prevBuf = extractGrayStrip(prevCrop, width: sampleW, height: stripH) else {
                continue
            }

            var diffSum: Int = 0
            for i in 0..<currBuf.count {
                diffSum += abs(Int(prevBuf[i]) - Int(currBuf[i]))
            }
            let score = Float(diffSum) / Float(max(1, currBuf.count))
            if score < bestScore {
                bestScore = score
                bestDy = candDy
            }
        }
        return bestDy
    }

    private func extractGrayStrip(_ image: CGImage, width: Int, height: Int) -> [UInt8]? {
        var buf = [UInt8](repeating: 0, count: width * height)
        let cs = CGColorSpaceCreateDeviceGray()
        let ok = buf.withUnsafeMutableBytes { ptr -> Bool in
            guard let ctx = CGContext(
                data: ptr.baseAddress,
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: width,
                space: cs,
                bitmapInfo: CGImageAlphaInfo.none.rawValue
            ) else { return false }
            ctx.interpolationQuality = .low
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        return ok ? buf : nil
    }
}
