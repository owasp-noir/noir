module Main where

import System.Console.GetOpt
import System.Environment (lookupEnv)

options :: [OptDescr Flag]
options =
  [ Option "f" ["format"] (ReqArg Format "FMT") "Output format"
  , Option ['v'] ["verbose", "debug"] (NoArg Verbose) "Verbose output"
  {-
  , Option "x" ["commented-out"] (NoArg Ignored) "Should not be emitted"
  -}
  ]

main :: IO ()
main = do
  _ <- lookupEnv "TOOL_MODE"
  pure ()
