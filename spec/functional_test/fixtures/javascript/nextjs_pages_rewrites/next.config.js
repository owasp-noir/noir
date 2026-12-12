const extra = require('./extra-rewrites')

module.exports = {
  async redirects() {
    return [{ source: '/go-old', destination: '/dashboard/settings', permanent: false }]
  },
  async rewrites() {
    return {
      beforeFiles: [{ source: '/before-hello', destination: '/api/hello' }],
      afterFiles: [
        { source: '/legacy-hello', destination: '/api/hello' },
        { source: '/legacy-users', destination: '/api/users' },
        { source: '/proxy-post/:pid', destination: '/api/post/:pid' },
        { source: '/old/:path*', destination: '/api/files/:path*' },
        { source: '/num/:id(\\d+)', destination: '/api/post/:id' },
        { source: '/contact', destination: '/api/hello' },
        { source: '/ext/:p*', destination: 'https://example.com/:p*' },
        { source: '/nowhere', destination: '/missing' },
        { source: '/dup', destination: '/api/hello' },
        { source: '/dup', destination: '/api/users' },
        { source: '/item/:pid', destination: '/api/post/:pid' },
        { source: '/item/:id', destination: '/api/users' },
        { source: '/before-hello', destination: '/api/users' },
      ],
      fallback: [
        { source: '/fb-hello', destination: '/api/hello' },
        { source: '/(.*)', destination: '/api/hello' },
        { source: '/after-catch-all', destination: '/api/users' },
        { source: process.env.LEGACY_PATH, destination: '/api/hello' },
        { source: `/tpl/${extra.name}`, destination: '/api/hello' },
        ...extra.rules,
      ],
    }
  },
}
