{-# LANGUAGE DataKinds #-}
{-# LANGUAGE TypeOperators #-}

module ApiSpec where

import Servant
import Test.Hspec

type TestOnlyAPI = "should-not-appear" :> Get '[JSON] Text
