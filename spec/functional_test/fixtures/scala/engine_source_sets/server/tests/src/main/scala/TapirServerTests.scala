package com.example.sourcesets.tests

import sttp.tapir._

object TapirServerTests {
  val testEndpoint = endpoint.get.in("tapir-test-only")
}
