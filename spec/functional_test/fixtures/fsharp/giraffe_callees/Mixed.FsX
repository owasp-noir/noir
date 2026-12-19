module MixedExtension

open Giraffe

let webApp = GET >=> route "/mixed-extension" >=> text "ok"
