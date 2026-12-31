# JavaScript analyzer improvement rounds

Base: `c0932b9b6e3e55d3e08ece9abee50c5b56829230` (`origin/main`).

Each numbered round records a separate, tested improvement and an English commit.
Focused checks run during development; full build, suite and lint run before the PR.

| Round | Improvement | Validation |
| --- | --- | --- |
| 1 | Add a strict shared static string decoder | Static string unit spec |
| 2 | fix(javascript): decode escaped string delimiters | 2 static string examples passed |
| 3 | fix(javascript): preserve identity escape values | 3 static string examples passed |
| 4 | fix(javascript): decode common control escapes | 4 static string examples passed |
| 5 | fix(javascript): decode remaining control escapes | 5 static string examples passed |
| 6 | fix(javascript): distinguish null and legacy octal escapes | 6 static string examples passed |
| 7 | fix(javascript): decode hexadecimal string escapes | 7 static string examples passed |
| 8 | fix(javascript): decode fixed width Unicode literals | 8 static string examples passed |
| 9 | fix(javascript): combine escaped Unicode surrogate pairs | 9 static string examples passed |
| 10 | fix(javascript): validate braced Unicode scalar escapes | 10 static string examples passed |
| 11 | fix(javascript): retain template literal line feeds | 11 static string examples passed |
| 12 | fix(javascript): remove escaped line feed continuations | 12 static string examples passed |
| 13 | fix(javascript): remove CRLF string continuations | 13 static string examples passed |
| 14 | fix(javascript): remove Unicode line continuations | 14 static string examples passed |
| 15 | fix(javascript): normalize template line endings | 15 static string examples passed |
| 16 | fix(javascript): reject invalid UTF-8 literal values | 16 static string examples passed |
| 17 | perf(javascript): copy escaped literal spans in batches | 17 static string examples passed |
| 18 | perf(javascript): decode AST literal byte views directly | 18 static string examples passed |
| 19 | feat(javascript): share static AST string decoding | 2 AST static string examples passed |
| 20 | fix(javascript): keep dynamic config strings unresolved | Static config focused examples passed |
| 21 | fix(javascript): read object keys and values by AST fields | Static config focused examples passed |
| 22 | fix(javascript): retain canonical numeric object keys | Static config focused examples passed |
| 23 | fix(javascript): resolve static computed config keys | 4 static config examples passed |
| 24 | fix(javascript): track computed method config overrides | 5 static config examples passed |
| 25 | perf(javascript): filter object shapes before decoding values | Static config focused examples passed |
| 26 | perf(javascript): defer config key membership allocation | Static config focused examples passed |
| 27 | fix(javascript): decode framework strings consistently | Engine static string probe passed |
| 28 | fix(javascript): share AST helper literal decoding | AST helper string example passed |
| 29 | fix(javascript): decode AST request keys exactly | AST request field focused suite passed |
| 30 | fix(javascript): decode Fastify contract literal paths | Contract string focused examples passed |
| 31 | fix(javascript): decode resolved contract template fragments | 2 contract string examples passed |
| 32 | fix(javascript): decode file handler config strings | Handler config and method string example passed |
| 33 | fix(javascript): decode request method scope literals | Method scope focused examples passed |
| 34 | fix(javascript): isolate unrelated method assignments | Method scope focused examples passed |
| 35 | fix(javascript): distinguish request property writes | Method scope focused examples passed |
| 36 | fix(javascript): scope reversed request method tests | Method scope focused examples passed |
| 37 | fix(javascript): resolve request method references from AST | Method scope focused examples passed |
| 38 | fix(javascript): follow renamed request method aliases | Method scope focused examples passed |
| 39 | fix(javascript): scope method conjunction branches | Method scope focused examples passed |
| 40 | fix(javascript): recognize grouped request method writes | Method scope focused examples passed |
| 41 | fix(javascript): reject numeric dotted request keys | Request field syntax focused examples passed |
| 42 | fix(javascript): validate Unicode request property names | Request field syntax focused examples passed |
| 43 | fix(javascript): read canonical numeric bracket keys | Request field syntax focused examples passed |
| 44 | fix(javascript): unwrap grouped numeric request keys | Request field syntax focused examples passed |
| 45 | fix(javascript): accept nonbreaking request syntax spaces | Request field syntax focused examples passed |
| 46 | fix(javascript): handle Unicode request syntax separators | Request field syntax focused examples passed |
| 47 | perf(javascript): search request literal markers once | Request field syntax focused examples passed |
| 48 | perf(javascript): search comment markers in one pass | Request field syntax focused examples passed |
| 49 | perf(javascript): reuse UTF-8 validation for marker searches | Request field syntax focused examples passed |
| 50 | perf(javascript): reuse signed cookie and context group names | Request field syntax focused examples passed |
| 51 | perf(javascript): reuse Hono reader property names | 23 request field syntax examples passed |
| 52 | refactor(javascript): share escaped request key decoding | Request key focused suite passed |
| 53 | test(javascript): cover identity escaped request keys | Request key focused suite passed |
| 54 | test(javascript): cover Unicode request key continuations | Request key focused suite passed |
| 55 | fix(javascript): resolve escaped request key constants | Method scope focused examples passed |
| 56 | fix(javascript): resolve keys on bracket request containers | Method scope focused examples passed |
| 57 | fix(javascript): retain unresolved keys with mixed indexed uses | Method scope focused examples passed |
| 58 | fix(javascript): expose resolved final config strings | Static config focused examples passed |
| 59 | fix(javascript): reject overwritten Convex route values | Convex complete final route example passed |
| 60 | fix(javascript): align ECMAScript request identifier boundaries | Request field syntax focused examples passed |
| 61 | fix(javascript): decode escaped quoted route tokens | Lexer or route callee focused examples passed |
| 62 | fix(javascript): decode static template route tokens | Lexer or route callee focused examples passed |
| 63 | fix(javascript): align decoded route callee keys | Route callee focused examples passed |
| 64 | fix(javascript): preserve receiver boundaries across Unicode spaces | 25 request field syntax examples passed |
| 65 | perf(javascript): skip literal-only request key parses | Method scope focused examples passed |
| 66 | test(javascript): cover convex static strings | convex_static_strings functional checks passed |
| 67 | test(javascript): cover hapi static strings | hapi_static_strings functional checks passed |
| 68 | test(javascript): cover elysia static strings | elysia_static_strings functional checks passed |
| 69 | test(javascript): cover fastify static strings | fastify_static_strings functional checks passed |
| 70 | test(javascript): cover fastify contract strings | fastify_contract_strings functional checks passed |
| 71 | test(javascript): cover nextjs method strings | nextjs_method_strings functional checks passed |
| 72 | test(javascript): cover netlify static strings | netlify_static_strings functional checks passed |
| 73 | fix(javascript): align Fetch query key decoding | 23 HTTP and Fetch extractor examples passed |
| 75 | test(javascript): cover cloudflare request strings | cloudflare_request_strings functional checks passed |
| 76 | test(javascript): cover astro export strings | astro_export_strings functional checks passed |
| 77 | test(javascript): cover sveltekit export strings | sveltekit_export_strings functional checks passed |
| 78 | test(javascript): cover hono request separators | hono_request_separators functional checks passed |
| 79 | test(javascript): cover express numeric keys | express_numeric_keys functional checks passed |
| 80 | test(javascript): cover koa request strings | koa_request_strings functional checks passed |
| 81 | test(javascript): cover restify request strings | restify_request_strings functional checks passed |
| 82 | test(javascript): cover oak request strings | oak_request_strings functional checks passed |
| 83 | test(javascript): cover hapi computed strings | hapi_computed_strings functional checks passed |
| 84 | test(javascript): cover nextjs request key constants | nextjs_request_key_constants functional checks passed |
| 85 | fix(javascript): preserve Unicode query key spacing | 24 HTTP and Fetch extractor examples passed |
| 86 | fix(javascript): track request method aliases before scoping | 13 method scope examples passed |
| 74 | test(javascript): cover vercel request strings | vercel_request_strings functional checks passed |
| 87 | test(javascript): cover positional regex path params | 1 fixture count check and 3 regex endpoint checks passed |
| 88 | perf(javascript): use cheap request marker checks | 87 request field and key examples passed |
| 89 | perf(javascript): reduce config prefilter work | 53 config extractor examples and targeted lint passed |
