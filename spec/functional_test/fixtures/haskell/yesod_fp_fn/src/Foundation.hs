{-# LANGUAGE QuasiQuotes #-}
{-# LANGUAGE TemplateHaskell #-}

module Foundation where

import Yesod

{-
mkYesod "App" [parseRoutes|
/commented-out CommentedR GET
|]
-}

mkYesod "App" $(parseRoutesFile "routes/app.routes")
