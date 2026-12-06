// Comment
package org.cleaneredit

import kotlin.math.max

/** Doc comment */
data class Point(val x: Int, var y: Int = 0)

object Registry {
    const val MAX = 100
}

fun move(p: Point, dx: Int): Point {
    val name = "point ${p.x}"
    if (dx > Registry.MAX) return p
    return p.copy(x = max(p.x + dx, 0)) ?: null!!
}

suspend fun main() = println(true)
