module.exports = {
  async redirects() { return [{ source: '/tests-redirect', destination: '/dashboard/settings', permanent: true }] },
}
