package com.example.ktor

import kotlinx.serialization.Serializable

// Read by `call.receive<Hook>()` in Application.kt.
@Serializable
data class Hook(val secret: String, val orderId: String)

class First(val group: String) {
    data class Event(val name: String)
}

class Second {
    data class Event(val id: String)
}
