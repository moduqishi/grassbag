package dev.grassbag.grassbag

// kotlinc VirtualMonitorLabels.kt android_virtual_monitor_labels_test.kt -include-runtime -d labels.jar && java -jar labels.jar
fun main() {
    var count = 0
    val both = listOf(false, true)
    for (id in listOf(-1, 0, 2, 135)) for (phase in MonitorFramePhase.values())
        for (stop in both) for (pause in both) for (manual in both) {
            val labels = virtualMonitorLabels(id, phase, "计算器", 2, stop, pause, manual)
            val valid = id > 0 && phase == MonitorFramePhase.VERIFIED
            check((labels.app == "计算器") == valid)
            check(labels.takingOver == (valid && manual && !stop))
            check(labels.status.startsWith(if (id > 0) "虚拟屏 $id · " else "虚拟屏 · "))
            check(labels.status.endsWith("已急停") == stop)
            if (!valid) check("接管中" !in labels.status && "监看" !in labels.status)
            if (pause && !stop && valid) check("暂停" in labels.status)
            val dock = virtualDockLabel(id, 2, stop, pause, manual)
            check(dock.endsWith("已急停") == stop)
            if (!stop && pause && id > 0) check(dock.endsWith("已暂停"))
            if (id <= 0) check(" 0" !in dock && " -1" !in dock)
            count++
        }
    check(virtualMonitorLabels(2, MonitorFramePhase.VERIFIED, "虚拟屏", 2, false, false, false).app == "步骤 02")
    check(virtualMonitorLabels(2, MonitorFramePhase.VERIFIED, "", 0, false, false, false).app == "")
    println("Virtual monitor labels: $count state combinations + 2 fallback cases passed")
}
