export default {
  async rewrites() {
    if (process.env.PROXY) return [{ source: '/cond', destination: '/api/ping' }]
    return []
  },
  redirects: async () => buildRedirects(),
}
