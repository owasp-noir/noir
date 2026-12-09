{-# LANGUAGE QuasiQuotes #-}

module RouteSpec where

import Test.Hspec
import Yesod

mkYesod "TestApp" [parseRoutes|
/test-only TestOnlyR GET
|]
