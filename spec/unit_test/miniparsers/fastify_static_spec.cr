require "spec"
require "../../../src/miniparsers/fastify_static"

describe Noir::FastifyStatic do
  it "keeps each registration's own options and resolves literal directory segments" do
    source = <<-JS
      const files = require('@fastify/static')
      app.register(files, { root: path.join(__dirname, 'ui', 'assets'), prefix: '/assets' })
      app.register(require('./other'), { prefix: '/fake', root: 'other' })
      app.register(files, { prefix: '/docs', root: 'docs' })
      JS
    Noir::FastifyStatic.extract(source, "server.js").should eq([
      {"static_path" => "/assets", "file_path" => File.join("ui", "assets")},
      {"static_path" => "/docs", "file_path" => "docs"},
    ])
  end

  it "reads a default import, typed options and the default URL prefix" do
    source = <<-TS
      import assets from '@fastify/static'
      api.register(assets, {root: `public`, cacheControl: false} satisfies Options)
      TS
    Noir::FastifyStatic.extract(source, "server.ts").should eq([{"static_path" => "/", "file_path" => "public"}])
  end

  it "reads named imports but ignores type-only names and unrelated plugin options" do
    source = <<-TS
      import { fastifyStatic as serve, type fastifyStatic as erased } from '@fastify/static'
      app.register(serve, { root: 'files', prefix: '/a', cacheControl, setHeaders(res) {} })
      app.register(erased, { root: 'other', prefix: '/b' })
      TS
    Noir::FastifyStatic.extract(source, "server.ts").should eq([{"static_path" => "/a", "file_path" => "files"}])
  end

  it "rejects disabled serving, nested keys, dynamic values and unrelated plugins" do
    source = <<-JS
      const serve = require('fastify-static')
      api.register(serve, { root: 'public', serve: false })
      api.register(serve, { other: { root: 'assets' }, prefix: '/nested' })
      api.register(serve, { root: 'foo' + id, prefix: '/other' })
      api.register(serve, { root: 'foo', prefix: `/${id}` })
      api.register(serve, { root: 'foo', ...config })
      api.register(other, { root: 'foo', prefix: '/other' })
      JS
    Noir::FastifyStatic.extract(source, "server.js").should be_empty
  end

  it "does not register examples in comments and template text" do
    source = <<-JS
      // app.register(require('@fastify/static'), {root: 'comments'})
      const example = `app.register(require('@fastify/static'), {root: 'examples'})`
      JS
    Noir::FastifyStatic.extract(source, "server.js").should be_empty
  end
end
