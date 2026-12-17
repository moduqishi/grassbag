package dev.grassbag.grassbag

fun main() {
    var checks = 0
    fun expect(cond: Boolean, msg: String = "check #${checks + 1} failed") {
        check(cond) { msg }
        checks++
    }

    // 1. Default thumb-zone lower-center capsule placement & horizontal anchors
    val centerBox = PhoneOverlayGeometry.resolveBottomAnchoredBox(
        screenWidth = 1080,
        screenHeight = 2400,
        safeTop = 96,
        safeBottom = 48,
        boxWidth = 640,
        boxHeight = 144,
        marginPx = 36,
        anchor = PhoneOverlayGeometry.HorizontalAnchor.CENTER
    )
    expect(centerBox.x == (1080 - 640) / 2, "center anchor x=${centerBox.x}")
    expect(centerBox.topY > 1200 && centerBox.bottomY <= 2400 - 48 - 36, "thumb zone y=${centerBox.topY}..${centerBox.bottomY}")

    val leftBox = PhoneOverlayGeometry.resolveBottomAnchoredBox(
        screenWidth = 1080,
        screenHeight = 2400,
        safeTop = 96,
        safeBottom = 48,
        boxWidth = 640,
        boxHeight = 144,
        marginPx = 36,
        anchor = PhoneOverlayGeometry.HorizontalAnchor.LEFT
    )
    expect(leftBox.x == 36)

    val rightBox = PhoneOverlayGeometry.resolveBottomAnchoredBox(
        screenWidth = 1080,
        screenHeight = 2400,
        safeTop = 96,
        safeBottom = 48,
        boxWidth = 640,
        boxHeight = 144,
        marginPx = 36,
        anchor = PhoneOverlayGeometry.HorizontalAnchor.RIGHT
    )
    expect(rightBox.x == 1080 - 640 - 36)

    // 2. Automatic obstacle avoidance above IME keyboard & bottom Confirmation Card
    val imeDodged = PhoneOverlayGeometry.resolveBottomAnchoredBox(
        screenWidth = 1080,
        screenHeight = 2400,
        safeTop = 96,
        safeBottom = 48,
        boxWidth = 640,
        boxHeight = 144,
        marginPx = 36,
        anchor = PhoneOverlayGeometry.HorizontalAnchor.CENTER,
        imeTopY = 1400,
        obstacleGapPx = 36
    )
    expect(imeDodged.bottomY <= 1400 - 36, "capsule must dodge IME: bottomY=${imeDodged.bottomY}")

    val confirmDodged = PhoneOverlayGeometry.resolveBottomAnchoredBox(
        screenWidth = 1080,
        screenHeight = 2400,
        safeTop = 96,
        safeBottom = 48,
        boxWidth = 640,
        boxHeight = 144,
        marginPx = 36,
        anchor = PhoneOverlayGeometry.HorizontalAnchor.CENTER,
        imeTopY = 1700,
        confirmCardTopY = 1520,
        obstacleGapPx = 36
    )
    expect(confirmDodged.bottomY == 1520 - 36, "capsule must dodge higher obstacle: bottomY=${confirmDodged.bottomY}")

    // 3. CapsuleWidthStabilizer: instant grow, 1200ms + >=slack before shrink
    val stab = PhoneOverlayGeometry.CapsuleWidthStabilizer(
        minWidthPx = 400,
        maxWidthPx = 960,
        stepPx = 24,
        shrinkSlackPx = 72,
        shrinkHoldMs = 1_200L
    )
    val w0 = stab.update(510, nowMs = 1_000L) // quantized up to 528
    expect(w0 == 528, "initial quantized width=$w0")
    // Grow immediately!
    val wGrow = stab.update(700, nowMs = 1_100L) // quantized to 720
    expect(wGrow == 720, "must grow immediately: $wGrow")
    // Small shrink (< 72px slack) never shrinks even after 5s
    expect(stab.update(680, nowMs = 1_200L) == 720)
    expect(stab.update(680, nowMs = 7_000L) == 720)
    // Large shrink (>= 72px slack) holds for 1200ms before shrinking
    expect(stab.update(480, nowMs = 8_000L) == 720)
    expect(stab.update(480, nowMs = 9_100L) == 720)
    expect(stab.update(480, nowMs = 9_200L) == 480, "must shrink after 1200ms hold")

    // 4. Past-bezel & fling fold-into-orb detection
    expect(
        PhoneOverlayGeometry.detectPastEdgeFold(
            rawLeftX = -90f,
            boxWidth = 600,
            screenWidth = 1080,
            pastEdgeThresholdPx = 84
        ) == PhoneOverlayGeometry.EdgeSide.LEFT
    )
    expect(
        PhoneOverlayGeometry.detectPastEdgeFold(
            rawLeftX = 570f,
            boxWidth = 600,
            screenWidth = 1080,
            pastEdgeThresholdPx = 84
        ) == PhoneOverlayGeometry.EdgeSide.RIGHT
    )
    expect(
        PhoneOverlayGeometry.detectPastEdgeFold(
            rawLeftX = 200f,
            boxWidth = 600,
            screenWidth = 1080,
            pastEdgeThresholdPx = 84
        ) == null
    )

    // 5. Orb half-tuck bezel coordinates & non-overlapping edge slot coordination
    val awakeRightX = PhoneOverlayGeometry.resolveOrbX(
        side = PhoneOverlayGeometry.EdgeSide.RIGHT,
        screenWidth = 1080,
        orbSizePx = 144,
        edgeMarginPx = 24,
        tucked = false
    )
    val tuckedRightX = PhoneOverlayGeometry.resolveOrbX(
        side = PhoneOverlayGeometry.EdgeSide.RIGHT,
        screenWidth = 1080,
        orbSizePx = 144,
        edgeMarginPx = 24,
        tucked = true,
        tuckHiddenPx = 64
    )
    expect(awakeRightX == 1080 - 144 - 24)
    expect(tuckedRightX == 1080 - 144 + 64)

    val nonOverlappingY = PhoneOverlayGeometry.resolveNonOverlappingEdgeTopY(
        desiredTopY = 1000,
        ownHeight = 144,
        safeTop = 96,
        safeBottom = 48,
        screenHeight = 2400,
        marginPx = 24,
        otherSide = PhoneOverlayGeometry.EdgeSide.RIGHT,
        ownSide = PhoneOverlayGeometry.EdgeSide.RIGHT,
        otherTopY = 980,
        otherHeight = 132,
        minGapPx = 30
    )
    expect(nonOverlappingY >= 980 + 132 + 30, "must dodge sibling docked pill: y=$nonOverlappingY")

    // 6. 1-second HoldToStopTracker progressive progress, trigger-once, & drag cancellation
    val hold = PhoneOverlayGeometry.HoldToStopTracker(holdDurationMs = 950L)
    hold.onDown(1_000L)
    expect(hold.isArmed)
    expect(hold.progress(1_475L) in 0.49f..0.51f)
    expect(!hold.pollTrigger(1_940L))
    expect(hold.pollTrigger(1_950L))
    expect(!hold.pollTrigger(2_000L)) // fires once only!

    hold.onDown(3_000L)
    hold.onDragExceededSlop()
    expect(!hold.isArmed)
    expect(!hold.pollTrigger(4_500L))

    println("$checks phone overlay geometry & physics checks passed")
}
