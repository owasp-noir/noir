module.exports = {
  async redirects() { return [{ source: '/e2e-redirect', destination: '/home', permanent: true }] },
  async rewrites() { return [{ source: '/e2e-rewrite', destination: '/home' }] },
}
