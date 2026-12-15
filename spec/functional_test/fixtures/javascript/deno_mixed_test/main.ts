Deno.serve((req) => {
  const url = new URL(req.url);
  if (url.pathname === "/live") return new Response("ok");
  return new Response("missing", { status: 404 });
});

Deno.test("mock server", async () => {
  const mock = Deno.serve({ port: 0 }, (req) => {
    const url = new URL(req.url);
    if (url.pathname === "/mock") return new Response("ok");
    return new Response("missing", { status: 404 });
  });
  await mock.shutdown();
});
