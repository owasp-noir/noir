package com.example.sourcesets.tests

import sttp.tapir._

object TapirIntegrationTests {
  val testEndpoint = endpoint.get.in("tapir-integration-test-only")
}
