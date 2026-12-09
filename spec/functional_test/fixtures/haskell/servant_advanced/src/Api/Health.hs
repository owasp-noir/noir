{-# LANGUAGE DataKinds #-}
{-# LANGUAGE TypeOperators #-}

module Api.Health where

import Servant

-- Same alias name `API` in another module must not clobber `Api.Items.API`.
type API = Get '[JSON] Text
