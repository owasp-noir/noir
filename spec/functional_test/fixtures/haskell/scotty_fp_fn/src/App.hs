{-# LANGUAGE OverloadedStrings #-}

module App where

import qualified Data.Map as Map
import qualified Web.Scotty as S

app :: S.ScottyM ()
app = do
  S.get (S.literal "/ping") $ S.text "pong"

  S.get (capture "/items/:id") $ do
    i <- S.captureParam "id"
    let _ = Map.delete "cached-item" Map.empty
    S.text i

  S.get "/list" $ do
    let files = ["a.txt", "b.txt"]
    S.json files

  S.post "/upload" $ do
    S.filesOpts defaultOpts $ \_ fs ->
      S.text "ok"
