{-# LANGUAGE DataKinds #-}
{-# LANGUAGE TypeOperators #-}

module Api.Items where

import Servant

type ItemId = Id 'Item

type ItemVerb v = MultiVerb 'GET '[JSON] '[Item] Item

type API =
  Named "get-item"
    ( Summary "Fetch item"
        :> "items"
        :> Capture' '[Description "Item identifier"] "ItemId" ItemId
        :> QueryParam' '[Description "Filter query", Optional] "q" Text
        :> Header' '[Description "Auth header", Required] "X-Auth" Text
        :> ItemVerb (Until 'V2)
    )
    :<|> WithNamedContext "auth" '[AuthCheck]
           ( "admin" :> "items" :> ReqBody '[JSON] [Item] :> PostCreated '[JSON] NoContent )

data GenericRoutes (mode :: Type) = GenericRoutes
  { ping :: mode :- "ping" :> GetNoContent
  }

type GenericAPI = ToServantApi GenericRoutes
