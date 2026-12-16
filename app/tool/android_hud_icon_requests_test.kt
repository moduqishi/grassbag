package dev.grassbag.grassbag

// kotlinc HudIconRequests.kt android_hud_icon_requests_test.kt -include-runtime -d hud.jar && java -jar hud.jar
fun main() {
    val scope = HudIconRequests()
    fun pick(pkg: String?) = scope.select(pkg, "dev.grassbag.app")
    check(pick(null) == null)
    check(pick("screen") == null)
    check(pick("dev.grassbag.app") == null)
    check(pick("com.example.a/.Main") == null)
    val a = checkNotNull(pick(" com.example.a "))
    check(scope.isCurrent(a))
    check(a.packageName == "com.example.a")
    check(pick("com.example.a") == null)
    val b = checkNotNull(pick("com.example.b"))
    check(!scope.isCurrent(a))
    val again = checkNotNull(pick("com.example.a"))
    check(!scope.isCurrent(a) && !scope.isCurrent(b) && scope.isCurrent(again))
    check(checkNotNull(pick(null)).packageName == null)
    check(!scope.isCurrent(again))
    val fresh = checkNotNull(pick("com.example.a"))
    check(!scope.isCurrent(again) && scope.isCurrent(fresh))
    check(checkNotNull(pick("dev.grassbag.app")).packageName == null)
    check(!scope.isCurrent(fresh))
    println("HUD badge: missing / self / repeated / late / hidden / fresh task passed")
}
