import type { NextConfig } from 'next'
import withPlugin from './with-plugin'

const nextConfig: NextConfig = {
  basePath: '/arr',
  async rewrites() {
    return [
      { source: '/legacy-hello', destination: '/api/hello' },
      { source: '/flag', destination: '/api/hello', has: [{ type: 'query', key: 'beta' }] },
      { source: '/raw', destination: '/arr/api/hello', basePath: false },
    ]
  },
}

export default withPlugin(nextConfig)
