package com.example.ktor

import kotlinx.serialization.Serializable

// Read by `call.receive<Hook>()` in Application.kt.
@Serializable
data class Hook(val secret: String, val orderId: String)
