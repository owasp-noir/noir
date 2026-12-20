package com.acme

/* A comment must not make this module an ambiguous SharedPayload owner.
data class SharedPayload(val phantom: String)
*/
data class Unrelated(val value: String)
