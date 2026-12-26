module Program

open Giraffe

let webApp =
    choose [
        route "/" >=> text "home"
        GET >=> route "/users" >=> json users
        POST >=> route "/login" >=> handleLogin
        PUT >=> route "/profile" >=> handleProfile
        DELETE >=> route "/items" >=> handleDelete
        PATCH >=> route "/notes" >=> handleNote
        // Typed routef parameters cover both single and multi-token forms.
        routef "/users/%i" handleUser
        routef "/items/%i/notes/%s" handleItemNote
        routef "/big/%d" handleBig
        routef "/flag/%b" handleFlag
        // Mounted sub-routes — both literal and typed prefixes, with
        // nested `subRoute` for prefix concatenation.
        subRoute "/api"
            (choose [
                GET >=> route "/health" >=> text "ok"
                GET >=> route "/version" >=> text "1.0"
                subRoute "/v2"
                    (choose [
                        POST >=> route "/echo" >=> handleEcho
                    ])
            ])
        subRoutef "/users/%i"
            (fun userId ->
                choose [
                    GET >=> route "/profile" >=> handleProfile
                ])
        // Method filter declared on a preceding line, joined to the
        // route via leading `>=>`.
        GET
            >=> route "/multiline"
            >=> handleMultiline
        // routex (regex) and routeCi (case-insensitive).
        GET >=> routex "/foo(/?)" >=> handleFoo
        routeCi "/case" >=> text "case-insensitive"
    ]

// Giraffe 6+ Endpoint Routing API — verb wraps a `[...]` list and the
// route lines do not carry an explicit method on their own line.
let endpoints =
    [
        GET [
            routeWithExtensions (fun b -> b.WithName(makeName "/not-a-route"))
                "/limited" handlerPing
            // routeWithExtensions id "/comment" handlerPing
            route "/ping" handlerPing
            route "/status" handlerStatus
        ]
        POST [ route "/submit" handlerSubmit ]
        subRoute "/admin" [
            GET [ route "/dashboard" handlerDashboard ]
            POST [ routefWithExtensions Config.configure "/jobs/%i:jobId" handlerJob ]
            DELETE [ routef "/sessions/%i" handlerKillSession ]
        ]
        // Giraffe's own combinator for [ GET; HEAD ]; the routes it wraps
        // answer both verbs, not the whole fallback set.
        GET_HEAD [
            route "/healthz" handlerPing
            // Endpoint Routing lets a format specifier name its parameter.
            routef "/pet/%i:petId" handlerPet
        ]
    ]

// `subRoute` can be composed with a handler through `>=>` as well as
// applied directly to a parenthesized handler.
let chainedEndpoints =
    subRoute "/chained" >=> choose [
        GET >=> route "/child" >=> text "child"
    ]

let quoteCharacter = '"'
let routeAfterCharacter = GET >=> route @"/after-character" >=> text "ok"
