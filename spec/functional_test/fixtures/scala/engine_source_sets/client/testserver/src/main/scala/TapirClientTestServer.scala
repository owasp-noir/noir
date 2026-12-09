package com.example.sourcesets.tests

import sttp.tapir._

object TapirClientTestServer {
  val testEndpoint = endpoint.get.in("tapir-test-server-only")
}
