import QtQuick

// Strip chart:
// - Historical Y is fixed once sampled (no morph dance)
// - Tip eases toward liveValue (smooth head only)
// - Optional X scroll (off for rate graphs — resets looked jumpy)
// - maxVal > 0 locks scale; -1 uses slow internal auto-scale

Item {
    id: root

    property var history: []
    property color lineColor: "#ffffff"
    property real maxVal: -1
    property real peakVal: 0
    property real samplePeriod: 500
    property int slotCount: 80
    property int generation: 0
    property real liveValue: -1
    // Rate graphs should leave this false (net/disk). CPU/mem can enable.
    property bool animateScroll: false
    // When true, tip freeze + no paint churn from live easing
    property bool frozen: false

    property real _tip: 0
    property real _scale: 1
    property bool _tipInit: false
    property real _scroll: 1
    property int _lastGen: -1

    clip: true

    Component.onCompleted: {
        _scale = maxVal > 0 ? maxVal : 1
        if (liveValue >= 0) {
            _tip = liveValue
            _tipInit = true
        }
    }

    onHistoryChanged: canvas.requestPaint()
    onMaxValChanged: {
        // Ease toward external scale if provided (shared net/disk max)
        if (maxVal > 0 && _scale <= 0)
            _scale = maxVal
        canvas.requestPaint()
    }
    onPeakValChanged: canvas.requestPaint()
    onLineColorChanged: canvas.requestPaint()
    onWidthChanged: canvas.requestPaint()
    onHeightChanged: canvas.requestPaint()

    onGenerationChanged: {
        if (!animateScroll)
            return
        if (generation === _lastGen)
            return
        _lastGen = generation
        _scroll = 0
        if (history && history.length)
            _tip = Number(history[history.length - 1]) || _tip
    }

    onLiveValueChanged: {
        if (!_tipInit && liveValue >= 0) {
            _tip = liveValue
            _tipInit = true
        }
    }

    function seriesMax(arr) {
        if (!arr || !arr.length) return 0
        var m = 0
        for (var i = 0; i < arr.length; i++) {
            var v = Number(arr[i]) || 0
            if (v > m) m = v
        }
        return m
    }

    Timer {
        interval: 16
        running: root.visible && root.width > 2 && root.height > 2 && !root.frozen
        repeat: true
        onTriggered: {
            if (root.animateScroll) {
                var period = Math.max(root.samplePeriod, 200)
                root._scroll = Math.min(1, root._scroll + 16 / period)
            } else {
                root._scroll = 0
            }

            // Smooth tip only
            if (root.liveValue >= 0) {
                if (!root._tipInit) {
                    root._tip = root.liveValue
                    root._tipInit = true
                } else {
                    // slower tip for bursty rates feels calmer
                    var ta = root.maxVal > 0 && root.maxVal <= 100 ? 0.22 : 0.12
                    root._tip += (root.liveValue - root._tip) * ta
                }
            }

            // Scale
            if (root.maxVal > 0) {
                // External scale (shared): ease, never snap
                root._scale += (root.maxVal - root._scale) * 0.08
            } else {
                var peak = seriesMax(root.history)
                if (root.liveValue > peak) peak = root.liveValue
                if (root._tip > peak) peak = root._tip
                if (peak < 1) peak = 1
                var want = peak * 1.2
                // gentle rise, glacial fall — no hard snap to peak
                if (want > root._scale)
                    root._scale += (want - root._scale) * 0.04
                else
                    root._scale += (want - root._scale) * 0.008
                if (root._scale < 1) root._scale = 1
            }

            canvas.requestPaint()
        }
    }

    onFrozenChanged: {
        // Snap tip to last live value when freezing so it doesn't keep easing
        if (frozen && liveValue >= 0)
            _tip = liveValue
        canvas.requestPaint()
    }

    Canvas {
        id: canvas
        anchors.fill: parent
        antialiasing: true

        onPaint: {
            var ctx = getContext("2d")
            ctx.clearRect(0, 0, width, height)

            var data = root.history
            if (!data || data.length < 2 || width < 2 || height < 2)
                return

            var mx = root._scale > 0 ? root._scale : 1
            var n = data.length
            var slots = Math.max(root.slotCount, 2)
            var t = root.animateScroll ? root._scroll : 0
            var pad = n < slots ? (slots - n) : 0
            var useTip = root.liveValue >= 0 && root._tipInit

            var pts = []
            for (var i = 0; i < n; i++) {
                var x = ((i - t + pad) / (slots - 1)) * width
                var val = Number(data[i]) || 0
                // Only the newest sample's Y follows the live tip (smooth head)
                if (useTip && i === n - 1)
                    val = root._tip
                var y = height - (Math.max(0, val) / mx) * (height - 3) - 1.5
                if (y < 0.5) y = 0.5
                if (y > height - 0.5) y = height - 0.5
                pts.push({ x: x, y: y })
            }

            if (root.peakVal > 0 && root.maxVal > 0 && root.maxVal <= 100 && root.peakVal >= mx * 0.12) {
                var py = height - (root.peakVal / mx) * (height - 3) - 1.5
                ctx.strokeStyle = Qt.rgba(lineColor.r, lineColor.g, lineColor.b, 0.14)
                ctx.lineWidth = 1
                ctx.setLineDash([3, 4])
                ctx.beginPath()
                ctx.moveTo(0, py)
                ctx.lineTo(width, py)
                ctx.stroke()
                ctx.setLineDash([])
            }

            function curve() {
                ctx.moveTo(pts[0].x, pts[0].y)
                if (pts.length === 2) {
                    ctx.lineTo(pts[1].x, pts[1].y)
                    return
                }
                for (var i = 0; i < pts.length - 1; i++) {
                    var p0 = pts[Math.max(0, i - 1)]
                    var p1 = pts[i]
                    var p2 = pts[i + 1]
                    var p3 = pts[Math.min(pts.length - 1, i + 2)]
                    ctx.bezierCurveTo(
                        p1.x + (p2.x - p0.x) / 6,
                        p1.y + (p2.y - p0.y) / 6,
                        p2.x - (p3.x - p1.x) / 6,
                        p2.y - (p3.y - p1.y) / 6,
                        p2.x, p2.y
                    )
                }
            }

            ctx.beginPath()
            curve()
            ctx.lineTo(pts[pts.length - 1].x, height)
            ctx.lineTo(pts[0].x, height)
            ctx.closePath()
            var grad = ctx.createLinearGradient(0, 0, 0, height)
            grad.addColorStop(0, Qt.rgba(lineColor.r, lineColor.g, lineColor.b, 0.2))
            grad.addColorStop(1, Qt.rgba(lineColor.r, lineColor.g, lineColor.b, 0.0))
            ctx.fillStyle = grad
            ctx.fill()

            ctx.beginPath()
            curve()
            ctx.strokeStyle = lineColor
            ctx.lineWidth = 1.7
            ctx.lineJoin = "round"
            ctx.lineCap = "round"
            ctx.stroke()

            if (pts.length) {
                var head = pts[pts.length - 1]
                if (head.x > -6 && head.x < width + 6) {
                    ctx.beginPath()
                    ctx.fillStyle = lineColor
                    ctx.arc(head.x, head.y, 2.0, 0, Math.PI * 2)
                    ctx.fill()
                }
            }
        }
    }
}
