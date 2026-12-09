{-# LANGUAGE OverloadedStrings #-}

module Store where

import qualified Data.Map as Map

-- Non-Scotty module: Map.delete / head must never be mistaken for Scotty routes.
removeKey m =
  Map.delete "stale-key" m

firstChar =
  head "abc"
