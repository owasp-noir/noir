module.exports = {
  async redirects() { return [{ source: '/fixture-redirect', destination: '/dashboard/settings', permanent: true }] },
  async rewrites() { return [{ source: '/fixture-rewrite', destination: '/api/hello' }] },
}
